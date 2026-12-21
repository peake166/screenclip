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
    public static let maxSessionDurationSeconds: Double = 180.0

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

// MARK: - 实时边说边上屏文本追踪器（纯逻辑可测：防停顿重置丢前段 + 最小退格增量编辑 + 滚动接力归档）

public struct StreamingSpeechTextTracker {
    /// 单次同音字微调允许的最大退格上限（超过则安全降级防误删正文）
    public static let maxSafeAutoDeleteCount = 16

    /// 已锁定归档的前序句子（绝不被后续自动回删删穿）
    public private(set) var committedPrefix: String = ""
    /// 当前活跃识别段文本
    public private(set) var currentSegment: String = ""
    /// 当前活跃识别段首个语音分段的时间戳
    public private(set) var lastFirstSegmentTimestamp: TimeInterval? = nil
    /// 本轮已通过增量回调真实写入目标输入框的精确文本
    public private(set) var injectedOnScreen: String = ""

    public init() {}

    public mutating func reset() {
        committedPrefix = ""
        currentSegment = ""
        lastFirstSegmentTimestamp = nil
        injectedOnScreen = ""
    }

    public var fullText: String {
        committedPrefix + currentSegment
    }

    /// 吸收苹果离线识别引擎的新一条 partial/final 文本，自动检测句中停顿重置并归档前段，返回完整拼接文本。
    @discardableResult
    public mutating func applyPartial(text: String, firstSegmentTimestamp: TimeInterval?) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return fullText
        }

        if !currentSegment.isEmpty && shouldTreatAsEngineReset(newText: trimmed, newFirstTimestamp: firstSegmentTimestamp) {
            archiveCurrentSegment()
            currentSegment = trimmed
            lastFirstSegmentTimestamp = firstSegmentTimestamp
        } else {
            currentSegment = trimmed
            if let ts = firstSegmentTimestamp {
                lastFirstSegmentTimestamp = ts
            }
        }
        return fullText
    }

    /// 滚动接力切段前：把当前活跃段安全锁定进 committedPrefix，并重置当前段与时间戳。
    public mutating func commitCurrentSegmentForRollover() {
        archiveCurrentSegment()
        lastFirstSegmentTimestamp = nil
    }

    /// 计算从已上屏文本 `injectedOnScreen` 演进到 `targetFullText` 所需的最小退格数与新增文本。
    /// - 严格保护 `committedPrefix` 绝不被删穿；
    /// - 若极端抖动导致退格数超过 `maxSafeAutoDeleteCount`（16 字），安全降级为不狂删只做无重复安全追加；
    /// - 同步更新 `injectedOnScreen` 与真实屏幕状态严格一致。
    public mutating func computeIncrementalEdit(targetFullText: String) -> (deleteCount: Int, appendText: String) {
        if targetFullText == injectedOnScreen {
            return (0, "")
        }

        let oldChars = Array(injectedOnScreen)
        let newChars = Array(targetFullText)
        let committedChars = Array(committedPrefix)

        // 计算已上屏内容中与已归档前缀对齐的不可删穿保护边界
        let protectedLen = commonPrefixLength(oldChars, committedChars)
        let rawCommonLen = commonPrefixLength(oldChars, newChars)
        let effectiveCommonLen = max(rawCommonLen, protectedLen)
        let rawDeleteCount = max(0, oldChars.count - effectiveCommonLen)

        if rawDeleteCount > Self.maxSafeAutoDeleteCount {
            // 极端异常抖动安全降级：绝不狂删超过 16 字；仅当目标尾部存在未上屏新段时做安全追加
            let safeAppend: String
            if targetFullText.hasPrefix(injectedOnScreen) {
                safeAppend = String(targetFullText.dropFirst(injectedOnScreen.count))
            } else if !currentSegment.isEmpty && !injectedOnScreen.hasSuffix(currentSegment) && !committedPrefix.isEmpty && targetFullText.hasPrefix(committedPrefix) {
                // 已归档段后开启了全新段但旧段超 16 字无法安全回删：仅追加当前新段
                safeAppend = currentSegment
            } else if newChars.count > oldChars.count {
                safeAppend = String(newChars[oldChars.count...])
            } else {
                safeAppend = ""
            }
            if !safeAppend.isEmpty {
                injectedOnScreen += safeAppend
            }
            return (0, safeAppend)
        }

        let appendText: String
        if effectiveCommonLen < newChars.count {
            appendText = String(newChars[effectiveCommonLen...])
        } else {
            appendText = ""
        }

        // 严格按实际发送的退格与追加同步更新 injectedOnScreen
        let keptChars = Array(oldChars.prefix(oldChars.count - rawDeleteCount))
        injectedOnScreen = String(keptChars) + appendText
        return (rawDeleteCount, appendText)
    }

    /// 收敛最终交付结果：启用流式上屏且屏幕已实写内容时，严格以 `injectedOnScreen` 作为最终 `text`/`charCount`，
    /// 确保客户端按 `charCount` 撤回时绝不多删穿输入框前置老文字；屏幕为空时才回退 `fullText`（`alreadyInjected = false`）。
    public func resolveFinalOutcome(hasStreamingInjector: Bool) -> SpeechFinalOutcome {
        let targetFull = fullText
        if hasStreamingInjector {
            if !injectedOnScreen.isEmpty {
                return SpeechFinalOutcome(ok: true, text: injectedOnScreen, alreadyInjected: true)
            }
            if !targetFull.isEmpty {
                return SpeechFinalOutcome(ok: true, text: targetFull, alreadyInjected: false)
            }
            return SpeechFinalOutcome(ok: false, text: "", alreadyInjected: false, errorCode: "no_speech", message: "未识别到清晰语音")
        }
        if !targetFull.isEmpty {
            return SpeechFinalOutcome(ok: true, text: targetFull, alreadyInjected: false)
        }
        return SpeechFinalOutcome(ok: false, text: "", alreadyInjected: false, errorCode: "no_speech", message: "未识别到清晰语音")
    }

    private func shouldTreatAsEngineReset(newText: String, newFirstTimestamp: TimeInterval?) -> Bool {
        let hasReliableSameStartTimestamp: Bool
        if let prevTS = lastFirstSegmentTimestamp, let newTS = newFirstTimestamp {
            // 1) 首个语音段时间戳倒退或归零：典型 Apple 离线引擎重置信号
            if newTS + 0.05 < prevTS {
                return true
            }
            // 2) 时间戳大幅正向跳跃（>1.5s）且丢失原有前 3 字前缀：典型停顿后重开新段
            if (newTS - prevTS) > 1.5 && !sharesLeadingPrefix(currentSegment, newText, minChars: 3) {
                return true
            }
            // 同起点可靠时间戳（prevTS > 0 && newTS > 0 && 差值 <= 50ms）证明仍属同一句同音词修订
            hasReliableSameStartTimestamp = (prevTS > 0 && newTS > 0 && abs(newTS - prevTS) <= 0.05)
        } else {
            hasReliableSameStartTimestamp = false
        }

        // 仅在无可靠同起点时间戳时启用第 3 条纯文本骤短启发式，防止同音词改短被误归档成重复字
        guard !hasReliableSameStartTimestamp else {
            return false
        }

        // 3) 无时间戳或时间戳未刷新时的纯文本启发式：旧段 >= 4 字、新段显著变短且既非前缀也不共享前 3 字
        let oldCount = currentSegment.count
        let newCount = newText.count
        if oldCount >= 4 && newCount < oldCount {
            let droppedEnough = (oldCount - newCount >= 2) && (Double(newCount) <= Double(oldCount) * 0.65 || newCount <= 3)
            if droppedEnough
                && !sharesLeadingPrefix(currentSegment, newText, minChars: 3)
                && !currentSegment.hasPrefix(newText)
                && !newText.hasPrefix(currentSegment) {
                return true
            }
        }
        return false
    }

    private mutating func archiveCurrentSegment() {
        let seg = currentSegment.trimmingCharacters(in: .whitespacesAndNewlines)
        currentSegment = ""
        guard !seg.isEmpty else { return }
        if committedPrefix.isEmpty {
            committedPrefix = seg
            return
        }
        if committedPrefix.hasSuffix(seg) {
            return
        }
        // 避免首尾短重叠重复拼接（如前段末尾与新段头部重叠 >= 2 字）
        let prefixChars = Array(committedPrefix)
        let segChars = Array(seg)
        let maxOverlap = min(min(prefixChars.count, segChars.count), 12)
        var overlap = 0
        if maxOverlap >= 2 {
            for len in stride(from: maxOverlap, through: 2, by: -1) {
                if prefixChars.suffix(len).elementsEqual(segChars.prefix(len)) {
                    overlap = len
                    break
                }
            }
        }
        committedPrefix += String(segChars.dropFirst(overlap))
    }

    private func sharesLeadingPrefix(_ a: String, _ b: String, minChars: Int) -> Bool {
        let aChars = Array(a)
        let bChars = Array(b)
        let checkLen = min(minChars, min(aChars.count, bChars.count))
        guard checkLen > 0 else { return false }
        if aChars.count >= minChars && bChars.count >= minChars {
            return aChars.prefix(minChars).elementsEqual(bChars.prefix(minChars))
        }
        return aChars.prefix(checkLen).elementsEqual(bChars.prefix(checkLen))
    }

    private func commonPrefixLength(_ a: [Character], _ b: [Character]) -> Int {
        let limit = min(a.count, b.count)
        var idx = 0
        while idx < limit && a[idx] == b[idx] {
            idx += 1
        }
        return idx
    }
}

// MARK: - 滚动接力与快错熔断状态机（纯逻辑可测：B1 结束冲刷零切段 + B2 24 次停顿接力与 3 次快错熔断）

public struct SpeechLifecycleRolloverPolicy {
    public static let singleRequestRolloverSeconds: Double = 45.0
    public static let maxRolloverCount: Int = 24
    public static let maxConsecutiveFastErrors: Int = 3
    public static let fastErrorDurationThresholdSeconds: Double = 0.8
    public static let healthySegmentDurationThresholdSeconds: Double = 1.0
    public static let errorRolloverBackoffSeconds: TimeInterval = 0.15

    public enum AudioFeedDirective: Equatable {
        case none
        case rollover
        case endSession
    }

    public enum TaskCompletionDirective: Equatable {
        case finalize
        case rolloverImmediate
        case rolloverAfterBackoff(TimeInterval)
    }

    public private(set) var accumulatedDurationSeconds: Double = 0.0
    public private(set) var currentRequestDurationSeconds: Double = 0.0
    public private(set) var rolloverCount: Int = 0
    public private(set) var consecutiveFastErrorCount: Int = 0
    public private(set) var currentSegmentProducedText: Bool = false

    public init() {}

    public mutating func reset() {
        accumulatedDurationSeconds = 0.0
        currentRequestDurationSeconds = 0.0
        rolloverCount = 0
        consecutiveFastErrorCount = 0
        currentSegmentProducedText = false
    }

    /// 吸收一片解码后 PCM 时长并判定是否应触发 180s 封顶或 45s 滚动切段。
    /// 当 `allowLifecycleTransition == false`（如结束冲刷尾包）或 `hasAudioEnded == true` 时，绝不触发滚动切段或重入结束。
    public mutating func noteAudioDuration(
        _ seconds: Double,
        allowLifecycleTransition: Bool,
        hasAudioEnded: Bool
    ) -> AudioFeedDirective {
        let clamped = max(0.0, seconds)
        accumulatedDurationSeconds += clamped
        currentRequestDurationSeconds += clamped
        if currentRequestDurationSeconds >= Self.healthySegmentDurationThresholdSeconds {
            consecutiveFastErrorCount = 0
        }
        guard allowLifecycleTransition, !hasAudioEnded else {
            return .none
        }
        if accumulatedDurationSeconds >= PCM16AudioHelper.maxSessionDurationSeconds {
            return .endSession
        }
        if currentRequestDurationSeconds >= Self.singleRequestRolloverSeconds
            && rolloverCount < Self.maxRolloverCount {
            return .rollover
        }
        return .none
    }

    /// 当前识别段产出有效文本后重置连续快错计数
    public mutating func noteTextProducedInCurrentSegment() {
        currentSegmentProducedText = true
        consecutiveFastErrorCount = 0
    }

    /// 识别任务触发 isFinal 或 error 时判定是收敛结束、立即接力还是 150ms 退避接力
    public mutating func decideOnTaskEvent(
        isFinal: Bool,
        hasError: Bool,
        hasAudioEnded: Bool
    ) -> TaskCompletionDirective {
        guard !hasAudioEnded else {
            return .finalize
        }
        guard rolloverCount < Self.maxRolloverCount,
              accumulatedDurationSeconds < PCM16AudioHelper.maxSessionDurationSeconds else {
            return .finalize
        }
        if isFinal && !hasError {
            consecutiveFastErrorCount = 0
            return .rolloverImmediate
        }
        if hasError {
            let isFastError = (currentRequestDurationSeconds < Self.fastErrorDurationThresholdSeconds) && !currentSegmentProducedText
            if isFastError {
                consecutiveFastErrorCount += 1
                if consecutiveFastErrorCount >= Self.maxConsecutiveFastErrors {
                    return .finalize
                }
            } else {
                consecutiveFastErrorCount = 0
            }
            return .rolloverAfterBackoff(Self.errorRolloverBackoffSeconds)
        }
        return .finalize
    }

    /// 正式开始一次滚动切段时推进计数并复位单段状态
    public mutating func markRolloverStarted() {
        rolloverCount += 1
        currentRequestDurationSeconds = 0.0
        currentSegmentProducedText = false
    }
}

// MARK: - LocalSpeechRecognizer（Mac 本地离线中文语音识别，独立 speechQueue 零锁冲突）

public struct SpeechFinalOutcome: Equatable, Sendable {
    public let ok: Bool
    public let text: String
    public let charCount: Int
    public let alreadyInjected: Bool
    public let errorCode: String?
    public let message: String?

    public init(
        ok: Bool,
        text: String,
        alreadyInjected: Bool = false,
        errorCode: String? = nil,
        message: String? = nil
    ) {
        self.ok = ok
        self.text = text
        self.charCount = text.count
        self.alreadyInjected = alreadyInjected
        self.errorCode = errorCode
        self.message = message
    }
}

public final class LocalSpeechRecognizer: @unchecked Sendable {
    private let speechQueue = DispatchQueue(label: "com.local.screenclip.remote.speech", qos: .userInitiated)
    private let partialThrottleInterval: TimeInterval = 0.18
    private let partialTrailingFlushDelay: TimeInterval = 0.20
    private let finalizeFallbackSeconds: TimeInterval = 2.5

    // 以下会话状态全部严格只在 speechQueue 上读写
    private var activeTurnId: String?
    private var activeSampleRate: Int = 16000
    private var activeChannels: Int = 1
    private var rolloverPolicy = SpeechLifecycleRolloverPolicy()
    private var requestGeneration: UInt64 = 0
    private var chunkQueue = OrderedPCMChunkQueue()
    private var textTracker = StreamingSpeechTextTracker()
    private var lastPartialPushedText: String = ""
    private var lastPartialPushUptime: TimeInterval = 0
    private var hasAudioEnded: Bool = false
    private var activeRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var finalizeFallbackTimer: DispatchSourceTimer?
    private var partialTrailingFlushTimer: DispatchSourceTimer?
    private var errorRolloverBackoffTimer: DispatchSourceTimer?

    // 独立轻量叶子锁暴露活跃语音录音态，绝不通过 speechQueue.sync 读取以防死锁
    private let sessionActiveLock = NSLock()
    private var _isSessionActive: Bool = false

    // 已完成轮次结果缓存（防 endSessionAndWait 在识别提前完成之后才到达导致死等）
    private var completedOutcomes: [String: SpeechFinalOutcome] = [:]
    private var pendingWaiters: [String: [(SpeechFinalOutcome) -> Void]] = [:]

    /// 当前是否正处于活跃语音录音中（未结束收音），供空闲超时守卫防误判空闲
    public var isSessionActive: Bool {
        sessionActiveLock.lock()
        defer { sessionActiveLock.unlock() }
        return _isSessionActive
    }

    private func setSessionActiveFlag(_ active: Bool) {
        sessionActiveLock.lock()
        _isSessionActive = active
        sessionActiveLock.unlock()
    }

    public var onPartialResult: ((_ turnId: String, _ text: String) -> Void)?
    /// 实时增量上屏回调（严格在串行 speechQueue 同步触发，保证 partial 与结束尾差补齐绝对有序零重复）
    public var onIncrementalInject: ((_ turnId: String, _ deleteCount: Int, _ appendText: String) -> Void)?
    public var onFinalResult: ((_ turnId: String, _ ok: Bool, _ text: String?, _ errorCode: String?, _ message: String?) -> Void)?

    public init() {}

    deinit {
        finalizeFallbackTimer?.cancel()
        partialTrailingFlushTimer?.cancel()
        errorRolloverBackoffTimer?.cancel()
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

            self.activeTurnId = turnId
            self.activeSampleRate = sampleRate
            self.activeChannels = channels
            self.rolloverPolicy.reset()
            self.chunkQueue.reset()
            self.textTracker.reset()
            self.lastPartialPushedText = ""
            self.lastPartialPushUptime = 0
            self.hasAudioEnded = false
            self.setSessionActiveFlag(true)
            self.activeRecognizer = recognizer

            self.attachNewRecognitionTaskLocked(turnId: turnId, recognizer: recognizer)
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

    private func attachNewRecognitionTaskLocked(turnId: String, recognizer: SFSpeechRecognizer) {
        requestGeneration &+= 1
        let capturedGen = requestGeneration

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        self.recognitionRequest = request

        self.recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            self.speechQueue.async { [weak self] in
                guard let self else { return }
                guard self.activeTurnId == turnId, self.requestGeneration == capturedGen else { return }

                if let result {
                    let rawText = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    let firstSegTS = result.bestTranscription.segments.first?.timestamp
                    if !rawText.isEmpty {
                        self.rolloverPolicy.noteTextProducedInCurrentSegment()
                        let fullText = self.textTracker.applyPartial(text: rawText, firstSegmentTimestamp: firstSegTS)
                        if !result.isFinal {
                            let now = ProcessInfo.processInfo.systemUptime
                            if fullText != self.lastPartialPushedText {
                                if now - self.lastPartialPushUptime >= self.partialThrottleInterval || self.lastPartialPushUptime == 0 {
                                    self.cancelPartialTrailingFlushTimerLocked()
                                    self.pushPartialSnapshotLocked(turnId: turnId, fullText: fullText, uptime: now)
                                } else {
                                    // 前沿节流跳过时挂一个 200ms 尾缘刷新定时器，保证用户停顿瞬间立刻看到完整尾字
                                    self.schedulePartialTrailingFlushTimerLocked(turnId: turnId, generation: capturedGen)
                                }
                            }
                        }
                    }

                    if result.isFinal {
                        switch self.rolloverPolicy.decideOnTaskEvent(
                            isFinal: true,
                            hasError: false,
                            hasAudioEnded: self.hasAudioEnded
                        ) {
                        case .rolloverImmediate:
                            self.rolloverRecognitionRequestLocked(turnId: turnId)
                        case .rolloverAfterBackoff(let delay):
                            self.scheduleErrorRolloverBackoffLocked(turnId: turnId, generation: capturedGen, delaySeconds: delay)
                        case .finalize:
                            self.finalizeWithCurrentTrackerLocked(turnId: turnId)
                        }
                        return
                    }
                }

                if error != nil {
                    switch self.rolloverPolicy.decideOnTaskEvent(
                        isFinal: false,
                        hasError: true,
                        hasAudioEnded: self.hasAudioEnded
                    ) {
                    case .rolloverImmediate:
                        self.rolloverRecognitionRequestLocked(turnId: turnId)
                    case .rolloverAfterBackoff(let delay):
                        // 错误接力增加 150ms 退避延迟，杜绝紧循环打爆系统语音守护进程
                        self.scheduleErrorRolloverBackoffLocked(turnId: turnId, generation: capturedGen, delaySeconds: delay)
                    case .finalize:
                        self.finalizeWithCurrentTrackerLocked(turnId: turnId)
                    }
                }
            }
        }
    }

    private func pushPartialSnapshotLocked(turnId: String, fullText: String, uptime: TimeInterval) {
        lastPartialPushedText = fullText
        lastPartialPushUptime = uptime
        emitIncrementalEditLocked(turnId: turnId, targetFullText: fullText)
        let partialCb = onPartialResult
        partialCb?(turnId, fullText)
    }

    private func schedulePartialTrailingFlushTimerLocked(turnId: String, generation: UInt64) {
        guard partialTrailingFlushTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: speechQueue)
        timer.schedule(deadline: .now() + partialTrailingFlushDelay)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.cancelPartialTrailingFlushTimerLocked()
            guard self.activeTurnId == turnId,
                  !self.hasAudioEnded,
                  self.requestGeneration == generation else {
                return
            }
            let latestFull = self.textTracker.fullText
            guard !latestFull.isEmpty, latestFull != self.lastPartialPushedText else { return }
            self.pushPartialSnapshotLocked(
                turnId: turnId,
                fullText: latestFull,
                uptime: ProcessInfo.processInfo.systemUptime
            )
        }
        partialTrailingFlushTimer = timer
        timer.resume()
    }

    private func cancelPartialTrailingFlushTimerLocked() {
        partialTrailingFlushTimer?.cancel()
        partialTrailingFlushTimer = nil
    }

    private func scheduleErrorRolloverBackoffLocked(turnId: String, generation: UInt64, delaySeconds: TimeInterval) {
        cancelPartialTrailingFlushTimerLocked()
        cancelErrorRolloverBackoffTimerLocked()
        let timer = DispatchSource.makeTimerSource(queue: speechQueue)
        timer.schedule(deadline: .now() + max(0.02, delaySeconds))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.cancelErrorRolloverBackoffTimerLocked()
            guard self.activeTurnId == turnId,
                  !self.hasAudioEnded,
                  self.requestGeneration == generation else {
                return
            }
            self.rolloverRecognitionRequestLocked(turnId: turnId)
        }
        errorRolloverBackoffTimer = timer
        timer.resume()
    }

    private func cancelErrorRolloverBackoffTimerLocked() {
        errorRolloverBackoffTimer?.cancel()
        errorRolloverBackoffTimer = nil
    }

    private func rolloverRecognitionRequestLocked(turnId: String) {
        guard activeTurnId == turnId, !hasAudioEnded, let recognizer = activeRecognizer else { return }
        cancelPartialTrailingFlushTimerLocked()
        cancelErrorRolloverBackoffTimerLocked()

        // 切段前先将当前段尚未推送的增量刷上屏，再锁定归档进 committedPrefix
        let preRolloverText = textTracker.fullText
        if !preRolloverText.isEmpty {
            emitIncrementalEditLocked(turnId: turnId, targetFullText: preRolloverText)
        }
        textTracker.commitCurrentSegmentForRollover()
        rolloverPolicy.markRolloverStarted()

        let oldReq = recognitionRequest
        let oldTask = recognitionTask
        recognitionRequest = nil
        recognitionTask = nil

        // 先递增 generation 并挂上新任务，彻底屏蔽旧 task 退场后的任何滞后回调
        attachNewRecognitionTaskLocked(turnId: turnId, recognizer: recognizer)

        oldReq?.endAudio()
        oldTask?.finish()
    }

    private func emitIncrementalEditLocked(turnId: String, targetFullText: String) {
        guard let injectCb = onIncrementalInject else { return }
        let edit = textTracker.computeIncrementalEdit(targetFullText: targetFullText)
        if edit.deleteCount > 0 || !edit.appendText.isEmpty {
            injectCb(turnId, edit.deleteCount, edit.appendText)
        }
    }

    private func finalizeWithCurrentTrackerLocked(turnId: String) {
        cancelPartialTrailingFlushTimerLocked()
        cancelErrorRolloverBackoffTimerLocked()
        let finalText = textTracker.fullText
        let hasStreamingInjector = (onIncrementalInject != nil)
        if !finalText.isEmpty {
            emitIncrementalEditLocked(turnId: turnId, targetFullText: finalText)
        }
        let outcome = textTracker.resolveFinalOutcome(hasStreamingInjector: hasStreamingInjector)
        completeActiveSessionLocked(turnId: turnId, outcome: outcome)
    }

    private func feedRawPCMChunkLocked(id: String, data: Data, allowLifecycleTransition: Bool = true) {
        guard activeTurnId == id,
              (!hasAudioEnded || !allowLifecycleTransition),
              let request = recognitionRequest else {
            return
        }
        do {
            let decoded = try PCM16AudioHelper.decodeRawPCM16ToFloatBuffer(
                data: data,
                sampleRate: activeSampleRate,
                channels: activeChannels
            )
            request.append(decoded.buffer)
            switch rolloverPolicy.noteAudioDuration(
                decoded.durationSeconds,
                allowLifecycleTransition: allowLifecycleTransition,
                hasAudioEnded: hasAudioEnded
            ) {
            case .none:
                break
            case .endSession:
                endSessionLocked(id: id)
            case .rollover:
                rolloverRecognitionRequestLocked(turnId: id)
            }
        } catch {
            // 忽略单片异常，不影响已缓冲语音结算
        }
    }

    private func endSessionLocked(id: String) {
        guard activeTurnId == id, !hasAudioEnded else { return }
        // 先置 hasAudioEnded = true 并取消节流/退避定时器，彻底杜绝尾包冲刷期间触发切段或重入 endSessionLocked
        hasAudioEnded = true
        setSessionActiveFlag(false)
        cancelPartialTrailingFlushTimerLocked()
        cancelErrorRolloverBackoffTimerLocked()

        // 结束收音前按序冲刷残留尾包（allowLifecycleTransition: false 绝不扔掉尾包切空请求）
        let tailChunks = chunkQueue.flushRemainingInOrder()
        for chunk in tailChunks {
            feedRawPCMChunkLocked(id: id, data: chunk, allowLifecycleTransition: false)
        }

        recognitionRequest?.endAudio()

        finalizeFallbackTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: speechQueue)
        timer.schedule(deadline: .now() + finalizeFallbackSeconds)
        timer.setEventHandler { [weak self] in
            guard let self, self.activeTurnId == id else { return }
            self.finalizeWithCurrentTrackerLocked(turnId: id)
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
        cancelPartialTrailingFlushTimerLocked()
        cancelErrorRolloverBackoffTimerLocked()

        let oldTurn = activeTurnId
        let req = recognitionRequest
        let task = recognitionTask
        requestGeneration &+= 1
        activeTurnId = nil
        rolloverPolicy.reset()
        chunkQueue.reset()
        textTracker.reset()
        lastPartialPushedText = ""
        lastPartialPushUptime = 0
        hasAudioEnded = false
        setSessionActiveFlag(false)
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
            let cancelledOutcome = SpeechFinalOutcome(ok: false, text: "", alreadyInjected: false, errorCode: "cancelled", message: "语音识别已取消")
            for waiter in waiters {
                waiter(cancelledOutcome)
            }
        }
    }
}
