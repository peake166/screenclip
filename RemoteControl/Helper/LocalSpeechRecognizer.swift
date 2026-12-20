import Foundation
import AVFoundation
import Speech

// MARK: - 有序 PCM16 分片重排队列（纯可测逻辑：支持乱序包重排、去重与结束零丢尾冲刷）

public struct OrderedPCMChunkQueue {
    public private(set) var nextExpectedSeq: Int = 0
    private var pending: [Int: Data] = [:]
    private let maxBufferedChunks: Int

    public init(maxBufferedChunks: Int = 256) {
        self.maxBufferedChunks = max(8, maxBufferedChunks)
    }

    public mutating func reset() {
        nextExpectedSeq = 0
        pending.removeAll()
    }

    /// 写入一片带序号 PCM 原始数据，返回此刻所有已连续就绪的有序分片列表。
    /// - 若 `seq < 0`（客户端未提供序号），直接原样直通返回；
    /// - 若 `seq < nextExpectedSeq`（重复旧包），静默忽略；
    /// - 若发生跳号乱序，暂存至 `pending` 待前序到达后按序连续释放。
    public mutating func enqueue(seq: Int, data: Data) -> [Data] {
        guard !data.isEmpty else { return [] }
        if seq < 0 {
            return [data]
        }
        if seq < nextExpectedSeq {
            return []
        }
        if seq == nextExpectedSeq {
            var ready: [Data] = [data]
            nextExpectedSeq += 1
            while let nextData = pending.removeValue(forKey: nextExpectedSeq) {
                ready.append(nextData)
                nextExpectedSeq += 1
            }
            return ready
        }
        if pending.count < maxBufferedChunks {
            pending[seq] = data
        }
        return []
    }

    /// 录音结束前冲刷所有尚未连续的残留尾包（按 seq 升序输出），确保绝不丢尾字。
    public mutating func flushRemainingInOrder() -> [Data] {
        guard !pending.isEmpty else { return [] }
        let sortedKeys = pending.keys.sorted()
        var out: [Data] = []
        out.reserveCapacity(sortedKeys.count)
        for key in sortedKeys {
            if let chunk = pending.removeValue(forKey: key) {
                out.append(chunk)
                if key >= nextExpectedSeq {
                    nextExpectedSeq = key + 1
                }
            }
        }
        return out
    }

    public var pendingCount: Int {
        pending.count
    }
}

// MARK: - PCM16 校验与解码辅助（支持原始二进制流与 Base64，纯逻辑无硬件副作用）

public enum PCM16AudioHelper {
    public static let minSampleRate = 8000
    public static let maxSampleRate = 48000
    public static let maxChunkBytes = 256 * 1024
    public static let maxSessionDurationSeconds: Double = 35.0

    public enum DecodeError: Error, Equatable {
        case invalidSampleRate
        case invalidChannels
        case invalidBase64
        case emptyChunk
        case chunkTooLarge
        case unalignedPCM16
        case bufferAllocationFailed
    }

    /// 校验并解码原始 16-bit signed little-endian mono PCM 二进制流为 `AVAudioPCMBuffer`（Float32 非交错格式）。
    public static func decodeRawPCM16ToFloatBuffer(
        data rawData: Data,
        sampleRate: Int = 16000,
        channels: Int = 1
    ) throws -> (buffer: AVAudioPCMBuffer, durationSeconds: Double, byteCount: Int) {
        guard (minSampleRate...maxSampleRate).contains(sampleRate) else {
            throw DecodeError.invalidSampleRate
        }
        guard channels == 1 else {
            throw DecodeError.invalidChannels
        }
        guard !rawData.isEmpty else {
            throw DecodeError.emptyChunk
        }
        guard rawData.count <= maxChunkBytes else {
            throw DecodeError.chunkTooLarge
        }
        guard rawData.count % 2 == 0 else {
            throw DecodeError.unalignedPCM16
        }

        let frameCount = rawData.count / 2
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: 1,
            interleaved: false
        ),
        let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
        let channelData = pcmBuffer.floatChannelData else {
            throw DecodeError.bufferAllocationFailed
        }

        pcmBuffer.frameLength = AVAudioFrameCount(frameCount)
        let dst = channelData[0]
        rawData.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            for i in 0..<frameCount {
                let lo = UInt16(bytes[i * 2])
                let hi = UInt16(bytes[i * 2 + 1])
                let sample = Int16(bitPattern: lo | (hi << 8))
                dst[i] = Float(sample) / 32768.0
            }
        }

        let duration = Double(frameCount) / Double(sampleRate)
        return (pcmBuffer, duration, rawData.count)
    }

    /// 兼容入口：解码 Base64 编码的 16-bit signed little-endian mono PCM
    public static func decodePCM16ToFloatBuffer(
        base64: String,
        sampleRate: Int,
        channels: Int = 1
    ) throws -> (buffer: AVAudioPCMBuffer, durationSeconds: Double, byteCount: Int) {
        guard base64.utf8.count <= 96 * 1024 else {
            throw DecodeError.chunkTooLarge
        }
        guard let rawData = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else {
            throw DecodeError.invalidBase64
        }
        guard rawData.count <= 64 * 1024 else {
            throw DecodeError.chunkTooLarge
        }
        return try decodeRawPCM16ToFloatBuffer(data: rawData, sampleRate: sampleRate, channels: channels)
    }
}

// MARK: - LocalSpeechRecognizer（Mac 本地离线中文语音识别，独立 speechQueue 零锁冲突）

public struct SpeechFinalOutcome: Equatable, Sendable {
    public let ok: Bool
    public let text: String
    public let charCount: Int
    public let errorCode: String?
    public let message: String?

    public init(ok: Bool, text: String, errorCode: String? = nil, message: String? = nil) {
        self.ok = ok
        self.text = text
        self.charCount = text.count
        self.errorCode = errorCode
        self.message = message
    }
}

public final class LocalSpeechRecognizer: @unchecked Sendable {
    private let speechQueue = DispatchQueue(label: "com.local.screenclip.remote.speech", qos: .userInitiated)
    private let partialThrottleInterval: TimeInterval = 0.12
    private let finalizeFallbackSeconds: TimeInterval = 2.5

    // 以下会话状态全部严格只在 speechQueue 上读写
    private var activeTurnId: String?
    private var activeSampleRate: Int = 16000
    private var activeChannels: Int = 1
    private var accumulatedDurationSeconds: Double = 0.0
    private var chunkQueue = OrderedPCMChunkQueue()
    private var latestText: String = ""
    private var lastPartialPushedText: String = ""
    private var lastPartialPushUptime: TimeInterval = 0
    private var hasAudioEnded: Bool = false
    private var activeRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var finalizeFallbackTimer: DispatchSourceTimer?

    // 已完成轮次结果缓存（防 endSessionAndWait 在识别提前完成之后才到达导致死等）
    private var completedOutcomes: [String: SpeechFinalOutcome] = [:]
    private var pendingWaiters: [String: [(SpeechFinalOutcome) -> Void]] = [:]

    public var onPartialResult: ((_ turnId: String, _ text: String) -> Void)?
    public var onFinalResult: ((_ turnId: String, _ ok: Bool, _ text: String?, _ errorCode: String?, _ message: String?) -> Void)?

    public init() {}

    deinit {
        finalizeFallbackTimer?.cancel()
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
    }

    public static var isAvailable: Bool {
        SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))?.isAvailable == true
    }

    public static var isSupported: Bool {
        isAvailable
    }

    /// 异步启动新一轮离线语音识别，立即返回是否成功启动（方便 HTTP `/api/voice/start` 立刻反馈权限状态）
    public func startSessionAsync(
        id: String,
        sampleRate: Int = 16000,
        channels: Int = 1,
        lang: String = "zh-CN"
    ) async -> (ok: Bool, errorCode: String?, message: String?) {
        await withCheckedContinuation { cont in
            startSession(id: id, sampleRate: sampleRate, channels: channels, lang: lang) { ok, code, message in
                cont.resume(returning: (ok, code, message))
            }
        }
    }

    /// 开启新一轮语音识别会话（先干净清理上一轮未结束任务）
    public func startSession(
        id: String,
        sampleRate: Int = 16000,
        channels: Int = 1,
        lang: String = "zh-CN",
        onStarted: ((_ ok: Bool, _ errorCode: String?, _ message: String?) -> Void)? = nil
    ) {
        let turnId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !turnId.isEmpty else {
            onStarted?(false, "invalid_turn_id", "语音会话 ID 不能为空")
            return
        }

        speechQueue.async { [weak self] in
            guard let self else {
                onStarted?(false, "cancelled", "语音服务已关闭")
                return
            }
            self.cleanupActiveSessionLocked(cancelTask: true, resolveWaitersAsCancelled: true)
            self.completedOutcomes.removeValue(forKey: turnId)

            guard (PCM16AudioHelper.minSampleRate...PCM16AudioHelper.maxSampleRate).contains(sampleRate),
                  channels == 1 else {
                let code = "invalid_audio_format"
                let msg = "音频参数不受支持（需单声道 8k–48kHz PCM16）"
                self.recordAndEmitOutcomeLocked(turnId: turnId, outcome: SpeechFinalOutcome(ok: false, text: "", errorCode: code, message: msg))
                onStarted?(false, code, msg)
                return
            }

            let authStatus = SFSpeechRecognizer.authorizationStatus()
            switch authStatus {
            case .denied, .restricted:
                let code = "speech_unauthorized"
                let msg = "请先在 Mac「系统设置 → 隐私与安全性 → 语音识别」允许「截图助手」"
                self.recordAndEmitOutcomeLocked(turnId: turnId, outcome: SpeechFinalOutcome(ok: false, text: "", errorCode: code, message: msg))
                onStarted?(false, code, msg)
                return
            case .notDetermined:
                SFSpeechRecognizer.requestAuthorization { _ in }
                let code = "speech_unauthorized"
                let msg = "已在 Mac 弹出语音识别权限请求，请点击「允许」后再按住说话"
                self.recordAndEmitOutcomeLocked(turnId: turnId, outcome: SpeechFinalOutcome(ok: false, text: "", errorCode: code, message: msg))
                onStarted?(false, code, msg)
                return
            case .authorized:
                break
            @unknown default:
                let code = "speech_unauthorized"
                let msg = "请先在 Mac「系统设置 → 隐私与安全性 → 语音识别」允许「截图助手」"
                self.recordAndEmitOutcomeLocked(turnId: turnId, outcome: SpeechFinalOutcome(ok: false, text: "", errorCode: code, message: msg))
                onStarted?(false, code, msg)
                return
            }

            let trimmedLang = lang.trimmingCharacters(in: .whitespacesAndNewlines)
            let localeId = trimmedLang.isEmpty ? "zh-CN" : trimmedLang
            let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeId))
                ?? SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
            guard let recognizer, recognizer.isAvailable else {
                let code = "speech_unavailable"
                let msg = "Mac 本地语音识别当前不可用，请稍后重试"
                self.recordAndEmitOutcomeLocked(turnId: turnId, outcome: SpeechFinalOutcome(ok: false, text: "", errorCode: code, message: msg))
                onStarted?(false, code, msg)
                return
            }

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.addsPunctuation = true
            if recognizer.supportsOnDeviceRecognition {
                request.requiresOnDeviceRecognition = true
            }

            self.activeTurnId = turnId
            self.activeSampleRate = sampleRate
            self.activeChannels = channels
            self.accumulatedDurationSeconds = 0.0
            self.chunkQueue.reset()
            self.latestText = ""
            self.lastPartialPushedText = ""
            self.lastPartialPushUptime = 0
            self.hasAudioEnded = false
            self.activeRecognizer = recognizer
            self.recognitionRequest = request

            self.recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                guard let self else { return }
                self.speechQueue.async { [weak self] in
                    guard let self else { return }
                    guard self.activeTurnId == turnId else { return }

                    if let result {
                        let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty {
                            self.latestText = text
                            if !result.isFinal {
                                let now = ProcessInfo.processInfo.systemUptime
                                if text != self.lastPartialPushedText && (now - self.lastPartialPushUptime >= self.partialThrottleInterval || self.lastPartialPushUptime == 0) {
                                    self.lastPartialPushedText = text
                                    self.lastPartialPushUptime = now
                                    let partialCb = self.onPartialResult
                                    partialCb?(turnId, text)
                                }
                            }
                        }

                        if result.isFinal {
                            let finalText = self.latestText
                            if !finalText.isEmpty {
                                self.completeActiveSessionLocked(
                                    turnId: turnId,
                                    outcome: SpeechFinalOutcome(ok: true, text: finalText)
                                )
                            } else {
                                self.completeActiveSessionLocked(
                                    turnId: turnId,
                                    outcome: SpeechFinalOutcome(ok: false, text: "", errorCode: "no_speech", message: "未识别到清晰语音")
                                )
                            }
                            return
                        }
                    }

                    if error != nil {
                        let fallbackText = self.latestText
                        if !fallbackText.isEmpty {
                            self.completeActiveSessionLocked(
                                turnId: turnId,
                                outcome: SpeechFinalOutcome(ok: true, text: fallbackText)
                            )
                        } else {
                            self.completeActiveSessionLocked(
                                turnId: turnId,
                                outcome: SpeechFinalOutcome(ok: false, text: "", errorCode: "no_speech", message: "未识别到清晰语音")
                            )
                        }
                    }
                }
            }

            onStarted?(true, nil, nil)
        }
    }

    /// 追加原始 16kHz Int16 mono PCM 二进制分片（按 seq 有序重排喂入，绝不乱序或丢尾）
    public func appendRawPCMChunk(id: String, seq: Int, pcmData: Data) {
        guard !pcmData.isEmpty else { return }
        speechQueue.async { [weak self] in
            guard let self else { return }
            guard self.activeTurnId == id, !self.hasAudioEnded else { return }
            let orderedChunks = self.chunkQueue.enqueue(seq: seq, data: pcmData)
            for chunk in orderedChunks {
                self.feedRawPCMChunkLocked(id: id, data: chunk)
            }
        }
    }

    /// 兼容入口：追加 Base64 PCM16 分片
    public func appendChunk(id: String, seq: Int, pcm16Base64: String) {
        guard let rawData = Data(base64Encoded: pcm16Base64, options: .ignoreUnknownCharacters) else {
            return
        }
        appendRawPCMChunk(id: id, seq: seq, pcmData: rawData)
    }

    /// 结束当前轮次收音并等待最终收敛（先按序冲刷所有残留尾包，再 endAudio + 2.5s 兜底结算）
    public func endSessionAndWait(id: String) async -> SpeechFinalOutcome {
        await withCheckedContinuation { cont in
            speechQueue.async { [weak self] in
                guard let self else {
                    cont.resume(returning: SpeechFinalOutcome(ok: false, text: "", errorCode: "cancelled", message: "语音服务已关闭"))
                    return
                }
                if let cached = self.completedOutcomes.removeValue(forKey: id) {
                    cont.resume(returning: cached)
                    return
                }
                guard self.activeTurnId == id else {
                    cont.resume(returning: SpeechFinalOutcome(ok: false, text: "", errorCode: "turn_not_found", message: "未找到对应的活跃语音会话"))
                    return
                }
                self.pendingWaiters[id, default: []].append { outcome in
                    cont.resume(returning: outcome)
                }
                self.endSessionLocked(id: id)
            }
        }
    }

    public func endSession(id: String) {
        speechQueue.async { [weak self] in
            self?.endSessionLocked(id: id)
        }
    }

    public func cancelActiveSession(id: String? = nil) {
        speechQueue.async { [weak self] in
            guard let self else { return }
            if let id, !id.isEmpty, let active = self.activeTurnId, active != id {
                return
            }
            self.cleanupActiveSessionLocked(cancelTask: true, resolveWaitersAsCancelled: true)
        }
    }

    // MARK: - 内部状态机（仅在 speechQueue 执行）

    private func feedRawPCMChunkLocked(id: String, data: Data) {
        guard activeTurnId == id, !hasAudioEnded, let request = recognitionRequest else { return }
        do {
            let decoded = try PCM16AudioHelper.decodeRawPCM16ToFloatBuffer(
                data: data,
                sampleRate: activeSampleRate,
                channels: activeChannels
            )
            request.append(decoded.buffer)
            accumulatedDurationSeconds += decoded.durationSeconds
            if accumulatedDurationSeconds >= PCM16AudioHelper.maxSessionDurationSeconds {
                endSessionLocked(id: id)
            }
        } catch {
            // 忽略单片异常，不影响已缓冲语音结算
        }
    }

    private func endSessionLocked(id: String) {
        guard activeTurnId == id, !hasAudioEnded else { return }
        // 结束收音前先冲刷有序缓冲队列里的剩余尾包，确保绝不丢尾字
        let tailChunks = chunkQueue.flushRemainingInOrder()
        for chunk in tailChunks {
            feedRawPCMChunkLocked(id: id, data: chunk)
        }

        hasAudioEnded = true
        recognitionRequest?.endAudio()

        finalizeFallbackTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: speechQueue)
        timer.schedule(deadline: .now() + finalizeFallbackSeconds)
        timer.setEventHandler { [weak self] in
            guard let self, self.activeTurnId == id else { return }
            let finalText = self.latestText
            if !finalText.isEmpty {
                self.completeActiveSessionLocked(turnId: id, outcome: SpeechFinalOutcome(ok: true, text: finalText))
            } else {
                self.completeActiveSessionLocked(
                    turnId: id,
                    outcome: SpeechFinalOutcome(ok: false, text: "", errorCode: "no_speech", message: "未识别到清晰语音")
                )
            }
        }
        finalizeFallbackTimer = timer
        timer.resume()
    }

    private func completeActiveSessionLocked(turnId: String, outcome: SpeechFinalOutcome) {
        guard activeTurnId == turnId else { return }
        cleanupActiveSessionLocked(cancelTask: false, resolveWaitersAsCancelled: false)
        recordAndEmitOutcomeLocked(turnId: turnId, outcome: outcome)
    }

    private func recordAndEmitOutcomeLocked(turnId: String, outcome: SpeechFinalOutcome) {
        if let waiters = pendingWaiters.removeValue(forKey: turnId), !waiters.isEmpty {
            for waiter in waiters {
                waiter(outcome)
            }
        } else {
            // 保留最近 8 条已完成结果，防止识别提前结束而 HTTP end 稍后到达
            if completedOutcomes.count >= 8 {
                completedOutcomes.removeAll(keepingCapacity: true)
            }
            completedOutcomes[turnId] = outcome
        }
        let cb = onFinalResult
        cb?(turnId, outcome.ok, outcome.text.isEmpty ? nil : outcome.text, outcome.errorCode, outcome.message)
    }

    private func cleanupActiveSessionLocked(cancelTask: Bool, resolveWaitersAsCancelled: Bool) {
        finalizeFallbackTimer?.cancel()
        finalizeFallbackTimer = nil

        let oldTurn = activeTurnId
        let req = recognitionRequest
        let task = recognitionTask
        activeTurnId = nil
        accumulatedDurationSeconds = 0.0
        chunkQueue.reset()
        latestText = ""
        lastPartialPushedText = ""
        lastPartialPushUptime = 0
        hasAudioEnded = false
        recognitionRequest = nil
        recognitionTask = nil
        activeRecognizer = nil

        req?.endAudio()
        if cancelTask {
            task?.cancel()
        } else {
            task?.finish()
        }

        if resolveWaitersAsCancelled, let oldTurn, let waiters = pendingWaiters.removeValue(forKey: oldTurn) {
            let cancelledOutcome = SpeechFinalOutcome(ok: false, text: "", errorCode: "cancelled", message: "语音识别已取消")
            for waiter in waiters {
                waiter(cancelledOutcome)
            }
        }
    }
}
