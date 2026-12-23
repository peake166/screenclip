import Foundation
import CoreGraphics
import AVFoundation
import CryptoKit

// MARK: - 极简零依赖测试运行器

private var totalAssertions = 0
private var failedAssertions = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: String = #file, line: Int = #line) {
    totalAssertions += 1
    if !condition() {
        failedAssertions += 1
        fputs("FAIL [\(URL(fileURLWithPath: file).lastPathComponent):\(line)] \(message)\n", stderr)
    }
}

private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String, file: String = #file, line: Int = #line) {
    totalAssertions += 1
    if actual != expected {
        failedAssertions += 1
        fputs("FAIL [\(URL(fileURLWithPath: file).lastPathComponent):\(line)] \(message) | expected=\(expected) actual=\(actual)\n", stderr)
    }
}

private func makeTempDir(_ prefix: String) -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func posixPermissions(of path: String) -> Int? {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
          let perms = attrs[.posixPermissions] as? NSNumber else {
        return nil
    }
    return perms.intValue & 0o777
}

private func httpRequestSync(
    url: URL,
    method: String = "GET",
    token: String? = nil,
    body: Data? = nil,
    contentType: String = "application/json"
) -> (status: Int, data: Data) {
    var req = URLRequest(url: url)
    req.httpMethod = method
    req.timeoutInterval = 3.0
    if let token {
        req.setValue(token, forHTTPHeaderField: "X-SC-Token")
    }
    if let body {
        req.httpBody = body
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
    }
    let sem = DispatchSemaphore(value: 0)
    var outStatus = -1
    var outData = Data()
    URLSession.shared.dataTask(with: req) { data, resp, _ in
        if let http = resp as? HTTPURLResponse {
            outStatus = http.statusCode
        }
        if let data {
            outData = data
        }
        sem.signal()
    }.resume()
    _ = sem.wait(timeout: .now() + 3.5)
    return (outStatus, outData)
}

// MARK: - 1. UnicodeChunker 测试

private func testUnicodeChunker() {
    expectEqual(UnicodeChunker.chunk("").count, 0, "空串应返回空数组")

    let samples = [
        "你好，世界！ScreenClip 远程控制测试——支持中英文、全角标点《》【】！",
        "发送火箭🚀和全家福👨‍👩‍👧‍👦还有罕见字𠮷𠮷𠮷测试分块拼接还原！",
        "123456789012345🚀abcdef",
        "👨‍👩‍👧‍👦👨‍👩‍👧‍👦👨‍👩‍👧‍👦🚀🚀🚀"
    ]

    for sample in samples {
        let chunks = UnicodeChunker.chunk(sample, maxUTF16CodeUnits: 16)
        expect(!chunks.isEmpty, "非空样本应产生至少 1 块: \(sample)")
        var rebuiltUnits: [UInt16] = []
        for (idx, chunk) in chunks.enumerated() {
            expect(chunk.count >= 1 && chunk.count <= 16, "样本第 \(idx) 块长度应在 1...16 之间")
            expect(!UnicodeChunker.containsIsolatedSurrogate(chunk), "样本第 \(idx) 块绝不能包含孤立代理对")
            rebuiltUnits.append(contentsOf: chunk)
        }
        let rebuilt = String(utf16CodeUnits: rebuiltUnits, count: rebuiltUnits.count)
        expectEqual(rebuilt, sample, "分块拼接后应 100% 还原原文")
    }

    let boundaryChunks = UnicodeChunker.chunk("123456789012345🚀abcdef", maxUTF16CodeUnits: 16)
    expectEqual(boundaryChunks.count, 2, "边界样本应切为 2 块")
    expectEqual(boundaryChunks[0].count, 15, "第 16 位遇到高代理时应回退到 15 码元")
    expectEqual(String(utf16CodeUnits: boundaryChunks[1], count: boundaryChunks[1].count), "🚀abcdef", "第 2 块应以完整 🚀 开头")

    // String.count 撤回计数核对（Emoji 计 1 个字符簇，绝不按 UTF-16 多删）
    let voiceResp = CompanionVoiceEndResponse(ok: true, text: "你好🚀世界")
    expectEqual(voiceResp.charCount, 5, "CompanionVoiceEndResponse.charCount 必须严格按 Swift String.count 计数")
}

// MARK: - 2. W3CKeyMap 与高危键拦截测试

private func testW3CKeyMap() {
    expectEqual(W3CKeyMap.keyCode(for: "KeyA"), 0x00, "KeyA -> 0x00")
    expectEqual(W3CKeyMap.keyCode(for: "KeyV"), 0x09, "KeyV -> 0x09")
    expectEqual(W3CKeyMap.keyCode(for: "Enter"), 0x24, "Enter -> 0x24")
    expectEqual(W3CKeyMap.keyCode(for: "Backspace"), 0x33, "Backspace -> 0x33")
    expectEqual(W3CKeyMap.keyCode(for: "Escape"), 0x35, "Escape -> 0x35")
    expectEqual(W3CKeyMap.keyCode(for: "ArrowLeft"), 0x7B, "ArrowLeft -> 0x7B")
    expectEqual(W3CKeyMap.keyCode(for: "ArrowRight"), 0x7C, "ArrowRight -> 0x7C")
    expectEqual(W3CKeyMap.keyCode(for: "a"), 0x00, "单字符别名 a -> 0x00")

    expect(W3CKeyMap.isBlockedSystemShortcut(code: "Power"), "Power 必须拦截")
    expect(W3CKeyMap.isBlockedSystemShortcut(code: "Sleep"), "Sleep 必须拦截")
    expect(W3CKeyMap.isBlockedSystemShortcut(code: "LockScreen"), "LockScreen 必须拦截")
    expect(W3CKeyMap.isBlockedSystemShortcut(code: "KeyQ", modifiers: ["ctrl", "cmd"]), "Ctrl+Cmd+Q 锁屏必须拦截")
    expect(W3CKeyMap.isBlockedSystemShortcut(code: "KeyQ", modifiers: ["shift", "cmd"]), "Shift+Cmd+Q 注销必须拦截")

    expect(!W3CKeyMap.isBlockedSystemShortcut(code: "KeyC", modifiers: ["cmd"]), "Cmd+C 不应拦截")
    expect(!W3CKeyMap.isBlockedSystemShortcut(code: "KeyV", modifiers: ["shift", "cmd"]), "⇧⌘V 不应拦截")
    expect(W3CKeyMap.isScreenClipClipboardHotkey(code: "KeyV", modifiers: ["shift", "cmd"]), "应识别 ⇧⌘V")
    expect(!W3CKeyMap.isScreenClipClipboardHotkey(code: "KeyV", modifiers: ["cmd"]), "不应误判普通 ⌘V")
    expect(W3CKeyMap.isHostIPCAction("screenclip_clipboard"), "screenclip_clipboard 应走主进程 IPC")
    expect(!W3CKeyMap.isHostIPCAction("space_left"), "space_left 不应误判为主进程 IPC")
}

// MARK: - 3. 8 档分辨率白名单、Token 持久化与 10 次失败限流测试

private func testResolutionsAndAuthLimiter() {
    let expectedResolutions = [
        "1152x648", "1280x720", "1440x810", "1536x864",
        "1680x945", "1920x1080", "2048x1152", "2560x1440"
    ]
    expectEqual(CompanionResolutionOption.whitelistLabels, expectedResolutions, "8 档分辨率必须与 /api/status 契约 100% 一致")
    expectEqual(CompanionResolutionOption.validated(width: 1152, height: 648)?.label, "1152x648", "1152x648 应通过白名单")
    expectEqual(CompanionResolutionOption.validated(width: 1680, height: 945)?.label, "1680x945", "1680x945 应通过白名单")
    expectEqual(CompanionResolutionOption.validated(width: 2560, height: 1440)?.label, "2560x1440", "2560x1440 应通过白名单")
    expect(CompanionResolutionOption.validated(width: 1920, height: 1200) == nil, "非 16:9 1920x1200 必须拦截")
    expect(CompanionResolutionOption.validated(width: 0, height: 0) == nil, "零宽高必须拦截")

    // Token 持久化与 0600 权限
    let dir = makeTempDir("sc-token-test")
    defer { try? FileManager.default.removeItem(at: dir) }
    let tokenURL = dir.appendingPathComponent("companion-token")
    let store = CompanionTokenStore(fileURL: tokenURL)

    let firstToken = store.loadOrCreate()
    expectEqual(firstToken.count, 8, "默认配对码应为 8 位")
    expectEqual(posixPermissions(of: tokenURL.path), 0o600, "companion-token 文件权限必须为 0600")
    expectEqual(store.loadOrCreate(), firstToken, "重复 loadOrCreate 必须稳定复用同一配对码")
    let regen = try! store.regenerate()
    expectEqual(regen.count, 8, "刷新后配对码仍为 8 位")
    expectEqual(store.readExisting(), regen, "刷新后磁盘配对码应更新")

    // 鉴权器：错 1..9 返回 unauthorized，第 10 次触发临时限流，冷却期后恢复
    let limiter = CompanionAuthLimiter(token: "ABCD2345", maxFailedAttempts: 10, lockoutDurationSeconds: 60.0)
    expectEqual(limiter.verify(headerToken: "abcd2345", now: 100.0), .authorized, "合法 token（大小写不敏感）应放行")
    for attempt in 1...9 {
        let res = limiter.verify(headerToken: "WRONG000", now: 100.0 + Double(attempt))
        expectEqual(res, .unauthorized(remainingAttempts: 10 - attempt), "第 \(attempt) 次错误应返回 unauthorized")
    }
    let tenth = limiter.verify(headerToken: "WRONG000", now: 110.0)
    expectEqual(tenth, .rateLimited(retryAfterSeconds: 60), "连续第 10 次错误必须触发 60s 临时限流")
    // 限流期间即使携带正确 token 仍被锁定保护
    expectEqual(limiter.verify(headerToken: "ABCD2345", now: 130.0), .rateLimited(retryAfterSeconds: 40), "冷却期内必须维持限流保护")
    // 冷却期过后恢复正常认证
    expectEqual(limiter.verify(headerToken: "ABCD2345", now: 171.0), .authorized, "冷却期结束后正确 token 应恢复放行")
}

// MARK: - 4. KeyCodeMapper 全 95 个可打印 ASCII 字符硬件键码映射自测

private func testKeyCodeMapperAll95ASCII() {
    let report = KeyCodeMapper.runUnitTests()
    for err in report.errors {
        expect(false, err)
    }
    expectEqual(report.failed, 0, "KeyCodeMapper 全 95 可打印 ASCII 字符映射必须零失败")
    expect(report.passed >= 220, "KeyCodeMapper 内置断言数量应完整执行（实际 \(report.passed)）")
    expectEqual(KeyCodeMapper.keyCodeShiftLeft, 0x38, "ShiftLeft 硬件键码应为 0x38")
    expectEqual(KeyCodeMapper.keyCodeReturn, 0x24, "Return 硬件键码应为 0x24")
}

// MARK: - 5. 有序 PCM16 语音队列与二进制解码测试

private func testOrderedPCMQueueAndDecoder() {
    var q = OrderedPCMChunkQueue()
    let c0 = Data([0x01, 0x00, 0x02, 0x00])
    let c1 = Data([0x03, 0x00, 0x04, 0x00])
    let c2 = Data([0x05, 0x00, 0x06, 0x00])
    let c4 = Data([0x09, 0x00, 0x0A, 0x00])

    // 乱序到达：先到 seq=1 -> 暂存
    expectEqual(q.enqueue(seq: 1, data: c1).count, 0, "seq=1 提前到达应暂存等待 seq=0")
    expectEqual(q.pendingCount, 1, "缓冲区应有 1 片")
    // 再到 seq=0 -> 连续吐出 [c0, c1]
    expectEqual(q.enqueue(seq: 0, data: c0), [c0, c1], "seq=0 到达后应按序释放 [c0, c1]")
    // 重复旧包 seq=0 -> 忽略
    expectEqual(q.enqueue(seq: 0, data: c0).count, 0, "重复旧包 seq=0 应去重忽略")
    // 正常 seq=2
    expectEqual(q.enqueue(seq: 2, data: c2), [c2], "seq=2 应立即直通")
    // 尾包跳号 seq=4（假设 seq=3 丢失），结束时 flushRemainingInOrder 绝不丢尾包 c4
    expectEqual(q.enqueue(seq: 4, data: c4).count, 0, "跳号 seq=4 暂存")
    expectEqual(q.flushRemainingInOrder(), [c4], "结束冲刷必须按序吐出剩余尾包 c4，绝不丢尾")
    expectEqual(q.pendingCount, 0, "冲刷后缓冲清空")

    // 原始二进制 PCM16 解码测试（16kHz mono 100 帧 = 200 字节）
    var pcmBytes = Data(capacity: 200)
    for i in 0..<100 {
        let sample = Int16(i * 100)
        pcmBytes.append(UInt8(truncatingIfNeeded: sample))
        pcmBytes.append(UInt8(truncatingIfNeeded: sample >> 8))
    }
    if let decoded = try? PCM16AudioHelper.decodeRawPCM16ToFloatBuffer(data: pcmBytes, sampleRate: 16000, channels: 1) {
        expectEqual(decoded.byteCount, 200, "PCM16 原始字节数应为 200")
        expectEqual(Int(decoded.buffer.frameLength), 100, "PCM16 帧数应为 100")
        expect(abs(decoded.durationSeconds - 0.00625) < 0.0001, "100 帧 @16kHz 时长应为 6.25ms")
    } else {
        expect(false, "合法 PCM16 二进制解码失败")
    }

    // 奇数字节必须拒绝
    do {
        _ = try PCM16AudioHelper.decodeRawPCM16ToFloatBuffer(data: Data([0x01, 0x02, 0x03]), sampleRate: 16000)
        expect(false, "奇数字节 PCM16 必须抛出 unalignedPCM16")
    } catch let err as PCM16AudioHelper.DecodeError {
        expectEqual(err, .unalignedPCM16, "奇数字节错误码应为 unalignedPCM16")
    } catch {
        expect(false, "错误类型不符合预期")
    }
}

// MARK: - 6. RestoreBaselineState 与 NDJSON IPC 编解码测试

private func testRestoreBaselineAndIPC() {
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()

    let baseline = RestoreBaselineState(
        displayID: 3,
        originalMode: DisplayModeSpec(width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 120.0, isHiDPI: true),
        originalDDCBrightness: 7,
        originalDDCContrast: 50,
        originalDDCRedGain: 50,
        originalDDCGreenGain: 49,
        originalDDCBlueGain: 49,
        standbyMode: .off,
        recordedAt: 1734567890.0
    )
    if let data = try? encoder.encode(baseline),
       let decoded = try? decoder.decode(RestoreBaselineState.self, from: data) {
        expectEqual(decoded, baseline, "5 通道 DDC 基线 JSON 往返一致")
    } else {
        expect(false, "RestoreBaselineState 往返失败")
    }

    let legacyJSON = """
    {"displayID":3,"originalDDCBrightness":10,"originalMode":{"height":1080,"isHiDPI":true,"pixelHeight":2160,"pixelWidth":3840,"refreshRate":120,"width":1920},"recordedAt":1734567890,"standbyMode":"off"}
    """
    if let legacy = try? decoder.decode(RestoreBaselineState.self, from: Data(legacyJSON.utf8)) {
        expectEqual(legacy.originalDDCBrightness, 10, "旧版基线亮度兼容解码正确")
        expect(legacy.originalDDCContrast == nil && legacy.originalDDCRedGain == nil, "旧版缺省通道应兼容解码为 nil")
    } else {
        expect(false, "旧版基线 JSON 解码失败")
    }

    let hostMsg = HostToHelperIPCMessage(
        type: "submit_sunshine_pin",
        companionPort: 19450,
        companionToken: "ABCD2345",
        enableSunshine: true,
        defaultDDCDim: true,
        defaultBlackout: false,
        pin: "4829"
    )
    if let line = try? NDJSONCodec.encodeLine(hostMsg),
       let decoded = try? NDJSONCodec.decodeLine(HostToHelperIPCMessage.self, from: Data(line.dropLast())) {
        expectEqual(decoded, hostMsg, "HostToHelperIPCMessage NDJSON 往返一致")
    } else {
        expect(false, "HostToHelperIPCMessage 往返失败")
    }

    let helperMsg = HelperToHostIPCMessage(
        type: "status",
        pid: 1234,
        companionPort: 19450,
        sunshineInstalled: true,
        sunshineRunning: true,
        displayPreset: "landscape_1152",
        ddcDimmed: true,
        blackoutEnabled: false,
        virtualPortrait: false
    )
    if let line = try? NDJSONCodec.encodeLine(helperMsg),
       let decoded = try? NDJSONCodec.decodeLine(HelperToHostIPCMessage.self, from: Data(line.dropLast())) {
        expectEqual(decoded, helperMsg, "HelperToHostIPCMessage NDJSON 往返一致")
    } else {
        expect(false, "HelperToHostIPCMessage 往返失败")
    }
}

// MARK: - 7. SunshineManager 隔离配置、-0 PIN 写入与强杀清理测试（用隔离 Mock 脚本实跑）

private func testSunshineManagerLifecycle() {
    let dir = makeTempDir("sc-sunshine-mgr")
    defer { try? FileManager.default.removeItem(at: dir) }

    // 7.1 未安装路径应给出清晰中文引导错误而不崩溃
    let missingMgr = SunshineManager(executablePath: dir.appendingPathComponent("NoSuchSunshine").path, configDirectoryURL: dir.appendingPathComponent("cfg-missing"))
    expect(!missingMgr.isInstalled, "不存在的可执行文件 isInstalled 应为 false")
    do {
        try missingMgr.start()
        expect(false, "未安装 Sunshine 时 start() 必须抛出 notInstalled")
    } catch let err as SunshineManagerError {
        if case .notInstalled = err {
            expect(err.localizedDescription.contains("Sunshine"), "未安装错误应包含中文安装引导")
        } else {
            expect(false, "错误类型应为 notInstalled")
        }
    } catch {
        expect(false, "捕获到非预期错误")
    }

    // 7.2 创建本地 Mock 可执行脚本验证 -0 参数、隔离配置 0700/0600、stdin PIN 写入与 stop() 彻底清理
    let pinCaptureFile = dir.appendingPathComponent("captured-pin.txt")
    let argsCaptureFile = dir.appendingPathComponent("captured-args.txt")
    let mockScriptURL = dir.appendingPathComponent("mock-sunshine.sh")
    let scriptBody = [
        "#!/bin/sh",
        "printf '%s\\n' \"$@\" > \"\(argsCaptureFile.path)\"",
        "while IFS= read -r line; do",
        "  printf '%s\\n' \"$line\" >> \"\(pinCaptureFile.path)\"",
        "done",
        "sleep 30"
    ].joined(separator: "\n") + "\n"
    try! scriptBody.write(to: mockScriptURL, atomically: true, encoding: .utf8)
    try! FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mockScriptURL.path)

    let cfgDir = dir.appendingPathComponent("sunshine-isolated")
    let mgr = SunshineManager(executablePath: mockScriptURL.path, configDirectoryURL: cfgDir)
    expect(mgr.isInstalled, "Mock 可执行脚本应被识别为已安装")

    try! mgr.start()
    expect(mgr.isRunning, "start() 后 SunshineManager 应处于运行态")
    expect(mgr.processIdentifier != nil, "运行态应暴露子进程 PID")
    expectEqual(posixPermissions(of: cfgDir.path), 0o700, "隔离配置目录权限必须为 0700")
    expectEqual(posixPermissions(of: mgr.configFileURL.path), 0o600, "sunshine.conf 权限必须为 0600")
    let confText = (try? String(contentsOf: mgr.configFileURL, encoding: .utf8)) ?? ""
    expect(confText.contains("sunshine_name = ScreenClip-Mac"), "sunshine.conf 应包含 ScreenClip-Mac")
    expect(confText.contains("address_family = both"), "sunshine.conf 必须开启 address_family = both 支持 IPv4+IPv6 双栈")
    expect(confText.contains("min_log_level = info"), "sunshine.conf 应包含 min_log_level = info")
    expect(confText.contains("file_apps = \(mgr.appsFileURL.path)"), "sunshine.conf 应指向隔离 apps.json")

    // 非法 PIN 拦截
    do {
        try mgr.submitPairingPIN("12ab")
        expect(false, "非 4 位数字 PIN 必须拦截")
    } catch let err as SunshineManagerError {
        expectEqual(err, .invalidPIN, "非法 PIN 应返回 invalidPIN")
    } catch {
        expect(false, "错误类型不符合预期")
    }

    // 合法 4 位 PIN 经 -0 stdin 管道送达
    try! mgr.submitPairingPIN("5927")
    var capturedPIN = ""
    let pinDeadline = Date().addingTimeInterval(1.5)
    while capturedPIN.isEmpty && Date() < pinDeadline {
        usleep(20_000)
        capturedPIN = ((try? String(contentsOf: pinCaptureFile, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    expectEqual(capturedPIN, "5927", "4 位 PIN 码必须通过 stdin 管道准确送达 Sunshine -0 进程")
    let capturedArgs = (try? String(contentsOf: argsCaptureFile, encoding: .utf8)) ?? ""
    expect(capturedArgs.contains("-0") && capturedArgs.contains(mgr.configFileURL.path), "启动参数必须含 -0 与隔离 sunshine.conf 路径")

    // stop() 彻底终止进程
    let runningPID = mgr.processIdentifier!
    mgr.stop()
    expect(!mgr.isRunning, "stop() 后 isRunning 必须为 false")
    expect(kill(runningPID, 0) != 0, "stop() 后子进程必须被彻底终止，零残留")

    // 7.3 日志观测器单测（64 行上限 + 缺录屏权限识别 + 就绪态识别）
    let logMgr = SunshineManager(executablePath: mockScriptURL.path, configDirectoryURL: dir.appendingPathComponent("cfg-log"))
    expect(!logMgr.isReady && !logMgr.screenCapturePermissionMissing, "初始态 isReady 与 screenCapturePermissionMissing 必须为 false")
    for idx in 1...70 {
        logMgr.ingestLogLine("Info: sample line #\(idx)")
    }
    expectEqual(logMgr.recentLogLines.count, 64, "日志环形缓冲必须严格上限 64 行")
    expectEqual(logMgr.recentLogLines.first, "Info: sample line #7", "超出 64 行应丢弃最早日志")
    logMgr.ingestLogLine("Warning: No screen capture permission granted")
    expect(logMgr.screenCapturePermissionMissing, "必须实时识别 No screen capture permission")
    logMgr.ingestLogLine("Info: Successfully registered DNS service")
    expect(logMgr.isReady, "必须实时识别 Successfully registered DNS service 为就绪态")

    let logMgr2 = SunshineManager(executablePath: mockScriptURL.path, configDirectoryURL: dir.appendingPathComponent("cfg-log-2"))
    logMgr2.ingestLogLine("Info: Starting main loop")
    expect(logMgr2.isReady, "必须实时识别 Starting main loop 为就绪态")
}

// MARK: - 7.5 真实 /Applications/Sunshine.app 隔离启停与 PIN 管道实测（消灭 Mock 假绿灯）

private func testRealSunshineBinaryIsolatedLifecycle() {
    let realPath = SunshineManager.defaultExecutablePath
    guard FileManager.default.isExecutableFile(atPath: realPath) else {
        print("SKIP real Sunshine binary test (not installed at \(realPath))")
        return
    }

    let dir = makeTempDir("sc-real-sunshine-test")
    defer { try? FileManager.default.removeItem(at: dir) }

    let cfgDir = dir.appendingPathComponent("sunshine-isolated", isDirectory: true)
    let mgr = SunshineManager(executablePath: realPath, configDirectoryURL: cfgDir, hostName: "ScreenClip-Test")
    expect(mgr.isInstalled, "真实 Sunshine.app 必须被识别为已安装")

    do {
        try mgr.start()
    } catch {
        expect(false, "真实 Sunshine 隔离启动失败：\(error.localizedDescription)")
        return
    }

    let pid = mgr.processIdentifier ?? 0
    expect(pid > 0, "真实 Sunshine 启动后应返回有效 PID")

    // 等待收到就绪日志或至少收到真实启动日志（最长 5 秒，覆盖首次自动生成 cert/pkey 的耗时）
    let deadline = Date().addingTimeInterval(5.0)
    while Date() < deadline {
        if mgr.isReady {
            break
        }
        if !mgr.isRunning && !mgr.recentLogLines.isEmpty {
            break
        }
        usleep(50_000)
    }

    let logs = mgr.recentLogLines
    expect(!logs.isEmpty, "真实 Sunshine 必须产生可观测的 stdout/stderr 启动日志")

    // 若真实进程存活，验证向 -0 stdin 管道写入测试 PIN 码不报错
    var pinWriteOK = false
    if mgr.isRunning {
        do {
            try mgr.submitPairingPIN("1234")
            pinWriteOK = true
        } catch {
            expect(false, "向真实 Sunshine -0 stdin 写入测试 PIN 失败：\(error.localizedDescription)")
        }
        expect(pinWriteOK, "真实 Sunshine 运行时写入测试 PIN 应成功")
    }

    let observedReady = mgr.isReady
    let observedPermMissing = mgr.screenCapturePermissionMissing

    // 无条件彻底终止并验证 0 进程残留
    mgr.stop()
    expect(!mgr.isRunning, "真实 Sunshine stop() 后 isRunning 必须为 false")
    if pid > 0 {
        expect(kill(pid, 0) != 0, "真实 Sunshine stop() 后进程必须彻底退出（kill(pid,0) != 0），零残留")
    }

    print("REAL SUNSHINE ISOLATED TEST: pid=\(pid) logLines=\(logs.count) isReady=\(observedReady) permMissing=\(observedPermMissing) pinWriteOK=\(pinWriteOK) stoppedCleanly=true")
}

private func testSunshineOrphanProcessCleanup() {
    let dir = makeTempDir("sc-sunshine-orphan")
    defer { try? FileManager.default.removeItem(at: dir) }

    let cfgDir = dir.appendingPathComponent("sun-cfg")
    let mockBin = dir.appendingPathComponent("mock-sunshine-orphan.sh")
    let script = [
        "#!/bin/sh",
        "printf 'Starting main loop\\n'",
        "sleep 30"
    ].joined(separator: "\n") + "\n"
    try! script.write(to: mockBin, atomically: true, encoding: .utf8)
    try! FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mockBin.path)

    let mgr = SunshineManager(executablePath: mockBin.path, configDirectoryURL: cfgDir)
    let confURL = try! mgr.prepareIsolatedConfiguration()

    // 手动模拟一个持有同一 sunshine.conf 路径的孤儿进程
    let orphanProc = Process()
    orphanProc.executableURL = mockBin
    orphanProc.arguments = ["-0", confURL.path]
    orphanProc.standardOutput = Pipe()
    orphanProc.standardError = Pipe()
    try! orphanProc.run()
    let orphanPID = orphanProc.processIdentifier
    defer {
        if orphanProc.isRunning {
            kill(orphanPID, SIGKILL)
        }
    }
    usleep(80_000)
    expect(kill(orphanPID, 0) == 0, "模拟孤儿进程应处于运行状态")

    // 调用 start() 必须先自动精准清理同配置孤儿进程，再启动新的托管进程
    try! mgr.start()
    defer { mgr.stop() }

    let waitDead = Date().addingTimeInterval(1.0)
    while orphanProc.isRunning && Date() < waitDead {
        usleep(20_000)
    }
    expect(!orphanProc.isRunning, "SunshineManager.start() 必须在拉起新进程前清理同配置孤儿进程")
    expect(mgr.isRunning, "新托管进程应正常启动")
    expect(mgr.processIdentifier != orphanPID, "新托管进程 PID 必须不同于已清理的孤儿 PID")
}

private func testCustomCursorlessSunshineSelectionAndConfig() {
    let dir = makeTempDir("sc-sunshine-custom")
    defer { try? FileManager.default.removeItem(at: dir) }

    let fm = FileManager.default
    let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
    let envCustomBin = dir.appendingPathComponent("env-override/ScreenClipSunshine.app/Contents/MacOS/Sunshine", isDirectory: false)
    let appSupportBin = fakeHome.appendingPathComponent("Library/Application Support/ScreenClip/ScreenClipSunshine.app/Contents/MacOS/Sunshine", isDirectory: false)
    let devRepoBin = fakeHome.appendingPathComponent("project/tools/screenclip-sunshine/dist/ScreenClipSunshine.app/Contents/MacOS/Sunshine", isDirectory: false)
    let officialBin = dir.appendingPathComponent("Sunshine.app/Contents/MacOS/Sunshine", isDirectory: false)

    for target in [envCustomBin, appSupportBin, devRepoBin, officialBin] {
        try! fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    let stubScript = "#!/bin/sh\nexit 0\n"
    try! stubScript.write(to: officialBin, atomically: true, encoding: .utf8)
    try! fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: officialBin.path)

    // 1) 所有自定义版候选均不存在时，必须自动回退官方路径
    let fallbackChosen = SunshineManager.resolvePreferredExecutablePath(
        candidatePaths: [envCustomBin.path, appSupportBin.path, devRepoBin.path],
        fallbackPath: officialBin.path
    )
    expectEqual(fallbackChosen, officialBin.path, "自定义版不存在时必须回退官方路径")

    let officialMgr = SunshineManager(
        executablePath: officialBin.path,
        configDirectoryURL: dir.appendingPathComponent("cfg-official")
    )
    expectEqual(officialMgr.supportsCursorSuppression, false, "官方版 supportsCursorSuppression 必须为 false")
    let officialConfURL = try! officialMgr.prepareIsolatedConfiguration()
    let officialConf = (try? String(contentsOf: officialConfURL, encoding: .utf8)) ?? ""
    expect(!officialConf.contains("capture_cursor"), "官方版 sunshine.conf 绝不能写入未知项 capture_cursor")
    let officialCtrl = OfficeCompanionController(sunshineManager: officialMgr, hardwareActionsEnabled: false)
    expectEqual(officialCtrl.currentStatusResponse().cursorHiddenInStream, false, "官方版 /api/status cursorHiddenInStream 必须为 false")

    // 2) 开发仓候选就位 -> 命中第 4 级
    try! stubScript.write(to: devRepoBin, atomically: true, encoding: .utf8)
    try! fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: devRepoBin.path)
    let chosenDev = SunshineManager.resolvePreferredExecutablePath(
        candidatePaths: [envCustomBin.path, appSupportBin.path, devRepoBin.path],
        fallbackPath: officialBin.path
    )
    expectEqual(chosenDev, devRepoBin.path, "开发仓自定义无光标版存在时应优先于官方回退")

    // 3) Application Support 候选就位 -> 优先于开发仓候选
    try! stubScript.write(to: appSupportBin, atomically: true, encoding: .utf8)
    try! fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: appSupportBin.path)
    let chosenAppSupport = SunshineManager.resolvePreferredExecutablePath(
        candidatePaths: [envCustomBin.path, appSupportBin.path, devRepoBin.path],
        fallbackPath: officialBin.path
    )
    expectEqual(chosenAppSupport, appSupportBin.path, "Application Support 候选应优先于开发仓候选")

    // 4) 环境变量 SCREENCLIP_SUNSHINE_PATH 就位 -> 拥有最高优先级
    try! stubScript.write(to: envCustomBin, atomically: true, encoding: .utf8)
    try! fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: envCustomBin.path)
    let envCandidates = SunshineManager.customCandidatePaths(
        homeDirectoryURL: fakeHome,
        environment: [SunshineManager.customPathEnvironmentKey: envCustomBin.path]
    )
    expectEqual(envCandidates.first, envCustomBin.path, "环境变量 SCREENCLIP_SUNSHINE_PATH 必须排在候选第 1 位")
    expect(envCandidates.contains(SunshineManager.applicationsCustomExecutablePath), "候选列表必须包含 /Applications/ScreenClipSunshine.app")
    expect(envCandidates.contains(appSupportBin.path), "候选列表必须包含 Application Support 路径")
    expect(envCandidates.contains(devRepoBin.path), "候选列表必须包含 home 下的开发仓相对路径")
    let chosenEnv = SunshineManager.resolvePreferredExecutablePath(
        fallbackPath: officialBin.path,
        homeDirectoryURL: fakeHome,
        environment: [SunshineManager.customPathEnvironmentKey: envCustomBin.path]
    )
    expectEqual(chosenEnv, envCustomBin.path, "环境变量指定的可执行自定义版必须拥有最高优先级")

    let customMgr = SunshineManager(
        executablePath: chosenEnv,
        configDirectoryURL: dir.appendingPathComponent("cfg-custom")
    )
    expectEqual(customMgr.supportsCursorSuppression, true, "自定义无光标版 supportsCursorSuppression 必须为 true")
    let customConfURL = try! customMgr.prepareIsolatedConfiguration()
    let customConf = (try? String(contentsOf: customConfURL, encoding: .utf8)) ?? ""
    expect(customConf.contains("capture_cursor = false"), "自定义无光标版 sunshine.conf 必须写入 capture_cursor = false")
    let customCtrl = OfficeCompanionController(sunshineManager: customMgr, hardwareActionsEnabled: false)
    expectEqual(customCtrl.currentStatusResponse().cursorHiddenInStream, true, "自定义无光标版 /api/status cursorHiddenInStream 必须为 true")

    // 5) 旧 JSON（缺 cursorHiddenInStream）向后兼容解码
    let legacyStatusJSON = Data("""
    {"ok":true,"sunshineRunning":false,"sunshineInstalled":true,"displayPreset":"original","ddcDimmed":false,"blackoutEnabled":false,"virtualPortrait":false,"resolutions":["1152x648"],"hostName":"ScreenClip-Mac"}
    """.utf8)
    if let legacy = try? JSONDecoder().decode(CompanionStatusResponse.self, from: legacyStatusJSON) {
        expectEqual(legacy.cursorHiddenInStream, nil, "缺省 cursorHiddenInStream 的旧状态 JSON 应平滑解码为 nil")
    } else {
        expect(false, "旧版 CompanionStatusResponse JSON 应兼容解码")
    }
}

private func testArm64DDCSingleChannelAndVerification() {
    // 场景 A：纯 VCP 0x10 单通道 + 写后 120ms 回读校验 + 正常压暗/恢复
    var currentBrightness = 65
    var seenReadVCPs: [UInt8] = []
    var seenWriteVCPs: [UInt8] = []
    var sleeps: [UInt32] = []
    var resolveCount = 0

    let transportA = Arm64DDCTransport(
        resolveService: {
            resolveCount += 1
            return NSObject()
        },
        readVCP: { _, vcp in
            seenReadVCPs.append(vcp)
            guard vcp == 0x10 else { return nil }
            return (current: currentBrightness, max: 100)
        },
        writeVCP: { _, vcp, val in
            seenWriteVCPs.append(vcp)
            guard vcp == 0x10 else { return false }
            currentBrightness = Int(val)
            return true
        },
        sleepMicroseconds: { us in
            sleeps.append(us)
        }
    )

    let ddcA = Arm64DDCController(transport: transportA)
    let snap = ddcA.snapshotOriginalLevelsIfNeeded()
    expectEqual(snap.supported, true, "DDC 快照应识别支持外接屏")
    expectEqual(snap.brightness, 65, "DDC 应快照原亮度 65")
    expectEqual(snap.contrast, nil, "绝不读写对比度 0x12，快照 contrast 必须为 nil")
    expectEqual(snap.redGain, nil, "绝不读写红增益 0x16")
    expectEqual(snap.greenGain, nil, "绝不读写绿增益 0x18")
    expectEqual(snap.blueGain, nil, "绝不读写蓝增益 0x1A")

    let dimRes = ddcA.dimToZeroVerified()
    expect(dimRes.ok && dimRes.supported, "压暗 VCP 0x10 经回读校验应成功")
    expectEqual(dimRes.originalBrightness, 65, "压暗后应保留原亮度快照 65")
    expectEqual(currentBrightness, 0, "压暗后当前亮度应为 0")
    expectEqual(ddcA.isDimmedState, true, "压暗后 isDimmedState 应为 true")
    expect(sleeps.contains(120_000), "写入后必须等待 120ms 再回读验证")

    // 重复在当前亮度为 0 时再次压暗，绝不能把 0 覆写成原亮度快照
    let dimAgain = ddcA.dimToZeroVerified()
    expect(dimAgain.ok, "重复压暗应幂等成功")
    expectEqual(ddcA.savedBrightnessSnapshot, 65, "重复压暗绝不能用 0 覆写原亮度快照 65")

    let restoredA = ddcA.restoreOriginalBrightness()
    expect(restoredA, "恢复原亮度经回读校验应成功")
    expectEqual(currentBrightness, 65, "恢复后当前亮度应回到 65")
    expectEqual(ddcA.isDimmedState, false, "恢复成功后应清空 isDimmedState")
    expectEqual(ddcA.savedBrightnessSnapshot, nil, "恢复成功后应清空原亮度快照")

    // 场景 A2：手机滑块调亮度（setBrightnessVerified 35 -> 0 -> 退出恢复原亮度 65，仅写 0x10）
    let setMid = ddcA.setBrightnessVerified(35)
    expect(setMid.ok && setMid.supported, "手机滑块调亮度 35 应回读验证成功")
    expectEqual(setMid.brightness, 35, "返回值应为 35")
    expectEqual(currentBrightness, 35, "面板当前亮度应为 35")
    expectEqual(ddcA.savedBrightnessSnapshot, 65, "首次调亮度必须快照原亮度 65")
    expectEqual(ddcA.isDimmedState, false, "非零亮度下 isDimmedState 应为 false")

    let setZero = ddcA.setBrightnessVerified(0)
    expect(setZero.ok && setZero.brightness == 0, "手机滑块拖至 0 应成功")
    expectEqual(ddcA.isDimmedState, true, "亮度拖至 0 时 isDimmedState 应同步为 true")
    expectEqual(ddcA.savedBrightnessSnapshot, 65, "拖至 0 绝不能覆写原亮度快照 65")

    let restoredAfterSlider = ddcA.restoreOriginalBrightness()
    expect(restoredAfterSlider, "退出远控必须将手机调节过的亮度精确还原回原值 65")
    expectEqual(currentBrightness, 65, "还原后亮度必须回到 65")
    expectEqual(ddcA.savedBrightnessSnapshot, nil, "还原成功后快照应清空")

    let forbiddenVCPs: Set<UInt8> = [0x12, 0x16, 0x18, 0x1A]
    expect(seenReadVCPs.allSatisfy { $0 == 0x10 } && !seenReadVCPs.isEmpty, "DDC 读取只能触碰 VCP 0x10")
    expect(seenWriteVCPs.allSatisfy { $0 == 0x10 } && !seenWriteVCPs.isEmpty, "DDC 写入只能触碰 VCP 0x10")
    expect(seenWriteVCPs.allSatisfy { !forbiddenVCPs.contains($0) }, "DDC 严禁写入 0x12/0x16/0x18/0x1A")

    // 场景 B：初始亮度为 0 时绝不把 0 覆写成原亮度快照
    let zeroBrightnessDDC = Arm64DDCController(transport: Arm64DDCTransport(
        resolveService: { NSObject() },
        readVCP: { _, vcp in vcp == 0x10 ? (0, 100) : nil },
        writeVCP: { _, vcp, _ in vcp == 0x10 },
        sleepMicroseconds: { _ in }
    ))
    let zeroSnap = zeroBrightnessDDC.snapshotOriginalLevelsIfNeeded()
    expectEqual(zeroSnap.brightness, nil, "当前亮度为 0 时绝不能把 0 记为原始亮度快照")
    let zeroDim = zeroBrightnessDDC.dimToZeroVerified()
    expect(zeroDim.ok, "亮度已是 0 时压暗回读应匹配成功")
    expectEqual(zeroBrightnessDDC.savedBrightnessSnapshot, nil, "亮度为 0 时 dimToZero 绝不能把 0 写入快照")

    // 场景 C：写后回读不符 -> 清缓存重绑退避重试（支持 ±1 误差）；全部失败保留快照供下次重试
    var panelBrightness = 72
    var writeAttempts = 0
    var resolveAttempts = 0
    var failAllRestoreWrites = true

    let flakyDDC = Arm64DDCController(transport: Arm64DDCTransport(
        resolveService: {
            resolveAttempts += 1
            return NSObject()
        },
        readVCP: { _, vcp in
            guard vcp == 0x10 else { return nil }
            return (panelBrightness, 100)
        },
        writeVCP: { _, vcp, val in
            guard vcp == 0x10 else { return false }
            writeAttempts += 1
            if val == 0 {
                panelBrightness = 0
                return true
            }
            if failAllRestoreWrites {
                // 模拟 I2C 漏包：返回 true 但面板实际亮度仍卡在 0
                return true
            }
            // 模拟第 1 次仍漏包，第 2 次写入成功且回读在 ±1 误差内（71 vs 72）
            if writeAttempts == 5 {
                return true
            }
            panelBrightness = Int(val) - 1
            return true
        },
        sleepMicroseconds: { _ in }
    ))

    expect(flakyDDC.dimToZeroVerified().ok, "flakyDDC 初始压暗应成功")
    expectEqual(flakyDDC.savedBrightnessSnapshot, 72, "flakyDDC 应快照原亮度 72")
    let resolveBeforeRestore = resolveAttempts
    let failedRestore = flakyDDC.restoreOriginalBrightness()
    expectEqual(failedRestore, false, "连续 3 次回读均卡在 0 时恢复必须返回 false")
    expectEqual(writeAttempts, 4, "1 次压暗 + 3 次恢复重试应共写 4 次 VCP 0x10")
    expect(resolveAttempts > resolveBeforeRestore, "回读校验失败必须清理 cachedService 并重新解析服务")
    expectEqual(flakyDDC.isDimmedState, true, "恢复失败必须保留 didDimBrightness=true，绝不静默清空")
    expectEqual(flakyDDC.savedBrightnessSnapshot, 72, "恢复失败必须保留原亮度快照 72 供后续重试")

    // 通信恢复后再次调用 restoreOriginalBrightness：第 1 次漏包、第 2 次回读 71（±1 误差内）应判定成功并清空快照
    failAllRestoreWrites = false
    let recoveredRestore = flakyDDC.restoreOriginalBrightness()
    expectEqual(recoveredRestore, true, "重试后回读值 71 在目标 72 的 ±1 容差内应判定恢复成功")
    expectEqual(flakyDDC.isDimmedState, false, "真正恢复后应清空 isDimmedState")
    expectEqual(flakyDDC.savedBrightnessSnapshot, nil, "真正恢复后应清空原亮度快照")

    // 场景 D：无外接 DDC 显示器时安全不报错
    let noDDC = Arm64DDCController(transport: Arm64DDCTransport(
        resolveService: { nil },
        readVCP: { _, _ in nil },
        writeVCP: { _, _, _ in false },
        sleepMicroseconds: { _ in }
    ))
    let noDDCRes = noDDC.dimToZeroVerified()
    expect(!noDDCRes.ok && !noDDCRes.supported, "不支持 DDC 时 dimToZeroVerified 必须诚实返回 ok=false, supported=false")
    expectEqual(noDDC.restoreOriginalBrightness(), true, "不支持 DDC 时恢复应安全返回 true")

    // 场景 E：模拟切分辨率后 DisplayPort 重握手期（1–2s）：
    // - 压暗阶段前 3 次发现/读取失败，第 4 次成功读出原亮度 15 并成功写 0 + 回读验证通过；
    // - 恢复阶段前 2 次重握手失败，第 3 次成功发现并还原至 15 + 回读验证通过；
    // - 手机调光阶段前 2 次重握手失败，第 3 次成功写入 35。
    var dpBrightness = 15
    var dpFailRemaining = 3
    var dpSleeps: [UInt32] = []
    var dpWrittenVCPs: [UInt8] = []
    let dpHandshakeDDC = Arm64DDCController(transport: Arm64DDCTransport(
        resolveService: {
            if dpFailRemaining > 0 {
                dpFailRemaining -= 1
                // 混合模拟前 2 次找不到 IOAVService、第 3 次服务存在但 I2C 读失败
                if dpFailRemaining >= 1 {
                    return nil
                }
            }
            return NSObject()
        },
        readVCP: { _, vcp in
            guard vcp == 0x10 else { return nil }
            if dpFailRemaining == 0 && dpSleeps.count < 3 && dpBrightness == 15 && dpWrittenVCPs.isEmpty {
                // 第 3 次 resolve 返回了服务但读 I2C 失败（模拟链路刚起未就绪）
                return nil
            }
            return (dpBrightness, 100)
        },
        writeVCP: { _, vcp, val in
            dpWrittenVCPs.append(vcp)
            guard vcp == 0x10 else { return false }
            dpBrightness = Int(val)
            return true
        },
        sleepMicroseconds: { us in
            dpSleeps.append(us)
        }
    ))

    let dpDimRes = dpHandshakeDDC.dimToZeroVerified()
    expect(dpDimRes.ok && dpDimRes.supported, "切分辨率重握手期前 3 次失败后，第 4 次必须成功压暗至 0")
    expectEqual(dpDimRes.originalBrightness, 15, "第 4 次读出的原亮度 15 必须被快照保护")
    expectEqual(dpBrightness, 0, "压暗后真实亮度应为 0")
    expectEqual(dpHandshakeDDC.isDimmedState, true, "重握手压暗成功后 isDimmedState 应为 true")
    expect(dpSleeps.filter { $0 == 300_000 }.count == 3, "前 3 次重握手失败必须按 300ms 间隔退避重试 3 次")

    // 模拟切回原分辨率后前 2 次重握手失败，第 3 次恢复亮度 15 成功
    dpFailRemaining = 2
    let dpRestoreSleepsBefore = dpSleeps.count
    let dpRestoreOK = dpHandshakeDDC.restoreOriginalBrightness()
    expectEqual(dpRestoreOK, true, "切回原分辨率前 2 次重握手失败后，第 3 次必须成功还原原亮度 15")
    expectEqual(dpBrightness, 15, "恢复后真实亮度必须回到 15")
    expectEqual(dpHandshakeDDC.isDimmedState, false, "恢复成功后应清空 isDimmedState")
    expectEqual(dpHandshakeDDC.savedBrightnessSnapshot, nil, "恢复成功后应清空原亮度快照")
    expect(dpSleeps.count > dpRestoreSleepsBefore, "恢复重握手失败期必须执行退避等待")

    // 模拟手机滑块调亮度遇到前 2 次重握手失败，第 3 次成功设值 35
    dpFailRemaining = 2
    let dpSetMid = dpHandshakeDDC.setBrightnessVerified(35)
    expect(dpSetMid.ok && dpSetMid.brightness == 35, "setBrightnessVerified 在重握手期前 2 次失败后应在第 3 次成功设值 35")
    expectEqual(dpBrightness, 35, "面板亮度应更新为 35")
    expectEqual(dpHandshakeDDC.savedBrightnessSnapshot, 15, "调光时应快照原亮度 15")
    expect(dpWrittenVCPs.allSatisfy { $0 == 0x10 } && !dpWrittenVCPs.isEmpty, "重握手重试全程绝不能写入除 0x10 以外的任何 VCP")
}

// MARK: - 8. OfficeCompanionServer 真实本地 HTTP/1.1 全路由端到端集成测试

private func testOfficeCompanionServerEndToEnd() {
    let dir = makeTempDir("sc-companion-e2e")
    defer { try? FileManager.default.removeItem(at: dir) }

    // 启动带隔离 Mock Sunshine 的无硬件副作用控制器
    let pinFile = dir.appendingPathComponent("pin.txt")
    let mockBin = dir.appendingPathComponent("mock-sun.sh")
    let script = [
        "#!/bin/sh",
        "printf 'Starting main loop\\n'",
        "while IFS= read -r l; do",
        "  printf '%s' \"$l\" > \"\(pinFile.path)\"",
        "done",
        "sleep 30"
    ].joined(separator: "\n") + "\n"
    try! script.write(to: mockBin, atomically: true, encoding: .utf8)
    try! FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mockBin.path)

    let sunMgr = SunshineManager(executablePath: mockBin.path, configDirectoryURL: dir.appendingPathComponent("sun-cfg"))
    try! sunMgr.start()
    defer { sunMgr.stop() }

    let token = "TEST8899"
    let logURL = dir.appendingPathComponent("companion-last.log")
    let ctrl = OfficeCompanionController(sunshineManager: sunMgr, hardwareActionsEnabled: false)
    let server = OfficeCompanionServer(
        port: 0,
        token: token,
        controller: ctrl,
        maxAuthFailures: 10,
        lockoutSeconds: 30,
        logFileURL: logURL
    )
    let boundPort = try! server.start()
    defer { server.stop() }
    expect(boundPort > 0, "OfficeCompanionServer 应成功绑定本地端口")

    func endpoint(_ path: String) -> URL {
        URL(string: "http://127.0.0.1:\(boundPort)\(path)")!
    }

    // 1) 无 Token -> 401
    let noAuth = httpRequestSync(url: endpoint("/api/status"), method: "GET", token: nil)
    expectEqual(noAuth.status, 401, "未带 X-SC-Token 必须返回 401")

    // 2) 合法 GET /api/status -> 200 且 9 个字段齐全
    let statusRes = httpRequestSync(url: endpoint("/api/status"), method: "GET", token: token)
    expectEqual(statusRes.status, 200, "合法 GET /api/status 应返回 200")
    if let st = try? JSONDecoder().decode(CompanionStatusResponse.self, from: statusRes.data) {
        expectEqual(st.ok, true, "status.ok 应为 true")
        expectEqual(st.sunshineRunning, true, "status.sunshineRunning 应为 true")
        expectEqual(st.sunshineInstalled, true, "status.sunshineInstalled 应为 true")
        expect(st.accessibilityGranted != nil, "status.accessibilityGranted 必须实时透传")
        expect(st.speechAvailable != nil, "status.speechAvailable 必须实时透传")
        expectEqual(st.resolutions.count, 8, "status.resolutions 应返回 8 档白名单")
        expectEqual(st.hostName, "ScreenClip-Mac", "status.hostName 应为 ScreenClip-Mac")
    } else {
        expect(false, "GET /api/status 响应 JSON 解码失败")
    }

    // 3) POST /api/resolution（预设 + 合法 custom + 非法 custom 拦截 + 返回字段完整性 + 失败必返 500 绝不假报 200 + 并发串行互斥）
    let resLandscape = httpRequestSync(url: endpoint("/api/resolution"), method: "POST", token: token, body: Data("{\"preset\":\"landscape_1152\"}".utf8))
    expectEqual(resLandscape.status, 200, "POST /api/resolution landscape_1152 应返回 200")
    if let dict = try? JSONSerialization.jsonObject(with: resLandscape.data) as? [String: Any] {
        expectEqual(dict["ok"] as? Bool, true, "成功切换 ok 应为 true")
        expectEqual(dict["displayPreset"] as? String, "landscape_1152", "displayPreset 应为 landscape_1152")
        expectEqual(dict["width"] as? Int, 1152, "landscape_1152 width 应为 1152")
        expectEqual(dict["height"] as? Int, 648, "landscape_1152 height 应为 648")
        expectEqual(dict["switched"] as? Bool, true, "landscape_1152 switched 字段必须存在且为 true")
        expectEqual(dict["virtualPortrait"] as? Bool, false, "landscape_1152 virtualPortrait 应为 false")
        expectEqual(dict["sunshineRestarted"] as? Bool, false, "非虚拟屏切换 sunshineRestarted 应为 false")
    } else {
        expect(false, "POST /api/resolution landscape_1152 响应 JSON 解析失败")
    }

    // 3.0 虚拟竖屏开启与关闭必须自动重启托管 Sunshine（验证 PID 变化与 sunshineRestarted=true）
    let pidBeforeVirtual = sunMgr.processIdentifier ?? -1
    expect(pidBeforeVirtual > 0, "进入虚拟竖屏前 Mock Sunshine 应在运行")
    let resVirtual = httpRequestSync(url: endpoint("/api/resolution"), method: "POST", token: token, body: Data("{\"preset\":\"virtual_portrait\"}".utf8))
    expectEqual(resVirtual.status, 200, "POST /api/resolution virtual_portrait 应返回 200")
    if let vDict = try? JSONSerialization.jsonObject(with: resVirtual.data) as? [String: Any] {
        expectEqual(vDict["virtualPortrait"] as? Bool, true, "virtual_portrait 应标记 virtualPortrait=true")
        expectEqual(vDict["sunshineRestarted"] as? Bool, true, "激活虚拟竖屏后必须返回 sunshineRestarted=true")
    } else {
        expect(false, "POST /api/resolution virtual_portrait 响应 JSON 解析失败")
    }
    let pidAfterVirtual = sunMgr.processIdentifier ?? -1
    expect(pidAfterVirtual > 0 && pidAfterVirtual != pidBeforeVirtual, "激活虚拟竖屏必须真正重启 Sunshine 进程（新旧 PID 不同）")
    expect(kill(pidBeforeVirtual, 0) != 0, "旧 Sunshine 进程在重启后必须已退出")

    // 从虚拟竖屏切回物理分辨率也必须自动重启 Sunshine
    let resExitVirtual = httpRequestSync(url: endpoint("/api/resolution"), method: "POST", token: token, body: Data("{\"preset\":\"landscape_1152\"}".utf8))
    expectEqual(resExitVirtual.status, 200, "退出虚拟竖屏切回 landscape_1152 应返回 200")
    if let evDict = try? JSONSerialization.jsonObject(with: resExitVirtual.data) as? [String: Any] {
        expectEqual(evDict["virtualPortrait"] as? Bool, false, "切回物理屏后 virtualPortrait 应为 false")
        expectEqual(evDict["sunshineRestarted"] as? Bool, true, "退出虚拟竖屏恢复物理屏必须返回 sunshineRestarted=true")
    } else {
        expect(false, "退出虚拟竖屏响应 JSON 解析失败")
    }
    let pidAfterExitVirtual = sunMgr.processIdentifier ?? -1
    expect(pidAfterExitVirtual > 0 && pidAfterExitVirtual != pidAfterVirtual, "退出虚拟竖屏必须再次重启 Sunshine 绑定物理屏")

    let resCustomOK = httpRequestSync(url: endpoint("/api/resolution"), method: "POST", token: token, body: Data("{\"preset\":\"custom\",\"width\":1680,\"height\":945}".utf8))
    expectEqual(resCustomOK.status, 200, "POST /api/resolution custom 1680x945 应返回 200")
    if let cDict = try? JSONSerialization.jsonObject(with: resCustomOK.data) as? [String: Any] {
        expectEqual(cDict["sunshineRestarted"] as? Bool, false, "物理屏之间切换不应无谓重启 Sunshine")
    }
    let resCustomBad = httpRequestSync(url: endpoint("/api/resolution"), method: "POST", token: token, body: Data("{\"preset\":\"custom\",\"width\":9999,\"height\":5000}".utf8))
    expectEqual(resCustomBad.status, 400, "非法自定义分辨率必须返回 400")

    // 3.1 模拟物理切换失败（不触碰真实显示器）：必须返回 HTTP 500 且绝不假报 200
    ctrl.simulatedResolutionHandler = { _, _, _ in
        (switched: false, matched: false, width: 1920, height: 1080, cgError: 1004)
    }
    let resFailed = httpRequestSync(url: endpoint("/api/resolution"), method: "POST", token: token, body: Data("{\"preset\":\"portrait_1680\"}".utf8))
    expectEqual(resFailed.status, 500, "物理分辨率切换未生效时必须返回 HTTP 500，绝不假报 200")
    if let failDict = try? JSONSerialization.jsonObject(with: resFailed.data) as? [String: Any] {
        expectEqual(failDict["ok"] as? Bool, false, "失败回执 ok 必须为 false")
        expectEqual(failDict["error"] as? String, "display_mode_switch_failed", "失败回执 error 必须为 display_mode_switch_failed")
        expectEqual(failDict["switched"] as? Bool, false, "失败回执 switched 必须为 false")
        expectEqual(failDict["width"] as? Int, 1920, "失败回执应携带当前真实宽 1920")
        expectEqual(failDict["height"] as? Int, 1080, "失败回执应携带当前真实高 1080")
        let msg = failDict["message"] as? String ?? ""
        expect(msg.contains("1920x1080") && msg.contains("cgError=1004"), "失败 message 必须包含真实宽高与 cgError 码")
    } else {
        expect(false, "失败回执 JSON 解析失败")
    }

    // 3.2 模拟已处于目标分辨率（alreadyMatched）：应返回 HTTP 200 且 switched=false
    ctrl.simulatedResolutionHandler = { _, w, h in
        (switched: false, matched: true, width: w ?? 1152, height: h ?? 648, cgError: 0)
    }
    let resAlready = httpRequestSync(url: endpoint("/api/resolution"), method: "POST", token: token, body: Data("{\"preset\":\"landscape_1152\"}".utf8))
    expectEqual(resAlready.status, 200, "alreadyMatched 应返回 HTTP 200")
    if let alreadyDict = try? JSONSerialization.jsonObject(with: resAlready.data) as? [String: Any] {
        expectEqual(alreadyDict["ok"] as? Bool, true, "alreadyMatched ok 应为 true")
        expectEqual(alreadyDict["switched"] as? Bool, false, "alreadyMatched switched 应为 false")
        expectEqual(alreadyDict["width"] as? Int, 1152, "alreadyMatched width 应为 1152")
        expectEqual(alreadyDict["height"] as? Int, 648, "alreadyMatched height 应为 648")
    } else {
        expect(false, "alreadyMatched 响应 JSON 解析失败")
    }

    // 3.3 并发两次 /api/resolution 串行防竞态验证（最大并发深度必须严格为 1）
    let concLock = NSLock()
    var activeCount = 0
    var maxConcurrent = 0
    ctrl.simulatedResolutionHandler = { _, w, h in
        concLock.lock()
        activeCount += 1
        if activeCount > maxConcurrent { maxConcurrent = activeCount }
        concLock.unlock()
        usleep(80_000)
        concLock.lock()
        activeCount -= 1
        concLock.unlock()
        return (switched: true, matched: true, width: w ?? 1680, height: h ?? 945, cgError: 0)
    }
    let concGroup = DispatchGroup()
    var concStatus1 = -1
    var concStatus2 = -1
    concGroup.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        concStatus1 = httpRequestSync(url: endpoint("/api/resolution"), method: "POST", token: token, body: Data("{\"preset\":\"portrait_1680\"}".utf8)).status
        concGroup.leave()
    }
    concGroup.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        concStatus2 = httpRequestSync(url: endpoint("/api/resolution"), method: "POST", token: token, body: Data("{\"preset\":\"landscape_1152\"}".utf8)).status
        concGroup.leave()
    }
    concGroup.wait()
    expectEqual(concStatus1, 200, "并发请求 1 应返回 200")
    expectEqual(concStatus2, 200, "并发请求 2 应返回 200")
    expectEqual(maxConcurrent, 1, "并发 /api/resolution 必须严格串行互斥，最大并发度应为 1")
    ctrl.simulatedResolutionHandler = nil

    // 4) POST /api/space
    expectEqual(httpRequestSync(url: endpoint("/api/space"), method: "POST", token: token, body: Data("{\"direction\":\"left\"}".utf8)).status, 200, "POST /api/space left 应返回 200")
    expectEqual(httpRequestSync(url: endpoint("/api/space"), method: "POST", token: token, body: Data("{\"direction\":\"up\"}".utf8)).status, 400, "非法方向应返回 400")

    // 5) POST /api/clipboard-history
    expectEqual(httpRequestSync(url: endpoint("/api/clipboard-history"), method: "POST", token: token, body: Data("{}".utf8)).status, 200, "POST /api/clipboard-history 应返回 200")

    // 6) POST /api/scroll
    expectEqual(httpRequestSync(url: endpoint("/api/scroll"), method: "POST", token: token, body: Data("{\"dy\":-40,\"dx\":0}".utf8)).status, 200, "POST /api/scroll 应返回 200")

    // 7) POST /api/mouse
    expectEqual(httpRequestSync(url: endpoint("/api/mouse"), method: "POST", token: token, body: Data("{\"action\":\"right_click\"}".utf8)).status, 200, "POST /api/mouse right_click 应返回 200")
    expectEqual(httpRequestSync(url: endpoint("/api/mouse"), method: "POST", token: token, body: Data("{\"action\":\"left_down\"}".utf8)).status, 200, "POST /api/mouse left_down 应返回 200")
    expectEqual(httpRequestSync(url: endpoint("/api/mouse"), method: "POST", token: token, body: Data("{\"action\":\"invalid\"}".utf8)).status, 400, "非法鼠标动作应返回 400")

    // 8) POST /api/key（普通输入/连退 200 + 高危锁屏快捷键 403 拦截）
    expectEqual(httpRequestSync(url: endpoint("/api/key"), method: "POST", token: token, body: Data("{\"action\":\"text\",\"text\":\"你好🚀\"}".utf8)).status, 200, "POST /api/key text 应返回 200")
    expectEqual(httpRequestSync(url: endpoint("/api/key"), method: "POST", token: token, body: Data("{\"action\":\"delete_chars\",\"count\":5}".utf8)).status, 200, "POST /api/key delete_chars 应返回 200")
    expectEqual(httpRequestSync(url: endpoint("/api/key"), method: "POST", token: token, body: Data("{\"action\":\"shortcut\",\"key\":\"KeyQ\",\"modifiers\":[\"ctrl\",\"cmd\"]}".utf8)).status, 403, "高危锁屏热键 ⌃⌘Q 必须返回 403")

    // 9) POST /api/privacy（方案 A：纯背光 DDC 压暗 + 手机调亮度 brightness + 安全忽略 blackout 固定 false + 并发串行互斥）
    let privRes = httpRequestSync(url: endpoint("/api/privacy"), method: "POST", token: token, body: Data("{\"ddcDim\":true,\"blackout\":false}".utf8))
    expectEqual(privRes.status, 200, "POST /api/privacy 应返回 200")
    if let dict = try? JSONSerialization.jsonObject(with: privRes.data) as? [String: Any] {
        expectEqual(dict["ddcDimmed"] as? Bool, true, "ddcDimmed 应为 true")
        expectEqual(dict["blackoutEnabled"] as? Bool, false, "blackoutEnabled 应为 false")
        expectEqual(dict["brightness"] as? Int, 0, "压暗后 brightness 应为 0")
    } else {
        expect(false, "POST /api/privacy 响应解析失败")
    }

    // 9.1 手机端通过 /api/privacy 传入 brightness=35（即使旧客户端带 blackout=true 也安全忽略并固定返回 blackoutEnabled=false）
    let privBrightRes = httpRequestSync(url: endpoint("/api/privacy"), method: "POST", token: token, body: Data("{\"blackout\":true,\"brightness\":35}".utf8))
    expectEqual(privBrightRes.status, 200, "POST /api/privacy brightness=35 应返回 200")
    if let bDict = try? JSONSerialization.jsonObject(with: privBrightRes.data) as? [String: Any] {
        expectEqual(bDict["ddcDimmed"] as? Bool, false, "brightness=35 时 ddcDimmed 应为 false")
        expectEqual(bDict["blackoutEnabled"] as? Bool, false, "方案 A 停用软件黑窗，blackoutEnabled 必须固定返回 false")
        expectEqual(bDict["brightness"] as? Int, 35, "回包应携带最新 brightness=35")
    } else {
        expect(false, "POST /api/privacy brightness=35 响应解析失败")
    }

    // GET /api/status 同步暴露当前 brightness=35 与 blackoutEnabled=false
    let statusWithBright = httpRequestSync(url: endpoint("/api/status"), method: "GET", token: token)
    if let stB = try? JSONDecoder().decode(CompanionStatusResponse.self, from: statusWithBright.data) {
        expectEqual(stB.brightness, 35, "GET /api/status 必须返回当前 brightness=35")
        expectEqual(stB.blackoutEnabled, false, "GET /api/status 中 blackoutEnabled 必须为 false")
    } else {
        expect(false, "GET /api/status 含 brightness 解码失败")
    }

    // 9.2 手机端将 brightness 拖到 0
    let privZeroBright = httpRequestSync(url: endpoint("/api/privacy"), method: "POST", token: token, body: Data("{\"blackout\":false,\"brightness\":0}".utf8))
    expectEqual(privZeroBright.status, 200, "POST /api/privacy brightness=0 应返回 200")
    if let zDict = try? JSONSerialization.jsonObject(with: privZeroBright.data) as? [String: Any] {
        expectEqual(zDict["ddcDimmed"] as? Bool, true, "brightness=0 时 ddcDimmed 应自动同步为 true")
        expectEqual(zDict["blackoutEnabled"] as? Bool, false, "blackoutEnabled 应为 false")
        expectEqual(zDict["brightness"] as? Int, 0, "回包应携带 brightness=0")
    }

    let privConcLock = NSLock()
    var privActive = 0
    var privMaxConcurrent = 0
    ctrl.simulatedPrivacyHandler = { ddcDim, blackout in
        privConcLock.lock()
        privActive += 1
        if privActive > privMaxConcurrent { privMaxConcurrent = privActive }
        privConcLock.unlock()
        usleep(60_000)
        privConcLock.lock()
        privActive -= 1
        privConcLock.unlock()
        return (ddcDim, blackout)
    }
    let privGroup = DispatchGroup()
    var pStatus1 = -1
    var pStatus2 = -1
    privGroup.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        pStatus1 = httpRequestSync(url: endpoint("/api/privacy"), method: "POST", token: token, body: Data("{\"ddcDim\":false}".utf8)).status
        privGroup.leave()
    }
    privGroup.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        pStatus2 = httpRequestSync(url: endpoint("/api/privacy"), method: "POST", token: token, body: Data("{\"ddcDim\":true,\"blackout\":false}".utf8)).status
        privGroup.leave()
    }
    privGroup.wait()
    expectEqual(pStatus1, 200, "并发 /api/privacy 1 应返回 200")
    expectEqual(pStatus2, 200, "并发 /api/privacy 2 应返回 200")
    expectEqual(privMaxConcurrent, 1, "并发 /api/privacy 必须严格串行互斥，最大并发度应为 1")
    ctrl.simulatedPrivacyHandler = nil

    // 9.5) POST /api/session/disconnect（未鉴权 401 + 非法 JSON 400 + stopRemote=false 不触发 + 默认/true 触发回调）
    let discNoAuth = httpRequestSync(url: endpoint("/api/session/disconnect"), method: "POST", token: nil, body: Data("{\"stopRemote\":true}".utf8))
    expectEqual(discNoAuth.status, 401, "未鉴权 POST /api/session/disconnect 必须返回 401")
    let discBadJSON = httpRequestSync(url: endpoint("/api/session/disconnect"), method: "POST", token: token, body: Data("not-json".utf8))
    expectEqual(discBadJSON.status, 400, "非法 JSON POST /api/session/disconnect 必须返回 400")

    let discLock = NSLock()
    var disconnectCallbackCount = 0
    let discSem = DispatchSemaphore(value: 0)
    ctrl.onClientRequestedDisconnect = {
        discLock.lock()
        disconnectCallbackCount += 1
        discLock.unlock()
        discSem.signal()
    }

    let discNoStop = httpRequestSync(url: endpoint("/api/session/disconnect"), method: "POST", token: token, body: Data("{\"stopRemote\":false}".utf8))
    expectEqual(discNoStop.status, 200, "POST /api/session/disconnect stopRemote=false 应返回 200")
    if let d0 = try? JSONSerialization.jsonObject(with: discNoStop.data) as? [String: Any] {
        expectEqual(d0["ok"] as? Bool, true, "disconnect ok 应为 true")
        expectEqual(d0["stopping"] as? Bool, false, "stopRemote=false 时 stopping 应为 false")
    } else {
        expect(false, "POST /api/session/disconnect stopRemote=false 响应解析失败")
    }
    usleep(180_000)
    discLock.lock()
    let countAfterFalse = disconnectCallbackCount
    discLock.unlock()
    expectEqual(countAfterFalse, 0, "stopRemote=false 时绝不应触发 onClientRequestedDisconnect")

    // 空 body 默认 stopRemote=true，立即回 200 且 120ms 后触发回调
    let discDefault = httpRequestSync(url: endpoint("/api/session/disconnect"), method: "POST", token: token, body: Data())
    expectEqual(discDefault.status, 200, "空 body POST /api/session/disconnect 应返回 200")
    if let d1 = try? JSONSerialization.jsonObject(with: discDefault.data) as? [String: Any] {
        expectEqual(d1["ok"] as? Bool, true, "disconnect 默认 ok 应为 true")
        expectEqual(d1["stopping"] as? Bool, true, "disconnect 默认 stopping 应为 true")
    } else {
        expect(false, "POST /api/session/disconnect 默认响应解析失败")
    }
    expect(discSem.wait(timeout: .now() + 1.5) == .success, "POST /api/session/disconnect 应在 120ms 后触发 onClientRequestedDisconnect 回调")

    // 显式 stopRemote=true 同样返回 200 并触发回调
    let discExplicit = httpRequestSync(url: endpoint("/api/session/disconnect"), method: "POST", token: token, body: Data("{\"stopRemote\":true}".utf8))
    expectEqual(discExplicit.status, 200, "显式 stopRemote=true 应返回 200")
    expect(discSem.wait(timeout: .now() + 1.5) == .success, "显式 stopRemote=true 必须触发 onClientRequestedDisconnect 回调")
    discLock.lock()
    let totalDiscCallbacks = disconnectCallbackCount
    discLock.unlock()
    expectEqual(totalDiscCallbacks, 2, "两次 stopRemote=true 应恰好触发 2 次回调")

    // 确认已彻底移除无用的 /api/cursor 路由（返回 404）
    let removedCursor = httpRequestSync(url: endpoint("/api/cursor"), method: "POST", token: token, body: Data("{\"hidden\":true}".utf8))
    expectEqual(removedCursor.status, 404, "已清理的 /api/cursor 必须返回 404")

    // 10) POST /api/voice/start -> /api/voice/chunk (原始 PCM 二进制) -> /api/voice/end
    let vStart = httpRequestSync(url: endpoint("/api/voice/start"), method: "POST", token: token, body: Data("{}".utf8))
    expectEqual(vStart.status, 200, "POST /api/voice/start 应返回 200")
    let turnId = ((try? JSONSerialization.jsonObject(with: vStart.data) as? [String: Any])?["turnId"] as? String) ?? ""
    expect(!turnId.isEmpty, "voice/start 必须返回非空 turnId")

    let pcmSample = Data(repeating: 0, count: 640) // 20ms @ 16kHz Int16 mono
    let vChunk = httpRequestSync(url: endpoint("/api/voice/chunk?turnId=\(turnId)&seq=0"), method: "POST", token: token, body: pcmSample, contentType: "application/octet-stream")
    expectEqual(vChunk.status, 200, "POST /api/voice/chunk 原始 PCM 二进制流应返回 200")

    let vEnd = httpRequestSync(url: endpoint("/api/voice/end?turnId=\(turnId)"), method: "POST", token: token, body: Data())
    expectEqual(vEnd.status, 200, "POST /api/voice/end 应返回 200")
    if let endDecoded = try? JSONDecoder().decode(CompanionVoiceEndResponse.self, from: vEnd.data) {
        expectEqual(endDecoded.ok, true, "voice/end ok 应为 true")
        expectEqual(endDecoded.charCount, endDecoded.text.count, "voice/end charCount 应等于 text.count")
    } else {
        expect(false, "POST /api/voice/end 解码失败")
    }

    // 11) POST /api/sunshine/pin -> 真实写到 Mock Sunshine stdin
    let pinRes = httpRequestSync(url: endpoint("/api/sunshine/pin"), method: "POST", token: token, body: Data("{\"pin\":\"7391\"}".utf8))
    expectEqual(pinRes.status, 200, "POST /api/sunshine/pin 合法 4 位 PIN 应返回 200")
    var seenPIN = ""
    let e2ePinDeadline = Date().addingTimeInterval(1.5)
    while seenPIN.isEmpty && Date() < e2ePinDeadline {
        usleep(20_000)
        seenPIN = ((try? String(contentsOf: pinFile, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    expectEqual(seenPIN, "7391", "Sunshine PIN 接口应真实将 7391 写入 Sunshine -0 stdin")

    // 12) 连续 10 次错误 Token 触发 429 临时限流
    for i in 1...9 {
        let bad = httpRequestSync(url: endpoint("/api/status"), method: "GET", token: "BADTOKEN")
        expectEqual(bad.status, 401, "第 \(i) 次错误 token 必须返回 401")
    }
    let locked = httpRequestSync(url: endpoint("/api/status"), method: "GET", token: "BADTOKEN")
    expectEqual(locked.status, 429, "第 10 次错误 token 必须触发 429 临时限流")

    // 13) 核验 companion-last.log 权限 0600、START/REQ 结构化脱敏行与零敏感泄露（PROTECT-3）
    expectEqual(posixPermissions(of: logURL.path), 0o600, "companion-last.log 文件权限必须为 0600")
    let logText = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
    expect(logText.contains("START port=\(boundPort) sunshineInstalled=true accessibility="), "日志必须包含脱敏 START 行与权限摘要")
    expect(logText.contains("postEvent=") && logText.contains("speechAvailable="), "START 行必须包含 postEvent 与 speechAvailable")
    expect(logText.contains("REQ method=GET path=/api/status status=401 err=unauthorized"), "日志必须记录 401 未授权请求")
    expect(logText.contains("REQ method=GET path=/api/status status=200 err=none"), "日志必须记录 200 成功请求")
    expect(logText.contains("REQ method=POST path=/api/resolution status=200 err=none preset=landscape_1152 switched=true dim=1152x648 sunshineRestarted=false"), "日志必须记录 /api/resolution 成功切换摘要与 sunshineRestarted")
    expect(logText.contains("REQ method=POST path=/api/resolution status=200 err=none preset=virtual_portrait switched=true dim=540x1170 sunshineRestarted=true mainID="), "日志必须记录虚拟竖屏触发 sunshineRestarted=true 与 mainID")
    expect(logText.contains(" vID="), "虚拟竖屏日志必须包含脱敏 vID 字段")
    expect(logText.contains("REQ method=POST path=/api/resolution status=500 err=display_mode_switch_failed preset=portrait_1680 switched=false dim=1920x1080 sunshineRestarted=false"), "日志必须记录 /api/resolution 失败摘要与真实宽高")
    expect(logText.contains("REQ method=POST path=/api/privacy status=200 err=none ddcDimmed=true blackout=false brightness=0"), "日志必须记录 /api/privacy 压暗状态与 brightness=0")
    expect(logText.contains("REQ method=POST path=/api/privacy status=200 err=none ddcDimmed=false blackout=false brightness=35"), "日志必须记录 /api/privacy 调亮状态（方案 A 固定 blackout=false）与 brightness=35")
    expect(logText.contains("REQ method=POST path=/api/session/disconnect status=200 err=none stopRemote=false"), "日志必须记录 /api/session/disconnect stopRemote=false 摘要")
    expect(logText.contains("REQ method=POST path=/api/session/disconnect status=200 err=none stopRemote=true"), "日志必须记录 /api/session/disconnect stopRemote=true 摘要")
    expect(logText.contains("REQ method=POST path=/api/key status=403 err=blocked_system_shortcut"), "日志必须记录 403 高危拦截请求")
    expect(logText.contains("REQ method=GET path=/api/status status=429 err=rate_limited"), "日志必须记录 429 限流请求")
    expect(!logText.contains(token), "日志严禁泄露 X-SC-Token 明文")
    expect(!logText.contains("BADTOKEN"), "日志严禁泄露请求侧错误 token 原文")
    expect(!logText.contains("你好🚀"), "日志严禁泄露键入文本原文")
    expect(!logText.contains("7391"), "日志严禁泄露 Sunshine 配对 PIN 原文")
}

// MARK: - 13. 零紫点待命一键唤醒（POST /api/session/wake）+ 断开回归待命 + 无头虚拟横屏自动兜底测试

private func testStandbyWakeDisconnectAndHeadlessVirtualLifecycle() {
    let fm = FileManager.default
    let tmpDir = fm.temporaryDirectory.appendingPathComponent("screenclip-standby-wake-\(UUID().uuidString)", isDirectory: true)
    try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpDir) }

    let mockBin = tmpDir.appendingPathComponent("mock-sunshine.sh")
    let script = """
    #!/bin/sh
    echo "Info: Starting main loop"
    echo "Info: Configuration UI available at [https://localhost:47990]"
    trap 'exit 0' TERM INT
    while true; do
        sleep 0.1
    done
    """
    try? Data(script.utf8).write(to: mockBin)
    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockBin.path)

    let mgr = SunshineManager(executablePath: mockBin.path, configDirectoryURL: tmpDir.appendingPathComponent("conf", isDirectory: true))
    let ctrl = OfficeCompanionController(sunshineManager: mgr, hostName: "Standby-Test-Mac", hardwareActionsEnabled: false)
    let token = "WAKE7788"
    let logURL = tmpDir.appendingPathComponent("companion-standby.log")
    let server = OfficeCompanionServer(port: 0, token: token, controller: ctrl, logFileURL: logURL)
    defer {
        server.stop()
        let sem = DispatchSemaphore(value: 0)
        Task {
            _ = await ctrl.shutdownAndRestore(reason: .hostShutdown)
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 2.0)
    }

    guard let boundPort = try? server.start(), boundPort > 0 else {
        expect(false, "待命测试伴随 HTTP 服务启动失败")
        return
    }
    func endpoint(_ path: String) -> URL {
        URL(string: "http://127.0.0.1:\(boundPort)\(path)")!
    }

    // 1) 进入零紫点轻量待命（enableSunshine=false, standbyModeEnabled=true）：0 录屏、0 紫点
    let prepSem = DispatchSemaphore(value: 0)
    Task {
        let prep = await ctrl.prepareSession(
            enableSunshine: false,
            defaultDDCDim: false,
            defaultBlackout: false,
            standbyModeEnabled: true,
            preventSystemSleepInStandby: true
        )
        expect(!prep.screenLocked, "待命初始化不应报锁屏")
        expect(prep.sunshineError == nil, "待命初始化不应拉起 Sunshine 报错")
        prepSem.signal()
    }
    _ = prepSem.wait(timeout: .now() + 2.0)

    let stIdle = httpRequestSync(url: endpoint("/api/status"), method: "GET", token: token)
    expectEqual(stIdle.status, 200, "待命态 GET /api/status 应返回 200")
    if let s0 = try? JSONDecoder().decode(CompanionStatusResponse.self, from: stIdle.data) {
        expectEqual(s0.standbyMode, true, "待命态 status.standbyMode 应为 true")
        expectEqual(s0.sunshineRunning, false, "待命态 status.sunshineRunning 必须为 false（零紫点）")
        expectEqual(s0.headlessVirtualActive, false, "待命态初始 headlessVirtualActive 应为 false")
        expectEqual(s0.onlineDisplayCount, 1, "默认模拟在线物理屏数应为 1")
    } else {
        expect(false, "待命态 GET /api/status 解码失败")
    }

    // 2) POST /api/session/wake：未鉴权 401、非法 JSON 400、锁屏 423
    let wakeNoAuth = httpRequestSync(url: endpoint("/api/session/wake"), method: "POST", token: nil, body: Data())
    expectEqual(wakeNoAuth.status, 401, "未鉴权 POST /api/session/wake 必须返回 401")

    let wakeBadJSON = httpRequestSync(url: endpoint("/api/session/wake"), method: "POST", token: token, body: Data("{bad".utf8))
    expectEqual(wakeBadJSON.status, 400, "非法 JSON POST /api/session/wake 必须返回 400")

    ctrl.simulatedScreenLocked = true
    let wakeLocked = httpRequestSync(url: endpoint("/api/session/wake"), method: "POST", token: token, body: Data("{\"preset\":\"landscape_1152\"}".utf8))
    expectEqual(wakeLocked.status, 423, "锁屏状态 POST /api/session/wake 必须返回 423 Locked")
    expect(!mgr.isRunning, "锁屏拦截后绝不应启动 Sunshine")
    ctrl.simulatedScreenLocked = false

    // 3) 待命态一键唤醒 + 预切目标分辨率，以及二次唤醒幂等
    let wake1 = httpRequestSync(url: endpoint("/api/session/wake"), method: "POST", token: token, body: Data("{\"preset\":\"portrait_1680\"}".utf8))
    expectEqual(wake1.status, 200, "解锁态 POST /api/session/wake 应返回 200")
    if let w1 = try? JSONSerialization.jsonObject(with: wake1.data) as? [String: Any] {
        expectEqual(w1["ok"] as? Bool, true, "wake ok 应为 true")
        expectEqual(w1["alreadyRunning"] as? Bool, false, "首次唤醒 alreadyRunning 应为 false")
        expectEqual(w1["sunshineRunning"] as? Bool, true, "唤醒后 sunshineRunning 应为 true")
        expectEqual(w1["displayPreset"] as? String, "portrait_1680", "唤醒应预切目标分辨率 portrait_1680")
        expectEqual(w1["standbyMode"] as? Bool, true, "唤醒后仍应保留待命模式标记")
    } else {
        expect(false, "POST /api/session/wake 响应解析失败")
    }
    let pid1 = mgr.processIdentifier ?? 0
    expect(pid1 > 0, "唤醒后应拿到有效 Sunshine PID")

    let wakeIdem = httpRequestSync(url: endpoint("/api/session/wake"), method: "POST", token: token, body: Data())
    expectEqual(wakeIdem.status, 200, "运行中幂等 POST /api/session/wake 应返回 200")
    if let w2 = try? JSONSerialization.jsonObject(with: wakeIdem.data) as? [String: Any] {
        expectEqual(w2["alreadyRunning"] as? Bool, true, "已运行幂等唤醒 alreadyRunning 应为 true")
        expectEqual(w2["sunshineRunning"] as? Bool, true, "幂等唤醒 sunshineRunning 应保持 true")
    } else {
        expect(false, "幂等 POST /api/session/wake 响应解析失败")
    }
    expectEqual(mgr.processIdentifier ?? 0, pid1, "幂等唤醒不应重启正在运行的 Sunshine")

    // 4) 待命态 POST /api/session/disconnect：仅停 Sunshine（0 紫点）、保留 Helper 在线继续服务
    var hostDisconnectTriggered = 0
    ctrl.onClientRequestedDisconnect = {
        hostDisconnectTriggered += 1
    }
    let discStandby = httpRequestSync(url: endpoint("/api/session/disconnect"), method: "POST", token: token, body: Data("{\"stopRemote\":true}".utf8))
    expectEqual(discStandby.status, 200, "待命态 POST /api/session/disconnect 应返回 200")
    if let d = try? JSONSerialization.jsonObject(with: discStandby.data) as? [String: Any] {
        expectEqual(d["ok"] as? Bool, true, "待命态 disconnect ok 应为 true")
        expectEqual(d["stopping"] as? Bool, false, "待命态 disconnect 不退出 Helper，stopping 应为 false")
        expectEqual(d["standby"] as? Bool, true, "待命态 disconnect 应标明 standby=true")
    } else {
        expect(false, "待命态 disconnect 响应解析失败")
    }

    let stopDeadline = Date().addingTimeInterval(2.0)
    while mgr.isRunning && Date() < stopDeadline {
        usleep(30_000)
    }
    expect(!mgr.isRunning, "待命态断开后必须立即彻底关闭托管 Sunshine（0 紫点）")
    expect(Darwin.kill(pid1, 0) != 0, "旧 Sunshine 进程 PID 必须彻底退出（0 残留）")
    expectEqual(hostDisconnectTriggered, 0, "待命态断开绝不应触发退出 Helper 的 onClientRequestedDisconnect")

    let stAfterDisc = httpRequestSync(url: endpoint("/api/status"), method: "GET", token: token)
    expectEqual(stAfterDisc.status, 200, "待命态断开后 Helper 必须继续在线响应 GET /api/status")
    if let s1 = try? JSONDecoder().decode(CompanionStatusResponse.self, from: stAfterDisc.data) {
        expectEqual(s1.standbyMode, true, "回归待命后 standbyMode 仍为 true")
        expectEqual(s1.sunshineRunning, false, "回归待命后 sunshineRunning 为 false")
        expectEqual(s1.displayPreset, "original", "回归待命后 displayPreset 应还原为 original")
    } else {
        expect(false, "回归待命后 GET /api/status 解码失败")
    }

    // 5) 无在线物理屏（显示器切信号源）：wake 自动激活 16:9 虚拟横屏兜底 + 跳过 DDC + 虚拟横屏切分辨率 + 断开销毁
    ctrl.simulatedOnlinePhysicalDisplayCount = 0
    let wakeHeadless = httpRequestSync(url: endpoint("/api/session/wake"), method: "POST", token: token, body: Data("{\"preset\":\"landscape_1152\"}".utf8))
    expectEqual(wakeHeadless.status, 200, "无在线物理屏 wake 应自动挂起虚拟横屏并返回 200")
    if let wh = try? JSONSerialization.jsonObject(with: wakeHeadless.data) as? [String: Any] {
        expectEqual(wh["headlessVirtualActive"] as? Bool, true, "无物理屏唤醒应激活 headlessVirtualActive=true")
        expectEqual(wh["onlineDisplayCount"] as? Int, 0, "无物理屏唤醒 onlineDisplayCount 应为 0")
        expectEqual(wh["sunshineRunning"] as? Bool, true, "无物理屏唤醒后 Sunshine 应正常运行")
    } else {
        expect(false, "无物理屏 wake 响应解析失败")
    }

    let privHeadless = httpRequestSync(url: endpoint("/api/privacy"), method: "POST", token: token, body: Data("{\"ddcDim\":true}".utf8))
    expectEqual(privHeadless.status, 200, "虚拟横屏期间 /api/privacy 应安全跳过物理 DDC 并返回 200")
    if let ph = try? JSONSerialization.jsonObject(with: privHeadless.data) as? [String: Any] {
        expectEqual(ph["ddcDimmed"] as? Bool, false, "虚拟横屏无物理屏可调背光，ddcDimmed 必须保持 false")
    } else {
        expect(false, "虚拟横屏 /api/privacy 响应解析失败")
    }

    let resHeadless = httpRequestSync(url: endpoint("/api/resolution"), method: "POST", token: token, body: Data("{\"preset\":\"custom\",\"width\":1920,\"height\":1080}".utf8))
    expectEqual(resHeadless.status, 200, "虚拟横屏期间切换 1920x1080 应返回 200")
    if let rh = try? JSONSerialization.jsonObject(with: resHeadless.data) as? [String: Any] {
        expectEqual(rh["displayPreset"] as? String, "1920x1080", "虚拟横屏应切换为 1920x1080")
        expectEqual(rh["headlessVirtualActive"] as? Bool, true, "切分辨率后仍保持 headlessVirtualActive=true")
    } else {
        expect(false, "虚拟横屏 /api/resolution 响应解析失败")
    }

    // 断开回归待命应自动销毁无头虚拟横屏
    _ = httpRequestSync(url: endpoint("/api/session/disconnect"), method: "POST", token: token, body: Data("{\"stopRemote\":true}".utf8))
    let discHeadlessDeadline = Date().addingTimeInterval(2.0)
    while (mgr.isRunning || ctrl.isHeadlessVirtualActive) && Date() < discHeadlessDeadline {
        usleep(30_000)
    }
    expect(!mgr.isRunning, "无头态断开应停 Sunshine")
    expect(!ctrl.isHeadlessVirtualActive, "无头态断开回归待命后必须自动销毁虚拟横屏")

    // 6) 远控进行中物理屏突然掉线（显示器切信号源）：去抖二次确认后自动激活虚拟横屏并重启 Sunshine 不断流
    ctrl.simulatedOnlinePhysicalDisplayCount = 1
    let wakeOnline = httpRequestSync(url: endpoint("/api/session/wake"), method: "POST", token: token, body: Data("{\"preset\":\"landscape_1152\"}".utf8))
    expectEqual(wakeOnline.status, 200, "有物理屏时正常唤醒应返回 200")
    expect(!ctrl.isHeadlessVirtualActive, "有物理屏时不应启用无头虚拟横屏")
    let pidBeforeDrop = mgr.processIdentifier ?? 0
    expect(pidBeforeDrop > 0, "掉线前应有活跃 Sunshine PID")

    ctrl.simulatedOnlinePhysicalDisplayCount = 0
    ctrl.handleDisplayConfigurationChanged(debounceNanoseconds: 60_000_000)
    let dropDeadline = Date().addingTimeInterval(3.0)
    while (!ctrl.isHeadlessVirtualActive || !mgr.isRunning || (mgr.processIdentifier ?? 0) == pidBeforeDrop) && Date() < dropDeadline {
        usleep(40_000)
    }
    expect(ctrl.isHeadlessVirtualActive, "远控中物理屏归零经去抖确认后必须自动挂起 16:9 虚拟横屏")
    expect(mgr.isRunning, "自动挂起虚拟横屏后 Sunshine 必须保持在线不断流")
    expect((mgr.processIdentifier ?? 0) != pidBeforeDrop, "挂起虚拟横屏后必须重启 Sunshine 以绑定新虚拟屏")

    let standbyLog = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
    expect(standbyLog.contains("REQ method=POST path=/api/session/wake status=423 err=screen_locked"), "日志应记录锁屏 423 拦截")
    expect(standbyLog.contains("REQ method=POST path=/api/session/wake status=200 err=none"), "日志应记录成功唤醒摘要")
    expect(!standbyLog.contains(token), "待命测试日志严禁泄露 Token 原文")

    // 7) B2 回归：待命唤醒落盘 remote-restore-state.json -> 正常断开删除基线文件并重置内存基线 -> 二次唤醒重写新基线 + 还原失败保留文件负例
    let baselineDir = tmpDir.appendingPathComponent("b2-baseline", isDirectory: true)
    try? fm.createDirectory(at: baselineDir, withIntermediateDirectories: true)
    let baselinePath = baselineDir.appendingPathComponent("remote-restore-state.json").path

    let mgrB2 = SunshineManager(executablePath: mockBin.path, configDirectoryURL: tmpDir.appendingPathComponent("conf-b2", isDirectory: true))
    let ctrlB2 = OfficeCompanionController(sunshineManager: mgrB2, hostName: "Standby-B2-Mac", hardwareActionsEnabled: false)
    defer {
        let s = DispatchSemaphore(value: 0)
        Task {
            _ = await ctrlB2.shutdownAndRestore(reason: .hostShutdown)
            s.signal()
        }
        _ = s.wait(timeout: .now() + 2.0)
    }

    let b2Sem = DispatchSemaphore(value: 0)
    Task {
        // 7a) 待命初始化不落盘基线文件
        _ = await ctrlB2.prepareSession(
            enableSunshine: false,
            restoreStatePath: baselinePath,
            standbyModeEnabled: true,
            preventSystemSleepInStandby: true,
            lockAndSleepOnDisconnect: false
        )
        expect(!fm.fileExists(atPath: baselinePath), "纯待命初始化不应提前写出 remote-restore-state.json")
        expect(!ctrlB2.hasCapturedDisplayBaseline, "纯待命初始化不应缓存显示基线")

        // 7b) 第 1 次唤醒 -> 写入磁盘基线文件并缓存内存基线
        let w1 = await ctrlB2.wakeSession(CompanionWakeRequest(preset: "landscape_1152"))
        expectEqual(w1.status, 200, "B2 第 1 次唤醒应返回 200")
        expect(fm.fileExists(atPath: baselinePath), "第 1 次唤醒必须落盘 remote-restore-state.json")
        expect(ctrlB2.hasCapturedDisplayBaseline, "第 1 次唤醒后应缓存内存显示基线")

        // 7c) 正常断开回归待命（分辨率 + DDC 均还原成功）-> 删除磁盘基线文件并重置内存基线
        ctrlB2.simulatedRestoreOutcome = { _ in (resolutionOK: true, ddcOK: true) }
        let r1 = await ctrlB2.returnToStandby(triggerLockAndSleepIfEnabled: false)
        expect(r1.restoredResolution && r1.sunshineStopped, "B2 正常回归待命应还原成功并停 Sunshine")
        expect(!fm.fileExists(atPath: baselinePath), "B2 回归待命完整还原后必须删除磁盘 remote-restore-state.json")
        expect(!ctrlB2.hasCapturedDisplayBaseline, "B2 回归待命完整还原后必须重置 DisplayModeController 内存基线")

        // 7d) 第 2 次唤醒 -> 重新采集并写出新基线文件
        let w2 = await ctrlB2.wakeSession(CompanionWakeRequest(preset: "portrait_1680"))
        expectEqual(w2.status, 200, "B2 第 2 次唤醒应返回 200")
        expect(fm.fileExists(atPath: baselinePath), "B2 第 2 次唤醒必须重新写出新的 remote-restore-state.json")
        expect(ctrlB2.hasCapturedDisplayBaseline, "B2 第 2 次唤醒后必须重新建立内存显示基线")

        // 7e) 负例：DDC 还原失败 -> 严守 GREEN_LOCK-1 必须保留磁盘基线文件与内存基线
        ctrlB2.simulatedRestoreOutcome = { _ in (resolutionOK: true, ddcOK: false) }
        _ = await ctrlB2.returnToStandby(triggerLockAndSleepIfEnabled: false)
        expect(fm.fileExists(atPath: baselinePath), "B2 负例：DDC 还原失败时严禁删除 remote-restore-state.json")
        expect(ctrlB2.hasCapturedDisplayBaseline, "B2 负例：DDC 还原失败时严禁清空内存显示基线")

        // 7f) 负例：分辨率还原失败 -> 同样必须保留磁盘基线文件
        ctrlB2.simulatedRestoreOutcome = { _ in (resolutionOK: false, ddcOK: true) }
        _ = await ctrlB2.returnToStandby(triggerLockAndSleepIfEnabled: false)
        expect(fm.fileExists(atPath: baselinePath), "B2 负例：分辨率还原失败时严禁删除 remote-restore-state.json")

        // 清理收尾：恢复成功后再执行一次回归待命，确认可正常清零
        ctrlB2.simulatedRestoreOutcome = { _ in (resolutionOK: true, ddcOK: true) }
        _ = await ctrlB2.returnToStandby(triggerLockAndSleepIfEnabled: false)
        expect(!fm.fileExists(atPath: baselinePath), "B2 补救还原成功后应清理 remote-restore-state.json")
        expect(!ctrlB2.hasCapturedDisplayBaseline, "B2 补救还原成功后应清空内存基线")

        b2Sem.signal()
    }
    _ = b2Sem.wait(timeout: .now() + 5.0)
}

// MARK: - 14. 免 root AES-256-GCM 挑战-响应锁屏解锁 + 防重放 + 5 次失败 429 限流 + 退出自动锁屏熄屏门控测试

private func encryptUnlockPasswordForTest(password: String, token: String, challengeId: String, nonceBase64: String) -> String? {
    guard let nonceData = Data(base64Encoded: nonceBase64), nonceData.count == 32 else { return nil }
    let tokenTrimmed = token.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    var keyMaterial = Data("ScreenClipUnlockV1:".utf8)
    keyMaterial.append(Data(tokenTrimmed.utf8))
    keyMaterial.append(Data(":".utf8))
    keyMaterial.append(nonceData)
    let key = SymmetricKey(data: SHA256.hash(data: keyMaterial))
    guard let sealed = try? AES.GCM.seal(Data(password.utf8), using: key, authenticating: Data(challengeId.utf8)),
          let combined = sealed.combined else {
        return nil
    }
    return combined.base64EncodedString()
}

private func testEncryptedUnlockAndDisconnectLockBehavior() {
    let fm = FileManager.default
    let tmpDir = fm.temporaryDirectory.appendingPathComponent("screenclip-unlock-gcm-\(UUID().uuidString)", isDirectory: true)
    try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpDir) }

    let mockBin = tmpDir.appendingPathComponent("mock-sunshine.sh")
    let script = """
    #!/bin/sh
    echo "Info: Starting main loop"
    trap 'exit 0' TERM INT
    while true; do sleep 0.1; done
    """
    try? Data(script.utf8).write(to: mockBin)
    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockBin.path)

    let mgr = SunshineManager(executablePath: mockBin.path, configDirectoryURL: tmpDir.appendingPathComponent("conf", isDirectory: true))
    let ctrl = OfficeCompanionController(sunshineManager: mgr, hostName: "Unlock-Test-Mac", hardwareActionsEnabled: false)
    let token = "GCM9988K"
    let logURL = tmpDir.appendingPathComponent("companion-unlock.log")
    let server = OfficeCompanionServer(port: 0, token: token, controller: ctrl, logFileURL: logURL)
    defer { server.stop() }

    guard let boundPort = try? server.start(), boundPort > 0 else {
        expect(false, "AES-GCM 解锁测试伴随服务启动失败")
        return
    }
    func endpoint(_ path: String) -> URL {
        URL(string: "http://127.0.0.1:\(boundPort)\(path)")!
    }

    let prepSem = DispatchSemaphore(value: 0)
    Task {
        _ = await ctrl.prepareSession(
            enableSunshine: false,
            standbyModeEnabled: true,
            preventSystemSleepInStandby: true,
            lockAndSleepOnDisconnect: true
        )
        prepSem.signal()
    }
    _ = prepSem.wait(timeout: .now() + 2.0)

    // 1) 未鉴权访问 /api/unlock/challenge 必须返回 401
    let noAuthChal = httpRequestSync(url: endpoint("/api/unlock/challenge"), method: "GET", token: nil)
    expectEqual(noAuthChal.status, 401, "未鉴权 GET /api/unlock/challenge 必须返回 401")

    // 2) 合法挑战 + 正确密码解锁（locked -> unlocked）
    let secretPassword = "Test#Pass_2026!"
    ctrl.simulatedScreenLocked = true
    ctrl.simulatedUnlockExecutor = { pw in pw == secretPassword }

    let statusBefore = httpRequestSync(url: endpoint("/api/status"), method: "GET", token: token)
    expectEqual(statusBefore.status, 200, "GET /api/status 应返回 200")
    if let st = try? JSONDecoder().decode(CompanionStatusResponse.self, from: statusBefore.data) {
        expectEqual(st.screenLocked, true, "锁屏态 status.screenLocked 应为 true")
        expect(st.unlockSupported != nil, "status.unlockSupported 字段必须存在")
    } else {
        expect(false, "GET /api/status 解码失败")
    }

    let chal1 = httpRequestSync(url: endpoint("/api/unlock/challenge"), method: "GET", token: token)
    expectEqual(chal1.status, 200, "GET /api/unlock/challenge 应返回 200")
    guard let c1 = try? JSONDecoder().decode(CompanionUnlockChallengeResponse.self, from: chal1.data) else {
        expect(false, "挑战响应解码失败")
        return
    }
    expectEqual(c1.ok, true, "challenge.ok 应为 true")
    expectEqual(c1.expiresInSeconds, 30, "challenge.expiresInSeconds 应为 30")
    expectEqual(Data(base64Encoded: c1.nonceBase64)?.count, 32, "challenge nonce 必须为 32 字节随机值")

    guard let cipher1 = encryptUnlockPasswordForTest(password: secretPassword, token: token, challengeId: c1.challengeId, nonceBase64: c1.nonceBase64) else {
        expect(false, "AES-256-GCM 加密测试密码失败")
        return
    }
    let unlockBody1 = try! JSONEncoder().encode(CompanionUnlockRequest(challengeId: c1.challengeId, ciphertextBase64: cipher1))
    let unlock1 = httpRequestSync(url: endpoint("/api/session/unlock"), method: "POST", token: token, body: unlockBody1)
    expectEqual(unlock1.status, 200, "正确 AES-GCM 密文解锁应返回 200")
    if let d = try? JSONSerialization.jsonObject(with: unlock1.data) as? [String: Any] {
        expectEqual(d["ok"] as? Bool, true, "unlock ok 应为 true")
        expectEqual(d["unlocked"] as? Bool, true, "unlocked 应为 true")
        expectEqual(d["alreadyUnlocked"] as? Bool, false, "从锁屏解开 alreadyUnlocked 应为 false")
    } else {
        expect(false, "解锁成功响应解析失败")
    }

    // 3) 同一 challengeId 重放必须被立即拒绝（单次消费防重放）
    let replay = httpRequestSync(url: endpoint("/api/session/unlock"), method: "POST", token: token, body: unlockBody1)
    expectEqual(replay.status, 400, "重放已消费的 challengeId 必须返回 400")
    if let d = try? JSONSerialization.jsonObject(with: replay.data) as? [String: Any] {
        expectEqual(d["error"] as? String, "invalid_or_expired_challenge", "重放错误码应为 invalid_or_expired_challenge")
    }

    // 4) 当前已解锁态请求解锁应直接返回 alreadyUnlocked=true（并清零失败计数）
    let chal2 = httpRequestSync(url: endpoint("/api/unlock/challenge"), method: "GET", token: token)
    let c2 = try! JSONDecoder().decode(CompanionUnlockChallengeResponse.self, from: chal2.data)
    let cipher2 = encryptUnlockPasswordForTest(password: secretPassword, token: token, challengeId: c2.challengeId, nonceBase64: c2.nonceBase64)!
    let unlockAlready = httpRequestSync(url: endpoint("/api/session/unlock"), method: "POST", token: token, body: try! JSONEncoder().encode(CompanionUnlockRequest(challengeId: c2.challengeId, ciphertextBase64: cipher2)))
    expectEqual(unlockAlready.status, 200, "未锁屏态解锁应返回 200")
    if let d = try? JSONSerialization.jsonObject(with: unlockAlready.data) as? [String: Any] {
        expectEqual(d["unlocked"] as? Bool, true, "未锁屏态 unlocked 应为 true")
        expectEqual(d["alreadyUnlocked"] as? Bool, true, "未锁屏态 alreadyUnlocked 应为 true")
    }

    // 4.5) B1 回归：服务端全大写 Token + 客户端使用小写/混合大小写 Token 加密解锁互通 + UnlockChallengeManager 大小写规范化直接验证
    ctrl.simulatedScreenLocked = true
    let mixedClientToken = " gCm9988k "
    let chalMixed = httpRequestSync(url: endpoint("/api/unlock/challenge"), method: "GET", token: mixedClientToken)
    expectEqual(chalMixed.status, 200, "B1 混合大小写 X-SC-Token 获取挑战应返回 200")
    let cMixed = try! JSONDecoder().decode(CompanionUnlockChallengeResponse.self, from: chalMixed.data)
    let cipherMixed = encryptUnlockPasswordForTest(password: secretPassword, token: mixedClientToken, challengeId: cMixed.challengeId, nonceBase64: cMixed.nonceBase64)!
    let unlockMixed = httpRequestSync(url: endpoint("/api/session/unlock"), method: "POST", token: mixedClientToken, body: try! JSONEncoder().encode(CompanionUnlockRequest(challengeId: cMixed.challengeId, ciphertextBase64: cipherMixed)))
    expectEqual(unlockMixed.status, 200, "B1 客户端混合大小写 Token 加密解锁应返回 200")
    if let d = try? JSONSerialization.jsonObject(with: unlockMixed.data) as? [String: Any] {
        expectEqual(d["unlocked"] as? Bool, true, "B1 客户端混合大小写 Token 解锁应成功")
        expectEqual(d["alreadyUnlocked"] as? Bool, false, "B1 锁屏态解开 alreadyUnlocked 应为 false")
    } else {
        expect(false, "B1 混合大小写 Token 解锁响应解析失败")
    }

    // 直接验证 UnlockChallengeManager 内部 .uppercased() 规范化（服务端传小写带空格，客户端用大写加密）
    let directMgr = UnlockChallengeManager()
    let directCh = directMgr.issueChallenge()
    let directCipher = encryptUnlockPasswordForTest(password: secretPassword, token: "GCM9988K", challengeId: directCh.challengeId, nonceBase64: directCh.nonceBase64)!
    switch directMgr.consumeAndDecrypt(challengeId: directCh.challengeId, ciphertextBase64: directCipher, token: " gcm9988k ") {
    case .decrypted(let pw):
        expectEqual(pw, secretPassword, "B1 UnlockChallengeManager 必须将服务端 Token 规范化为大写后解密成功")
    default:
        expect(false, "B1 UnlockChallengeManager 小写 Token 规范化解密失败")
    }

    // 5) 错误密码返回 403，且连续 5 次失败立即触发 429 限流（60s）
    ctrl.simulatedScreenLocked = true
    for attempt in 1...4 {
        let ch = try! JSONDecoder().decode(CompanionUnlockChallengeResponse.self, from: httpRequestSync(url: endpoint("/api/unlock/challenge"), method: "GET", token: token).data)
        let badCipher = encryptUnlockPasswordForTest(password: "WrongPass\(attempt)", token: token, challengeId: ch.challengeId, nonceBase64: ch.nonceBase64)!
        let resp = httpRequestSync(url: endpoint("/api/session/unlock"), method: "POST", token: token, body: try! JSONEncoder().encode(CompanionUnlockRequest(challengeId: ch.challengeId, ciphertextBase64: badCipher)))
        expectEqual(resp.status, 403, "第 \(attempt) 次错误密码应返回 403")
        if let d = try? JSONSerialization.jsonObject(with: resp.data) as? [String: Any] {
            expectEqual(d["error"] as? String, "unlock_failed", "错误密码错误码应为 unlock_failed")
        }
    }
    let ch5 = try! JSONDecoder().decode(CompanionUnlockChallengeResponse.self, from: httpRequestSync(url: endpoint("/api/unlock/challenge"), method: "GET", token: token).data)
    let badCipher5 = encryptUnlockPasswordForTest(password: "WrongPass5", token: token, challengeId: ch5.challengeId, nonceBase64: ch5.nonceBase64)!
    let resp5 = httpRequestSync(url: endpoint("/api/session/unlock"), method: "POST", token: token, body: try! JSONEncoder().encode(CompanionUnlockRequest(challengeId: ch5.challengeId, ciphertextBase64: badCipher5)))
    expectEqual(resp5.status, 429, "第 5 次连续解锁失败必须立即触发 429 限流")

    // 限流期即使提交正确密码也应保持 429 拦截
    let ch6 = try! JSONDecoder().decode(CompanionUnlockChallengeResponse.self, from: httpRequestSync(url: endpoint("/api/unlock/challenge"), method: "GET", token: token).data)
    let goodCipher6 = encryptUnlockPasswordForTest(password: secretPassword, token: token, challengeId: ch6.challengeId, nonceBase64: ch6.nonceBase64)!
    let resp6 = httpRequestSync(url: endpoint("/api/session/unlock"), method: "POST", token: token, body: try! JSONEncoder().encode(CompanionUnlockRequest(challengeId: ch6.challengeId, ciphertextBase64: goodCipher6)))
    expectEqual(resp6.status, 429, "60 秒限流期内必须拒绝所有解锁请求并返回 429")

    // 6) 退出自动锁屏并熄屏（lockAndSleepOnDisconnect）门控测试：
    //    - 仅手机主动正常断开 + 开关开启时触发
    //    - 开关关闭或本机紧急停止/hostShutdown 绝不触发
    let lockExecLock = NSLock()
    var lockAndSleepCount = 0
    ctrl.onLockAndSleepExecuted = {
        lockExecLock.lock()
        lockAndSleepCount += 1
        lockExecLock.unlock()
    }

    // 6a) 正常手机断开 + lockAndSleepOnDisconnect=true -> 必须触发 1 次
    ctrl.postRestoreLockDelayNanoseconds = 80_000_000
    ctrl.simulatedScreenLocked = false
    _ = httpRequestSync(url: endpoint("/api/session/wake"), method: "POST", token: token, body: Data())
    _ = httpRequestSync(url: endpoint("/api/session/disconnect"), method: "POST", token: token, body: Data("{\"stopRemote\":true}".utf8))
    let lockDeadline = Date().addingTimeInterval(2.0)
    while Date() < lockDeadline {
        lockExecLock.lock()
        let c = lockAndSleepCount
        lockExecLock.unlock()
        if c >= 1 { break }
        usleep(30_000)
    }
    lockExecLock.lock()
    let countAfterNormalDisconnect = lockAndSleepCount
    lockExecLock.unlock()
    expectEqual(countAfterNormalDisconnect, 1, "手机正常断开且 lockAndSleepOnDisconnect=true 时必须触发自动锁屏熄屏")

    // 6b) lockAndSleepOnDisconnect=false 时正常断开 -> 绝不触发
    ctrl.setStandbyOptions(standbyModeEnabled: true, preventSystemSleepInStandby: true, lockAndSleepOnDisconnect: false)
    _ = httpRequestSync(url: endpoint("/api/session/wake"), method: "POST", token: token, body: Data())
    _ = httpRequestSync(url: endpoint("/api/session/disconnect"), method: "POST", token: token, body: Data("{\"stopRemote\":true}".utf8))
    usleep(300_000)
    lockExecLock.lock()
    let countAfterDisabled = lockAndSleepCount
    lockExecLock.unlock()
    expectEqual(countAfterDisabled, 1, "关闭 lockAndSleepOnDisconnect 后正常断开绝不应触发锁屏熄屏")

    // 6c) 开启开关但通过本机 hostShutdown（模拟 3 次 Esc / 紧急停止）退出 -> 绝不触发锁屏熄屏
    ctrl.setStandbyOptions(standbyModeEnabled: false, preventSystemSleepInStandby: false, lockAndSleepOnDisconnect: true)
    let stopSem = DispatchSemaphore(value: 0)
    Task {
        _ = await ctrl.shutdownAndRestore(reason: .hostShutdown, keepPrivacyShell: false)
        stopSem.signal()
    }
    _ = stopSem.wait(timeout: .now() + 2.0)
    lockExecLock.lock()
    let countAfterEmergency = lockAndSleepCount
    lockExecLock.unlock()
    expectEqual(countAfterEmergency, 1, "本机紧急停止/hostShutdown 绝不应触发自动锁屏熄屏")

    // 7) 脱敏日志核查：绝不泄露密码明文、密文或配对码明文
    let unlockLog = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
    expect(!unlockLog.contains(secretPassword), "日志严禁泄露解锁密码明文")
    expect(!unlockLog.contains("WrongPass"), "日志严禁泄露错误密码明文")
    expect(!unlockLog.contains(cipher1), "日志严禁泄露 AES-GCM 密文")
    expect(!unlockLog.contains(token), "日志严禁泄露 Token 明文")
    expect(unlockLog.contains("REQ method=GET path=/api/unlock/challenge status=200"), "日志应记录脱敏挑战签发记录")
    expect(unlockLog.contains("REQ method=POST path=/api/session/unlock status=200 err=none unlocked=true"), "日志应记录脱敏解锁成功状态")
    expect(unlockLog.contains("REQ method=POST path=/api/session/unlock status=429 err=unlock_rate_limited"), "日志应记录 429 限流状态")
}

// MARK: - 15. 延迟锁屏重连竞态取消 + lockTransitionInFlight 423 守卫 + sunshine-last.log / companion-prev.log 落盘验证

private func testLockRaceGuardAndLogPersistence() {
    let fm = FileManager.default
    let tmpDir = fm.temporaryDirectory.appendingPathComponent("screenclip-lock-race-\(UUID().uuidString)", isDirectory: true)
    try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpDir) }

    let mockBin = tmpDir.appendingPathComponent("mock-sunshine.sh")
    let script = """
    #!/bin/sh
    echo "Info: Starting main loop"
    echo "Info: Configuration UI available at [https://localhost:47990]"
    trap 'exit 0' TERM INT
    while true; do sleep 0.1; done
    """
    try? Data(script.utf8).write(to: mockBin)
    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockBin.path)

    let sunshineLogURL = tmpDir.appendingPathComponent("sunshine-last.log")
    let companionLogURL = tmpDir.appendingPathComponent("companion-last.log")
    let companionPrevURL = tmpDir.appendingPathComponent("companion-prev.log")

    let mgr = SunshineManager(
        executablePath: mockBin.path,
        configDirectoryURL: tmpDir.appendingPathComponent("conf", isDirectory: true),
        logFileURL: sunshineLogURL
    )
    let ctrl = OfficeCompanionController(sunshineManager: mgr, hostName: "RaceGuard-Mac", hardwareActionsEnabled: false)
    let token = "RACE1234"
    let server = OfficeCompanionServer(port: 0, token: token, controller: ctrl, logFileURL: companionLogURL)
    defer {
        server.stop()
        let sem = DispatchSemaphore(value: 0)
        Task {
            _ = await ctrl.shutdownAndRestore(reason: .hostShutdown)
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 2.0)
    }

    // 校验方案 A 默认延迟确为 1.2s
    expectEqual(ctrl.postRestoreLockDelayNanoseconds, 1_200_000_000, "默认延迟锁屏时长必须为 1.2s (1_200_000_000ns)")

    guard let boundPort = try? server.start(), boundPort > 0 else {
        expect(false, "竞态测试伴随服务启动失败")
        return
    }
    func endpoint(_ path: String) -> URL {
        URL(string: "http://127.0.0.1:\(boundPort)\(path)")!
    }

    let prepSem = DispatchSemaphore(value: 0)
    Task {
        _ = await ctrl.prepareSession(
            enableSunshine: false,
            standbyModeEnabled: true,
            preventSystemSleepInStandby: true,
            lockAndSleepOnDisconnect: true
        )
        prepSem.signal()
    }
    _ = prepSem.wait(timeout: .now() + 2.0)

    // 1) 1.2s 延迟锁屏窗口内重连 -> 立即取消待执行锁屏，绝不反手锁屏
    let lockCounterLock = NSLock()
    var lockExecutedCount = 0
    ctrl.onLockAndSleepExecuted = {
        lockCounterLock.lock()
        lockExecutedCount += 1
        lockCounterLock.unlock()
    }
    ctrl.postRestoreLockDelayNanoseconds = 350_000_000 // 350ms 模拟延迟窗口
    ctrl.simulatedScreenLocked = false

    let w1 = httpRequestSync(url: endpoint("/api/session/wake"), method: "POST", token: token, body: Data())
    expectEqual(w1.status, 200, "竞态测试第 1 次 wake 应返回 200")

    let discSem = DispatchSemaphore(value: 0)
    Task {
        _ = await ctrl.returnToStandby(triggerLockAndSleepIfEnabled: true)
        discSem.signal()
    }
    _ = discSem.wait(timeout: .now() + 2.0)

    // 处于 350ms 延迟窗口内（仅过 80ms），手机立刻发起重连 wake
    usleep(80_000)
    let wReconnect = httpRequestSync(url: endpoint("/api/session/wake"), method: "POST", token: token, body: Data())
    expectEqual(wReconnect.status, 200, "1.2s 延迟窗口内重连 wake 应成功返回 200")

    // 等超过原 350ms 窗口，确认旧延迟锁屏已被彻底取消
    usleep(450_000)
    lockCounterLock.lock()
    let countAfterCancel = lockExecutedCount
    lockCounterLock.unlock()
    expectEqual(countAfterCancel, 0, "延迟锁屏窗口内重连必须取消锁屏任务，绝不可反手锁屏")

    // 2) lockTransitionInFlight == true 异步锁屏生效窗口期间：status.screenLocked 必须为 true，wake 必须返回 423
    ctrl.postRestoreLockDelayNanoseconds = 40_000_000 // 40ms 后触发异步锁屏
    ctrl.lockTransitionPollingTimeoutSeconds = 0.8
    ctrl.simulatedScreenLocked = false
    ctrl.simulatedLockExecutor = {
        // 模拟 SACLockScreenImmediate 异步生效：调用后 350ms 系统 CGSSessionScreenIsLocked 才置为 true
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.35) {
            ctrl.simulatedScreenLocked = true
        }
    }

    let discSem2 = DispatchSemaphore(value: 0)
    Task {
        _ = await ctrl.returnToStandby(triggerLockAndSleepIfEnabled: true)
        discSem2.signal()
    }
    _ = discSem2.wait(timeout: .now() + 2.0)

    // 等待进入 lockTransitionInFlight == true（此时 simulatedScreenLocked 仍为 false）
    let inFlightDeadline = Date().addingTimeInterval(1.0)
    while !ctrl.isLockTransitionInFlight && Date() < inFlightDeadline {
        usleep(10_000)
    }
    expect(ctrl.isLockTransitionInFlight, "触发异步锁屏后应立即进入 lockTransitionInFlight 守卫态")
    expectEqual(ctrl.simulatedScreenLocked, false, "验证此时底层模拟锁屏标志尚未生效（处于异步窗口）")

    let stInFlight = httpRequestSync(url: endpoint("/api/status"), method: "GET", token: token)
    expectEqual(stInFlight.status, 200, "lockTransitionInFlight 期间 GET /api/status 应返回 200")
    if let decoded = try? JSONDecoder().decode(CompanionStatusResponse.self, from: stInFlight.data) {
        expectEqual(decoded.screenLocked, true, "lockTransitionInFlight 期间 status.screenLocked 必须为 true，绝不跳过 Face ID")
    } else {
        expect(false, "lockTransitionInFlight 期间 /api/status 解码失败")
    }

    let wakeInFlight = httpRequestSync(url: endpoint("/api/session/wake"), method: "POST", token: token, body: Data())
    expectEqual(wakeInFlight.status, 423, "lockTransitionInFlight 期间 POST /api/session/wake 必须返回 423 Locked")

    // 等待异步锁屏落定、守卫释放
    let settleDeadline = Date().addingTimeInterval(1.5)
    while ctrl.isLockTransitionInFlight && Date() < settleDeadline {
        usleep(20_000)
    }
    expect(!ctrl.isLockTransitionInFlight, "异步锁屏生效后 lockTransitionInFlight 应清除")
    expectEqual(ctrl.simulatedScreenLocked, true, "异步锁屏最终应落定为已锁屏")
    lockCounterLock.lock()
    let countAfterInFlight = lockExecutedCount
    lockCounterLock.unlock()
    expectEqual(countAfterInFlight, 1, "异步锁屏完成后应触发 1 次锁屏完成回调")

    // 3) sunshine-last.log 落盘与 0600 权限校验
    let logDeadline = Date().addingTimeInterval(1.5)
    var sunshineLogText = ""
    while Date() < logDeadline {
        sunshineLogText = (try? String(contentsOf: sunshineLogURL, encoding: .utf8)) ?? ""
        if sunshineLogText.contains("Starting main loop") { break }
        usleep(30_000)
    }
    expect(fm.fileExists(atPath: sunshineLogURL.path), "SunshineManager 启动后必须落盘 sunshine-last.log")
    expectEqual(posixPermissions(of: sunshineLogURL.path), 0o600, "sunshine-last.log 文件权限必须为 0600")
    expect(sunshineLogText.contains("Starting main loop"), "sunshine-last.log 必须记录托管 Sunshine stdout 日志")

    // 4) companion-last.log 重启轮转为 companion-prev.log（权限 0600，保留前 1 份现场）
    server.stop()
    let server2 = OfficeCompanionServer(port: 0, token: token, controller: ctrl, logFileURL: companionLogURL)
    defer { server2.stop() }
    _ = try? server2.start()
    expect(fm.fileExists(atPath: companionPrevURL.path), "重启伴随服务时必须将前次日志轮转为 companion-prev.log")
    expectEqual(posixPermissions(of: companionPrevURL.path), 0o600, "companion-prev.log 权限必须为 0600")
    let prevText = (try? String(contentsOf: companionPrevURL, encoding: .utf8)) ?? ""
    expect(prevText.contains("REQ method=POST path=/api/session/wake status=423"), "companion-prev.log 必须完整保留前一次会话日志")
    expectEqual(posixPermissions(of: companionLogURL.path), 0o600, "新会话 companion-last.log 权限必须为 0600")
}

// MARK: - 16. 复发根治专项：解锁/断开串行防对撞 + 有界 DDC 超时守住 GREEN_LOCK-1 + 持久 UserIsActive 状态机

private func testUnlockSerializationBoundedDDCAndUserActivityStateMachine() {
    let fm = FileManager.default
    let tmpDir = fm.temporaryDirectory.appendingPathComponent("screenclip-recurrence-fix-\(UUID().uuidString)", isDirectory: true)
    try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpDir) }

    // 1) 持久 UserIsActive 断言状态机：先建新再释旧、绝不 0ms 即放、release 与 deinit 零泄漏
    var nextAssertionID: UInt32 = 100
    var createdLog: [(id: UInt32, reason: String)] = []
    var releasedLog: [UInt32] = []
    var timeline: [String] = []
    let backend = PowerAssertionBackend(
        declareUserActivity: { reason in
            nextAssertionID += 1
            let id = nextAssertionID
            createdLog.append((id, reason))
            timeline.append("create:\(id)")
            return id
        },
        releaseAssertion: { id in
            releasedLog.append(id)
            timeline.append("release:\(id)")
        }
    )

    do {
        let power = LockAndPowerHelper(backend: backend)
        expect(!power.isHoldingUserActivity, "初始态不应持有 UserIsActive 断言")
        expect(power.acquireOrRefreshUserActivity(reason: "ScreenClipRemoteUnlockWake"), "首次申请 UserIsActive 应成功")
        expect(power.isHoldingUserActivity, "申请后必须持续持留 UserIsActive，绝不 0ms 立刻释放")
        expectEqual(releasedLog.count, 0, "首次申请后不应立即释放断言")
        expectEqual(power.userActivityRefreshCount, 1, "首次申请刷新计数应为 1")

        expect(power.acquireOrRefreshUserActivity(reason: "ScreenClipRemoteSessionActive"), "二次刷新 UserIsActive 应成功")
        expect(power.isHoldingUserActivity, "刷新后仍应持续持留 UserIsActive")
        expectEqual(power.userActivityRefreshCount, 2, "二次刷新计数应为 2")
        expectEqual(releasedLog, [101], "刷新必须释放旧断言 101 而保留新断言 102")
        expectEqual(timeline, ["create:101", "create:102", "release:101"], "刷新顺序必须严格先建新断言再释旧断言，零空窗")

        power.releaseUserActivity()
        expect(!power.isHoldingUserActivity, "releaseUserActivity 后应标记未持有")
        expectEqual(releasedLog, [101, 102], "releaseUserActivity 必须释放当前断言 102")

        // 再次申请 103 后退出作用域，验证 deinit 兜底释放
        expect(power.acquireOrRefreshUserActivity(reason: "DeinitCheck"), "第三次申请应成功")
        expect(power.isHoldingUserActivity, "作用域内应持有断言 103")
    }
    expectEqual(releasedLog, [101, 102, 103], "deinit 必须自动兜底释放遗留的 UserIsActive 断言 103")

    // 2) Arm64DDCController.restoreOriginalBrightness(maxDurationSeconds:) 有界超时快速返回 false 且严守 GREEN_LOCK-1 保留快照
    var panelAsleepBlocked = false
    var liveBrightness = 72
    let slowDDC = Arm64DDCController(transport: Arm64DDCTransport(
        resolveService: {
            if panelAsleepBlocked {
                usleep(70_000)
                return nil
            }
            return NSObject()
        },
        readVCP: { _, vcp in
            guard vcp == 0x10 else { return nil }
            if panelAsleepBlocked {
                usleep(70_000)
                return nil
            }
            return (liveBrightness, 100)
        },
        writeVCP: { _, vcp, val in
            guard vcp == 0x10 else { return false }
            liveBrightness = Int(val)
            return true
        },
        sleepMicroseconds: { us in
            usleep(min(us, 80_000))
        }
    ))

    let dimRes = slowDDC.dimToZeroVerified()
    expect(dimRes.ok && slowDDC.savedBrightnessSnapshot == 72, "有界 DDC 测试前应先成功压暗并快照原亮度 72")

    // 模拟熄屏后 I2C 阻塞，要求在 maxDurationSeconds=0.25s 内及时返回 false 且不丢失快照
    panelAsleepBlocked = true
    let startTime = Date()
    let restoreTimedOut = slowDDC.restoreOriginalBrightness(maxDurationSeconds: 0.25)
    let elapsedSec = Date().timeIntervalSince(startTime)
    expect(!restoreTimedOut, "熄屏 I2C 超时耗尽预算后 restoreOriginalBrightness 必须返回 false")
    expect(elapsedSec < 0.8, "有界 DDC 还原必须在预算附近迅速中止，绝不卡死 19 秒（实际耗时 \(String(format: "%.2f", elapsedSec))s）")
    expectEqual(slowDDC.savedBrightnessSnapshot, 72, "超时失败后必须保留原亮度快照 72 供后续兜底恢复")
    expect(slowDDC.isDimmedState, "超时失败后必须保持 isDimmedState=true 避免误判已还原")

    // 3) performEncryptedUnlock 与 returnToStandby 严格串行互斥（绝不撞车）+ DDC 失败保留 remote-restore-state.json
    let mockBin = tmpDir.appendingPathComponent("mock-sunshine.sh")
    let script = """
    #!/bin/sh
    echo "Info: Starting main loop"
    trap 'exit 0' TERM INT
    while true; do sleep 0.1; done
    """
    try? Data(script.utf8).write(to: mockBin)
    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockBin.path)

    let baselinePath = tmpDir.appendingPathComponent("remote-restore-state.json").path
    let mgr = SunshineManager(executablePath: mockBin.path, configDirectoryURL: tmpDir.appendingPathComponent("conf", isDirectory: true))
    let ctrl = OfficeCompanionController(sunshineManager: mgr, hostName: "SerialUnlock-Mac", hardwareActionsEnabled: false)
    let token = "SERI8899"
    let secretPw = "Unlock#Serial1"

    let orderLock = NSLock()
    var activeCount = 0
    var maxConcurrent = 0
    var events: [String] = []

    let runSem = DispatchSemaphore(value: 0)
    Task {
        _ = await ctrl.prepareSession(
            enableSunshine: false,
            restoreStatePath: baselinePath,
            standbyModeEnabled: true,
            preventSystemSleepInStandby: true,
            lockAndSleepOnDisconnect: false
        )
        _ = await ctrl.wakeSession(CompanionWakeRequest(preset: "landscape_1152"))
        expect(fm.fileExists(atPath: baselinePath), "唤醒后应落盘 remote-restore-state.json")

        ctrl.simulatedScreenLocked = true
        ctrl.simulatedRestoreOutcome = { _ in
            orderLock.lock()
            activeCount += 1
            if activeCount > maxConcurrent { maxConcurrent = activeCount }
            events.append("restore_start")
            orderLock.unlock()

            usleep(160_000)

            orderLock.lock()
            events.append("restore_end")
            activeCount -= 1
            orderLock.unlock()
            return (resolutionOK: true, ddcOK: false) // 故意模拟 DDC 还原失败验证 GREEN_LOCK-1
        }
        ctrl.simulatedUnlockExecutor = { pw in
            orderLock.lock()
            activeCount += 1
            if activeCount > maxConcurrent { maxConcurrent = activeCount }
            events.append("unlock_exec")
            orderLock.unlock()
            defer {
                orderLock.lock()
                activeCount -= 1
                orderLock.unlock()
            }
            return pw == secretPw
        }

        let chal = ctrl.issueUnlockChallenge()
        let cipher = encryptUnlockPasswordForTest(password: secretPw, token: token, challengeId: chal.challengeId, nonceBase64: chal.nonceBase64)!

        async let standbyTask = ctrl.returnToStandby(triggerLockAndSleepIfEnabled: false)
        // 30ms 后在 returnToStandby 正在执行途中并发发起解锁请求
        try? await Task.sleep(nanoseconds: 30_000_000)
        async let unlockTask = ctrl.performEncryptedUnlock(challengeId: chal.challengeId, ciphertextBase64: cipher, token: token)

        let (_, unlockRes) = await (standbyTask, unlockTask)
        expectEqual(unlockRes.status, 200, "排队等待 returnToStandby 完成后，加密解锁应返回 200")
        expectEqual(unlockRes.body["unlocked"] as? Bool, true, "串行排队后加密解锁应成功")
        expectEqual(maxConcurrent, 1, "returnToStandby 与 performEncryptedUnlock 必须严格串行互斥，最大并发度必须为 1")
        expectEqual(events, ["restore_start", "restore_end", "unlock_exec"], "performEncryptedUnlock 必须等待 returnToStandby 完整结束后才执行")
        expect(fm.fileExists(atPath: baselinePath), "DDC 还原失败时必须保留 remote-restore-state.json（严守 GREEN_LOCK-1）")

        _ = await ctrl.shutdownAndRestore(reason: .hostShutdown)
        runSem.signal()
    }
    _ = runSem.wait(timeout: .now() + 5.0)
}

func testLANEightBugFixesEndToEnd() {
    let fm = FileManager.default
    let tmpDir = fm.temporaryDirectory.appendingPathComponent("screenclip-lan8-\(UUID().uuidString)", isDirectory: true)
    try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpDir) }

    // ------------------------------------------------------------
    // 场景 1（Bug #5A）：第 2 轮解锁前安全清框必须仅发送 ⌘A (0x00 + .maskCommand) + Delete (0x33)，严禁发送 0x35 (Esc)
    // ------------------------------------------------------------
    var recordedClearKeys: [(code: CGKeyCode, hasCmd: Bool, down: Bool)] = []
    LockAndPowerHelper.clearLockScreenInputBox(stepDelayMicroseconds: 0) { code, flags, down in
        recordedClearKeys.append((code: code, hasCmd: flags.contains(.maskCommand), down: down))
    }
    expectEqual(recordedClearKeys.count, 4, "清框应发送 4 个硬件键事件（⌘A down/up + Delete down/up）")
    if recordedClearKeys.count == 4 {
        expect(recordedClearKeys[0].code == 0x00 && recordedClearKeys[0].hasCmd && recordedClearKeys[0].down, "第 1 键应为 ⌘A down")
        expect(recordedClearKeys[1].code == 0x00 && recordedClearKeys[1].hasCmd && !recordedClearKeys[1].down, "第 2 键应为 ⌘A up")
        expect(recordedClearKeys[2].code == 0x33 && !recordedClearKeys[2].hasCmd && recordedClearKeys[2].down, "第 3 键应为 Delete down")
        expect(recordedClearKeys[3].code == 0x33 && !recordedClearKeys[3].hasCmd && !recordedClearKeys[3].down, "第 4 键应为 Delete up")
    }
    expect(!recordedClearKeys.contains(where: { $0.code == 0x35 }), "锁屏清框严禁发送 Esc (0x35) 导致显示器熄屏")

    // ------------------------------------------------------------
    // 场景 2（Bug #2B）：dimToZeroVerified 与 setBrightnessVerified 严格遵守总时间预算，绝不拖死客户端
    // ------------------------------------------------------------
    let fakeSvc = NSObject()
    let slowDDC = Arm64DDCController(transport: Arm64DDCTransport(
        resolveService: { fakeSvc },
        readVCP: { _, _ in
            usleep(60_000)
            return nil
        },
        writeVCP: { _, _, _ in false },
        sleepMicroseconds: { us in usleep(min(us, 60_000)) }
    ))
    let t0 = Date()
    let dimBudgetRes = slowDDC.dimToZeroVerified(maxDurationSeconds: 0.20)
    let dimElapsed = Date().timeIntervalSince(t0)
    expect(!dimBudgetRes.ok, "I2C 阻塞耗尽预算时 dimToZeroVerified 必须返回 ok=false")
    expect(dimElapsed < 0.7, "dimToZeroVerified 必须在预算附近迅速中止（实际 \(String(format: "%.2f", dimElapsed))s）")

    let t1 = Date()
    let setBudgetRes = slowDDC.setBrightnessVerified(45, maxDurationSeconds: 0.20)
    let setElapsed = Date().timeIntervalSince(t1)
    expect(!setBudgetRes.ok, "I2C 阻塞耗尽预算时 setBrightnessVerified 必须返回 ok=false")
    expect(setElapsed < 0.7, "setBrightnessVerified 必须在预算附近迅速中止（实际 \(String(format: "%.2f", setElapsed))s）")

    // ------------------------------------------------------------
    // 场景 3（Bug #4）：sunshine.conf 显式锁定 encoder = videotoolbox；sunshineReady == false 时 /api/session/wake 必须返回 HTTP 503 且释放电源断言
    // ------------------------------------------------------------
    let unreadyBin = tmpDir.appendingPathComponent("mock-sunshine-unready.sh")
    let unreadyScript = """
    #!/bin/sh
    echo "Info: Booting without ready banner"
    trap 'exit 0' TERM INT
    while true; do sleep 0.1; done
    """
    try? Data(unreadyScript.utf8).write(to: unreadyBin)
    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: unreadyBin.path)

    let unreadyConfDir = tmpDir.appendingPathComponent("conf-unready", isDirectory: true)
    let unreadyMgr = SunshineManager(executablePath: unreadyBin.path, configDirectoryURL: unreadyConfDir)
    let confURL = try? unreadyMgr.prepareIsolatedConfiguration()
    expect(confURL != nil, "prepareIsolatedConfiguration 应成功写入隔离配置")
    if let confURL, let confStr = try? String(contentsOf: confURL, encoding: .utf8) {
        expect(confStr.contains("encoder = videotoolbox"), "隔离 sunshine.conf 必须显式包含 encoder = videotoolbox")
    }

    let powerLock = NSLock()
    var nextAssertionID: IOPMAssertionID = 100
    var activeDisplayAssertions: Set<IOPMAssertionID> = []
    var activeUserAssertions: Set<IOPMAssertionID> = []
    let mockPowerHelper = LockAndPowerHelper(backend: PowerAssertionBackend(
        declareUserActivity: { _ in
            powerLock.lock()
            defer { powerLock.unlock() }
            nextAssertionID += 1
            activeUserAssertions.insert(nextAssertionID)
            return nextAssertionID
        },
        releaseAssertion: { aid in
            powerLock.lock()
            defer { powerLock.unlock() }
            activeUserAssertions.remove(aid)
            activeDisplayAssertions.remove(aid)
        },
        acquirePreventDisplaySleep: { _ in
            powerLock.lock()
            defer { powerLock.unlock() }
            nextAssertionID += 1
            activeDisplayAssertions.insert(nextAssertionID)
            return nextAssertionID
        }
    ))

    let unreadyCtrl = OfficeCompanionController(
        sunshineManager: unreadyMgr,
        hostName: "Unready-Mac",
        hardwareActionsEnabled: false,
        powerHelper: mockPowerHelper
    )
    // 使用极短超时避免测试等待 6 秒：通过将可执行路径指向不存在路径模拟安装缺失 + 启动已运行但未 ready 两种 503 分支
    let missingMgr = SunshineManager(
        executablePath: tmpDir.appendingPathComponent("non-existent-sunshine").path,
        configDirectoryURL: tmpDir.appendingPathComponent("conf-missing", isDirectory: true)
    )
    let missingCtrl = OfficeCompanionController(
        sunshineManager: missingMgr,
        hostName: "Missing-Mac",
        hardwareActionsEnabled: false,
        powerHelper: mockPowerHelper
    )

    let sem3 = DispatchSemaphore(value: 0)
    Task {
        _ = await missingCtrl.prepareSession(enableSunshine: false, standbyModeEnabled: true, preventSystemSleepInStandby: false)
        let missingWake = await missingCtrl.wakeSession(CompanionWakeRequest(preset: "landscape_1152"))
        expectEqual(missingWake.status, 503, "Sunshine 未安装时 wakeSession 必须返回 503")
        expect(!missingCtrl.isHoldingDisplayPowerAssertions, "wakeSession 提前失败返回后必须立即释放 PreventDisplaySleep 与 UserIsActive 断言")

        // 启动一个进程存活但永远不打印 Starting main loop 的 Sunshine，再调用 wakeSession 验证 alreadyRunning && !sunshineReady 必返 503
        _ = await unreadyCtrl.prepareSession(enableSunshine: false, standbyModeEnabled: true, preventSystemSleepInStandby: false)
        try? unreadyMgr.start()
        try? await Task.sleep(nanoseconds: 120_000_000)
        expect(unreadyMgr.isRunning && !unreadyMgr.isReady, "未就绪 Mock 进程应处于 running=true, ready=false")
        let unreadyWake = await unreadyCtrl.wakeSession(CompanionWakeRequest(preset: "landscape_1152"))
        expectEqual(unreadyWake.status, 503, "Sunshine 已运行但 sunshineReady == false 时 wakeSession 必须严格返回 HTTP 503")
        expectEqual(unreadyWake.body["error"] as? String, "sunshine_not_ready", "503 错误码必须为 sunshine_not_ready")
        expectEqual(unreadyWake.body["sunshineReady"] as? Bool, false, "503 响应必须诚实返回 sunshineReady=false")
        unreadyMgr.stop()
        _ = await unreadyCtrl.shutdownAndRestore(reason: .hostShutdown)
        sem3.signal()
    }
    _ = sem3.wait(timeout: .now() + 5.0)

    // ------------------------------------------------------------
    // 场景 4（Bug #1 + #2A + #5C + #6）：
    // - 120ms 内重连不被旧 disconnect 反杀
    // - 待命空闲/旧代次 applyPrivacy 安全拒绝（HTTP 409）且绝不触发硬件回调
    // - 0 物理屏断开且存在 remote-restore-state.json 时绝不删除基线文件
    // - 孤儿解锁看门狗超时自动释放断言并锁屏；收到新 wake 则取消看门狗
    // - POST /api/session/disconnect 携带 graceSeconds 宽限期内重连取消，超时后自动归位并锁屏
    // ------------------------------------------------------------
    let readyBin = tmpDir.appendingPathComponent("mock-sunshine-ready.sh")
    let readyScript = """
    #!/bin/sh
    echo "Info: Starting main loop"
    trap 'exit 0' TERM INT
    while true; do sleep 0.1; done
    """
    try? Data(readyScript.utf8).write(to: readyBin)
    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readyBin.path)

    let mgr = SunshineManager(executablePath: readyBin.path, configDirectoryURL: tmpDir.appendingPathComponent("conf-ready", isDirectory: true))
    let ctrl = OfficeCompanionController(
        sunshineManager: mgr,
        hostName: "LAN8-Mac",
        hardwareActionsEnabled: false,
        powerHelper: mockPowerHelper
    )
    ctrl.postRestoreLockDelayNanoseconds = 60_000_000
    ctrl.orphanUnlockWatchdogNanoseconds = 180_000_000

    let baselinePath = tmpDir.appendingPathComponent("remote-restore-state.json").path
    let token = "LAN8FIX1"
    let port: UInt16 = 19471
    let logFile = tmpDir.appendingPathComponent("lan8-companion.log")
    let server = OfficeCompanionServer(port: port, token: token, controller: ctrl, logFileURL: logFile)
    _ = try? server.start()
    defer { server.stop() }
    usleep(120_000)

    let reqURL: (String) -> URL = { path in
        URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    let lockCounterLock = NSLock()
    var lockTriggerCount = 0
    var privacyInvocations = 0
    ctrl.onLockAndSleepExecuted = {
        lockCounterLock.lock()
        lockTriggerCount += 1
        lockCounterLock.unlock()
    }
    ctrl.simulatedPrivacyHandler = { ddcDim, blackout in
        lockCounterLock.lock()
        privacyInvocations += 1
        lockCounterLock.unlock()
        return (ddcDimmed: ddcDim, blackoutEnabled: blackout)
    }

    let sem4 = DispatchSemaphore(value: 0)
    Task {
        _ = await ctrl.prepareSession(
            enableSunshine: false,
            restoreStatePath: baselinePath,
            standbyModeEnabled: true,
            preventSystemSleepInStandby: false,
            lockAndSleepOnDisconnect: true
        )

        // 4.1 待命空闲态调用 POST /api/privacy 试图压暗必须被 HTTP 409 安全拒绝，且绝不触碰 DDC 回调
        let idlePrivacyResp = httpRequestSync(
            url: reqURL("/api/privacy"),
            method: "POST",
            token: token,
            body: Data("{\"ddcDim\":true}".utf8)
        )
        expectEqual(idlePrivacyResp.status, 409, "待命空闲态（Sunshine 未运行）收到压暗请求必须返回 HTTP 409 安全拒绝")
        expectEqual(privacyInvocations, 0, "待命空闲态被拒的 /api/privacy 绝不可触发底层 DDC 压暗")

        // 4.2 唤醒会话 -> 拿到旧代次 -> 再发起一次新 wake 推进代次 -> 旧代次 returnToStandby 必须空操作，绝不反杀新会话
        let wake1 = await ctrl.wakeSession(CompanionWakeRequest(preset: "landscape_1152"))
        expectEqual(wake1.status, 200, "首次 wakeSession 应返回 200")
        let oldGen = ctrl.currentSessionGeneration()

        // 模拟旧会话发起 disconnect，但随后 40ms 内手机立即发起重连（HTTP POST /api/session/disconnect + 40ms 后 wakeSession）
        let discGraceResp = httpRequestSync(
            url: reqURL("/api/session/disconnect"),
            method: "POST",
            token: token,
            body: Data("{\"stopRemote\":true,\"graceSeconds\":0.25}".utf8)
        )
        expectEqual(discGraceResp.status, 200, "带 graceSeconds 的 /api/session/disconnect 应返回 200")
        if let dict = try? JSONSerialization.jsonObject(with: discGraceResp.data) as? [String: Any] {
            expectEqual(dict["graceSeconds"] as? Double, 0.25, "disconnect 响应应回显钳制后的 graceSeconds")
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        // 宽限期内新 wake 到来：必须取消宽限断开任务并推进代次
        let wake2 = await ctrl.wakeSession(CompanionWakeRequest(preset: "landscape_1152"))
        expectEqual(wake2.status, 200, "宽限期内重连 wakeSession 应返回 200")

        // 额外模拟一个拿着旧代次 oldGen 的滞后 returnToStandby 与滞后 applyPrivacy
        _ = await ctrl.returnToStandby(triggerLockAndSleepIfEnabled: true, expectedGeneration: oldGen)
        let stalePrivacy = await ctrl.applyPrivacy(ddcDim: true, blackout: nil, expectedGeneration: oldGen)
        expect(stalePrivacy.rejected, "携带旧会话代次的 applyPrivacy 必须被安全拒绝")
        expectEqual(privacyInvocations, 0, "旧会话代次的 applyPrivacy 绝不可触碰底层 DDC")

        // 等待超过原 0.25s 宽限期，确认新会话仍然健在且未误触发锁屏
        try? await Task.sleep(nanoseconds: 320_000_000)
        expect(mgr.isRunning, "宽限期内重连且旧代次断开被忽略后，Sunshine 必须保持运行绝不被反杀")
        let locksAfterReconnect = lockCounterLock.withLock { lockTriggerCount }
        expectEqual(locksAfterReconnect, 0, "宽限期内重连取消旧断开后，锁屏次数必须仍为 0")

        // 4.3 活跃态合法 /api/privacy 必须返回 HTTP 200 并生效
        let activePrivacyResp = httpRequestSync(
            url: reqURL("/api/privacy"),
            method: "POST",
            token: token,
            body: Data("{\"ddcDim\":true}".utf8)
        )
        expectEqual(activePrivacyResp.status, 200, "活跃远控态下的 /api/privacy 应返回 200")
        expectEqual(privacyInvocations, 1, "活跃远控态下的 /api/privacy 应执行 1 次底层 DDC")

        // 4.4 0 物理屏断开且磁盘存在 remote-restore-state.json：绝不可删除基线文件（严守 GREEN_LOCK-1）
        try? Data("{\"displayID\":1,\"width\":1920,\"height\":1080}".utf8).write(to: URL(fileURLWithPath: baselinePath))
        ctrl.simulatedOnlinePhysicalDisplayCount = 0
        let zeroPhysRestore = await ctrl.returnToStandby(triggerLockAndSleepIfEnabled: false)
        expect(!zeroPhysRestore.restoredResolution, "0 物理屏且存在物理基线文件时，returnToStandby 必须如实返回 restoredResolution=false")
        expect(fm.fileExists(atPath: baselinePath), "0 物理屏未完成物理还原时，严禁删除 remote-restore-state.json（GREEN_LOCK-1）")
        ctrl.simulatedOnlinePhysicalDisplayCount = 1

        // 4.5 孤儿解锁看门狗：解锁成功但 180ms 内未收到 wake -> 自动释放两项电源断言并按开关锁屏
        ctrl.simulatedScreenLocked = true
        ctrl.simulatedUnlockExecutor = { _ in true }
        let chal1 = ctrl.issueUnlockChallenge()
        let cipher1 = encryptUnlockPasswordForTest(password: "Watchdog#1", token: token, challengeId: chal1.challengeId, nonceBase64: chal1.nonceBase64)!
        let unlock1 = await ctrl.performEncryptedUnlock(challengeId: chal1.challengeId, ciphertextBase64: cipher1, token: token)
        expectEqual(unlock1.status, 200, "孤儿看门狗测试：首次加密解锁应返回 200")
        expect(ctrl.isHoldingDisplayPowerAssertions, "解锁成功后应先持有 PreventDisplaySleep + UserIsActive 断言")

        // 等待看门狗到期（180ms + 缓冲）
        try? await Task.sleep(nanoseconds: 320_000_000)
        expect(!ctrl.isHoldingDisplayPowerAssertions, "孤儿解锁超时未收到 wake 后，看门狗必须自动释放两项电源断言")
        let locksAfterWatchdog = lockCounterLock.withLock { lockTriggerCount }
        expectEqual(locksAfterWatchdog, 1, "孤儿解锁超时后应按 lockAndSleepOnDisconnect=true 自动安全锁屏")

        // 4.6 解锁后在看门狗到期前立即 wakeSession -> 看门狗被取消，不释放断言也不锁屏
        ctrl.simulatedScreenLocked = true
        let chal2 = ctrl.issueUnlockChallenge()
        let cipher2 = encryptUnlockPasswordForTest(password: "Watchdog#2", token: token, challengeId: chal2.challengeId, nonceBase64: chal2.nonceBase64)!
        let unlock2 = await ctrl.performEncryptedUnlock(challengeId: chal2.challengeId, ciphertextBase64: cipher2, token: token)
        expectEqual(unlock2.status, 200, "二次加密解锁应返回 200")
        let wakeAfterUnlock = await ctrl.wakeSession(CompanionWakeRequest(preset: "landscape_1152"))
        expectEqual(wakeAfterUnlock.status, 200, "解锁后立即 wakeSession 应返回 200")
        try? await Task.sleep(nanoseconds: 260_000_000)
        expect(mgr.isRunning && ctrl.isHoldingDisplayPowerAssertions, "收到 wakeSession 取消看门狗后，Sunshine 与电源断言必须继续保持活跃")
        let locksStillOne = lockCounterLock.withLock { lockTriggerCount }
        expectEqual(locksStillOne, 1, "看门狗被 wakeSession 取消后绝不可误锁屏")

        // 4.7 宽限期满无重连：POST /api/session/disconnect(graceSeconds=0.15) 到期自动停 Sunshine 并触发锁屏
        let discFinalResp = httpRequestSync(
            url: reqURL("/api/session/disconnect"),
            method: "POST",
            token: token,
            body: Data("{\"stopRemote\":true,\"graceSeconds\":0.15}".utf8)
        )
        expectEqual(discFinalResp.status, 200, "最终带 graceSeconds 的断开应返回 200")
        try? await Task.sleep(nanoseconds: 420_000_000)
        expect(!mgr.isRunning, "宽限期满无重连后应自动停 Sunshine 回归零紫点待命")
        let locksFinal = lockCounterLock.withLock { lockTriggerCount }
        expectEqual(locksFinal, 2, "宽限期满归位后应触发自动锁屏")

        // 额外验证 graceSeconds 上限钳制（999 -> 120）
        let clampResp = httpRequestSync(
            url: reqURL("/api/session/disconnect"),
            method: "POST",
            token: token,
            body: Data("{\"stopRemote\":false,\"graceSeconds\":999}".utf8)
        )
        expectEqual(clampResp.status, 200, "超大 graceSeconds 应被安全钳制而非报错")
        if let dict = try? JSONSerialization.jsonObject(with: clampResp.data) as? [String: Any] {
            expectEqual(dict["graceSeconds"] as? Double, 120.0, "graceSeconds 必须安全钳制在上限 120 秒")
        }

        _ = await ctrl.shutdownAndRestore(reason: .hostShutdown)
        sem4.signal()
    }
    _ = sem4.wait(timeout: .now() + 8.0)
}

func testAudioSyncControlPlanB() {
    let fm = FileManager.default
    let tmpDir = fm.temporaryDirectory.appendingPathComponent("screenclip-audio-planb-\(UUID().uuidString)", isDirectory: true)
    try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpDir) }

    let readyBin = tmpDir.appendingPathComponent("mock-sunshine-audio.sh")
    let readyScript = """
    #!/bin/sh
    echo "Info: Starting main loop"
    trap 'exit 0' TERM INT
    while true; do sleep 0.1; done
    """
    try? Data(readyScript.utf8).write(to: readyBin)
    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readyBin.path)

    let confDir = tmpDir.appendingPathComponent("conf", isDirectory: true)
    let mgr = SunshineManager(executablePath: readyBin.path, configDirectoryURL: confDir)

    // 1) 默认关闭（静音办公模式）：sunshine.conf 显式写入 stream_audio = disabled
    expectEqual(mgr.streamAudioEnabled, false, "SunshineManager 默认必须关闭音频推流（静音办公模式）")
    if let confURL = try? mgr.prepareIsolatedConfiguration(),
       let content = try? String(contentsOf: confURL, encoding: .utf8) {
        expect(content.contains("stream_audio = disabled"), "默认隔离 sunshine.conf 必须包含 stream_audio = disabled")
        expect(!content.contains("stream_audio = enabled"), "默认隔离 sunshine.conf 不应包含 stream_audio = enabled")
    } else {
        expect(false, "prepareIsolatedConfiguration 默认写入应成功")
    }

    // 2) 开启音频推流后：sunshine.conf 显式写入 stream_audio = enabled
    mgr.setStreamAudioEnabled(true)
    expectEqual(mgr.streamAudioEnabled, true, "setStreamAudioEnabled(true) 后属性必须同步为 true")
    if let confURL = try? mgr.prepareIsolatedConfiguration(),
       let content = try? String(contentsOf: confURL, encoding: .utf8) {
        expect(content.contains("stream_audio = enabled"), "开启音频后 sunshine.conf 必须包含 stream_audio = enabled")
        expect(!content.contains("stream_audio = disabled"), "开启音频后 sunshine.conf 不应残留 stream_audio = disabled")
    } else {
        expect(false, "开启音频后 prepareIsolatedConfiguration 应成功")
    }
    mgr.setStreamAudioEnabled(false)

    // 3) HTTP 闭环验证：POST /api/audio 鉴权、待命切换、wakeSession 同步、热保活变更重启与 GET /api/status 透传
    let ctrl = OfficeCompanionController(
        sunshineManager: mgr,
        hostName: "AudioPlanB-Mac",
        hardwareActionsEnabled: false
    )
    let token = "AUDP8821"
    let port: UInt16 = 19473
    let logFile = tmpDir.appendingPathComponent("audio-companion.log")
    let server = OfficeCompanionServer(port: port, token: token, controller: ctrl, logFileURL: logFile)
    _ = try? server.start()
    defer { server.stop() }
    usleep(120_000)

    let reqURL: (String) -> URL = { path in
        URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    let sem = DispatchSemaphore(value: 0)
    Task {
        _ = await ctrl.prepareSession(enableSunshine: false, standbyModeEnabled: true, preventSystemSleepInStandby: false)

        // 3.1 无 Token 调用 POST /api/audio 必须返回 401
        let unauthAudio = httpRequestSync(
            url: reqURL("/api/audio"),
            method: "POST",
            token: nil,
            body: Data("{\"streamAudio\":true}".utf8)
        )
        expectEqual(unauthAudio.status, 401, "未带 X-SC-Token 调用 POST /api/audio 必须返回 401")

        // 3.2 待命空闲态切换 POST /api/audio(true) 返回 200 且无需重启 Sunshine
        let standbyOn = httpRequestSync(
            url: reqURL("/api/audio"),
            method: "POST",
            token: token,
            body: Data("{\"streamAudio\":true}".utf8)
        )
        expectEqual(standbyOn.status, 200, "待命态 POST /api/audio 应返回 200")
        if let dict = try? JSONSerialization.jsonObject(with: standbyOn.data) as? [String: Any] {
            expectEqual(dict["streamAudioEnabled"] as? Bool, true, "待命态切换后 streamAudioEnabled 应为 true")
            expectEqual(dict["sunshineRestarted"] as? Bool, false, "待命态未运行 Sunshine 时 sunshineRestarted 应为 false")
        }

        // GET /api/status 必须透传 streamAudioEnabled == true
        let statusAfterStandbyOn = httpRequestSync(url: reqURL("/api/status"), method: "GET", token: token)
        expectEqual(statusAfterStandbyOn.status, 200, "GET /api/status 应返回 200")
        if let decoded = try? JSONDecoder().decode(CompanionStatusResponse.self, from: statusAfterStandbyOn.data) {
            expectEqual(decoded.streamAudioEnabled, true, "GET /api/status 必须上报 streamAudioEnabled == true")
        } else {
            expect(false, "GET /api/status 应能正常解码 CompanionStatusResponse")
        }

        // 3.3 wakeSession 携带 streamAudio: false 启动 Sunshine -> 配置写 disabled 且 status 返回 false
        let wakeOff = await ctrl.wakeSession(CompanionWakeRequest(preset: "landscape_1152", streamAudio: false))
        expectEqual(wakeOff.status, 200, "wakeSession(streamAudio: false) 应返回 200")
        expectEqual(wakeOff.body["streamAudioEnabled"] as? Bool, false, "wakeSession(streamAudio: false) 返回体应为 false")
        if let content = try? String(contentsOf: mgr.configFileURL, encoding: .utf8) {
            expect(content.contains("stream_audio = disabled"), "wakeSession(streamAudio: false) 启动时 sunshine.conf 必须为 disabled")
        }

        // 3.4 推流运行中调用 POST /api/audio(true) -> 重启 Sunshine 并写入 stream_audio = enabled
        let liveOn = httpRequestSync(
            url: reqURL("/api/audio"),
            method: "POST",
            token: token,
            body: Data("{\"streamAudio\":true}".utf8)
        )
        expectEqual(liveOn.status, 200, "运行中 POST /api/audio(true) 应返回 200")
        if let dict = try? JSONSerialization.jsonObject(with: liveOn.data) as? [String: Any] {
            expectEqual(dict["streamAudioEnabled"] as? Bool, true, "运行中开启后 streamAudioEnabled 应为 true")
            expectEqual(dict["sunshineRestarted"] as? Bool, true, "运行中变更音频开关必须重启 Sunshine")
        }
        if let content = try? String(contentsOf: mgr.configFileURL, encoding: .utf8) {
            expect(content.contains("stream_audio = enabled"), "运行中开启后 sunshine.conf 必须刷新为 enabled")
        }

        // 3.5 无变化重复 POST /api/audio(true) -> 不触发无谓重启
        let liveNoop = httpRequestSync(
            url: reqURL("/api/audio"),
            method: "POST",
            token: token,
            body: Data("{\"streamAudio\":true}".utf8)
        )
        expectEqual(liveNoop.status, 200, "重复设置相同音频开关应返回 200")
        if let dict = try? JSONSerialization.jsonObject(with: liveNoop.data) as? [String: Any] {
            expectEqual(dict["sunshineRestarted"] as? Bool, false, "开关未变化时绝不可无谓重启 Sunshine")
        }

        // 3.6 热保活已运行态：再次 wakeSession(streamAudio: false) -> 刷新配置并重启 Sunshine 回到 disabled
        let wakeHotOff = await ctrl.wakeSession(CompanionWakeRequest(preset: "landscape_1152", streamAudio: false))
        expectEqual(wakeHotOff.status, 200, "热保活重连携带 streamAudio: false 应返回 200")
        expectEqual(wakeHotOff.body["streamAudioEnabled"] as? Bool, false, "热保活重连切回静音后 streamAudioEnabled 应为 false")
        if let content = try? String(contentsOf: mgr.configFileURL, encoding: .utf8) {
            expect(content.contains("stream_audio = disabled"), "热保活重连切回静音后 sunshine.conf 必须为 disabled")
        }

        // GET /api/status 再次核对 streamAudioEnabled == false
        let statusFinal = httpRequestSync(url: reqURL("/api/status"), method: "GET", token: token)
        if let decoded = try? JSONDecoder().decode(CompanionStatusResponse.self, from: statusFinal.data) {
            expectEqual(decoded.streamAudioEnabled, false, "最终 GET /api/status 必须上报 streamAudioEnabled == false")
        }

        // 3.7 代次守卫（Bug 3）：过期 expectedGeneration 调用 applyAudioSync 必须返回 409 且不修改 streamAudioEnabled
        let staleGen = ctrl.currentSessionGeneration() &+ 777
        let staleAudioRes = await ctrl.applyAudioSync(enabled: true, expectedGeneration: staleGen)
        expectEqual(staleAudioRes.status, 409, "过期代次调用 applyAudioSync 必须返回 HTTP 409")
        expectEqual(staleAudioRes.body["error"] as? String, "stale_session", "过期代次错误码应为 stale_session")
        expectEqual(staleAudioRes.body["sunshineRestarted"] as? Bool, false, "过期代次拒绝时不可重启 Sunshine")
        expectEqual(mgr.streamAudioEnabled, false, "过期代次被拒后绝不可篡改 streamAudioEnabled")

        _ = await ctrl.shutdownAndRestore(reason: .hostShutdown)

        // 3.8 重启失败回滚与残余进程清理（Bug 1）：
        // 当配置为 stream_audio = enabled 且存在阻断标记文件时，Mock Sunshine 故意不打印 Starting main loop 模拟重启卡死未就绪
        let blockFlagFile = tmpDir.appendingPathComponent("block-audio-ready.flag")
        try? Data("1".utf8).write(to: blockFlagFile)
        let flakyBin = tmpDir.appendingPathComponent("mock-sunshine-audio-flaky.sh")
        let flakyScript = """
        #!/bin/sh
        CONF_PATH="$2"
        if grep -q "stream_audio = enabled" "$CONF_PATH" 2>/dev/null && [ -f "\(blockFlagFile.path)" ]; then
          echo "Error: No screen capture permission"
        else
          echo "Info: Starting main loop"
        fi
        trap 'exit 0' TERM INT
        while true; do sleep 0.1; done
        """
        try? Data(flakyScript.utf8).write(to: flakyBin)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: flakyBin.path)

        let failMgr = SunshineManager(executablePath: flakyBin.path, configDirectoryURL: tmpDir.appendingPathComponent("conf-fail", isDirectory: true))
        let failCtrl = OfficeCompanionController(sunshineManager: failMgr, hostName: "AudioFail-Mac", hardwareActionsEnabled: false)
        failCtrl.audioRestartTimeoutSeconds = 0.35
        _ = await failCtrl.prepareSession(enableSunshine: false, standbyModeEnabled: true, preventSystemSleepInStandby: false)

        let wakeInit = await failCtrl.wakeSession(CompanionWakeRequest(preset: "landscape_1152", streamAudio: false))
        expectEqual(wakeInit.status, 200, "初始静音模式启动 flaky Sunshine 应成功")
        expect(failMgr.isRunning && !failMgr.streamAudioEnabled, "初始状态应为运行中且 streamAudioEnabled == false")

        // 触发切到 enabled -> 重启未就绪返回 503 -> 必须回滚为 false 且停掉未就绪残余进程
        let failSwitch = await failCtrl.applyAudioSync(enabled: true)
        expectEqual(failSwitch.status, 503, "音频切换重启未就绪时 applyAudioSync 必须返回 HTTP 503")
        expectEqual(failSwitch.body["error"] as? String, "sunshine_not_ready", "503 错误码必须为 sunshine_not_ready")
        expectEqual(failSwitch.body["streamAudioEnabled"] as? Bool, false, "503 响应必须回传回滚后的旧值 false")
        expectEqual(failMgr.streamAudioEnabled, false, "重启失败后 SunshineManager.streamAudioEnabled 必须精确回滚至 false")
        expect(!failMgr.isRunning, "重启未就绪失败后必须主动 stop() 清理残余进程，防残留紫点")

        // 故障解除后先拉起再重试 applyAudioSync(enabled: true)：因前面已回滚为 false，本次必须识别 changed == true 真正触发重启并生效
        try? fm.removeItem(at: blockFlagFile)
        let wakeRetry = await failCtrl.wakeSession(CompanionWakeRequest(preset: "landscape_1152", streamAudio: false))
        expectEqual(wakeRetry.status, 200, "故障解除后重新 wakeSession 应成功")
        let retrySwitch = await failCtrl.applyAudioSync(enabled: true)
        expectEqual(retrySwitch.status, 200, "故障解除后重试 applyAudioSync(enabled: true) 应返回 200")
        expectEqual(retrySwitch.body["sunshineRestarted"] as? Bool, true, "因为失败已回滚，二次重试必须触发真实重启而非误判无变化")
        expectEqual(failMgr.streamAudioEnabled, true, "二次重试成功后 streamAudioEnabled 必须更新为 true")
        if let content = try? String(contentsOf: failMgr.configFileURL, encoding: .utf8) {
            expect(content.contains("stream_audio = enabled"), "二次重试成功后 sunshine.conf 必须包含 stream_audio = enabled")
        }

        _ = await failCtrl.shutdownAndRestore(reason: .hostShutdown)
        sem.signal()
    }
    _ = sem.wait(timeout: .now() + 8.0)
}

func testStreamingSpeechTextTrackerAndLongVoice() {
    // 1) 核验 3 分钟（180s）长语音会话时长上限
    expectEqual(PCM16AudioHelper.maxSessionDurationSeconds, 180.0, "长语音会话上限必须提升至 180.0 秒（3 分钟）")

    // 虚拟屏幕模拟器：按 (deleteCount, appendText) 真实模拟 Backspace + 键入效果
    func applyEditToScreen(_ screen: inout String, edit: (deleteCount: Int, appendText: String)) {
        if edit.deleteCount > 0 {
            let keep = max(0, screen.count - edit.deleteCount)
            screen = String(screen.prefix(keep))
        }
        screen += edit.appendText
    }

    // 2) 正常逐字增长：deleteCount 恒为 0，只发新增字
    var tracker = StreamingSpeechTextTracker()
    var screen = ""
    let f1 = tracker.applyPartial(text: "今天", firstSegmentTimestamp: 0.2)
    let e1 = tracker.computeIncrementalEdit(targetFullText: f1)
    applyEditToScreen(&screen, edit: e1)
    expectEqual(e1.deleteCount, 0, "首段增长 deleteCount 应为 0")
    expectEqual(e1.appendText, "今天", "首段应只发送增量「今天」")

    let f2 = tracker.applyPartial(text: "今天天气", firstSegmentTimestamp: 0.2)
    let e2 = tracker.computeIncrementalEdit(targetFullText: f2)
    applyEditToScreen(&screen, edit: e2)
    expectEqual(e2.deleteCount, 0, "继续增长 deleteCount 应为 0")
    expectEqual(e2.appendText, "天气", "第二次增长应只发送增量「天气」")

    let f3 = tracker.applyPartial(text: "今天天气真不错", firstSegmentTimestamp: 0.2)
    let e3 = tracker.computeIncrementalEdit(targetFullText: f3)
    applyEditToScreen(&screen, edit: e3)
    expectEqual(e3.deleteCount, 0, "第三次增长 deleteCount 应为 0")
    expectEqual(e3.appendText, "真不错", "第三次增长应只发送增量「真不错」")
    expectEqual(screen, "今天天气真不错", "虚拟屏幕内容必须与完整识别文本完全一致")

    // 3) 句尾同音字微调：「我去超」->「我去炒菜」应仅退格 1 字并补「炒菜」
    var homophoneTracker = StreamingSpeechTextTracker()
    var homophoneScreen = ""
    let h1 = homophoneTracker.applyPartial(text: "我去超", firstSegmentTimestamp: 0.4)
    let he1 = homophoneTracker.computeIncrementalEdit(targetFullText: h1)
    applyEditToScreen(&homophoneScreen, edit: he1)
    expectEqual(homophoneScreen, "我去超", "同音字微调前屏幕应为「我去超」")

    let h2 = homophoneTracker.applyPartial(text: "我去炒菜", firstSegmentTimestamp: 0.4)
    let he2 = homophoneTracker.computeIncrementalEdit(targetFullText: h2)
    applyEditToScreen(&homophoneScreen, edit: he2)
    expectEqual(he2.deleteCount, 1, "同音字「超」->「炒菜」应精确退格 1 字")
    expectEqual(he2.appendText, "炒菜", "同音字微调应精确补入「炒菜」")
    expectEqual(homophoneScreen, "我去炒菜", "微调后屏幕应精准变为「我去炒菜」且零重复")
    expectEqual(homophoneTracker.committedPrefix, "", "正常句尾同音字微调绝不应误判为停顿重置")

    // 4a) Apple 停顿重置（时间戳倒退/归零）：自动归档前半段，绝不丢前文、绝不回删
    var resetTS = StreamingSpeechTextTracker()
    var screenTS = ""
    let r1 = resetTS.applyPartial(text: "第一段话先说到这里", firstSegmentTimestamp: 1.5)
    applyEditToScreen(&screenTS, edit: resetTS.computeIncrementalEdit(targetFullText: r1))
    let r2 = resetTS.applyPartial(text: "第二段继续说", firstSegmentTimestamp: 0.1)
    let re2 = resetTS.computeIncrementalEdit(targetFullText: r2)
    applyEditToScreen(&screenTS, edit: re2)
    expectEqual(resetTS.committedPrefix, "第一段话先说到这里", "时间戳归零/倒退必须归档前半段进 committedPrefix")
    expectEqual(re2.deleteCount, 0, "停顿重置归档后严禁回删已上屏前段")
    expectEqual(re2.appendText, "第二段继续说", "停顿重置后应无缝增量追加新段")
    expectEqual(screenTS, "第一段话先说到这里第二段继续说", "停顿重置后完整屏幕文本绝不丢前半段")

    // 4b) Apple 停顿重置（时间戳正向跳跃 >1.5s 且失去前 3 字前缀）
    var jumpTS = StreamingSpeechTextTracker()
    var screenJump = ""
    let j1 = jumpTS.applyPartial(text: "我想去吃火锅", firstSegmentTimestamp: 0.5)
    applyEditToScreen(&screenJump, edit: jumpTS.computeIncrementalEdit(targetFullText: j1))
    let j2 = jumpTS.applyPartial(text: "明天再开会", firstSegmentTimestamp: 3.2)
    let je2 = jumpTS.computeIncrementalEdit(targetFullText: j2)
    applyEditToScreen(&screenJump, edit: je2)
    expectEqual(jumpTS.committedPrefix, "我想去吃火锅", "时间戳跳跃 >1.5s 且失去前缀时必须自动归档前段")
    expectEqual(je2.deleteCount, 0, "时间戳跳跃重置时绝不回删前段")
    expectEqual(screenJump, "我想去吃火锅明天再开会", "跳跃重置后两段文本应完整保留")

    // 4c) 无时间戳启发式停顿重置（旧段 >=4 字、新段骤短且不共享前 3 字）
    var noTSTracker = StreamingSpeechTextTracker()
    var screenNoTS = ""
    let n1 = noTSTracker.applyPartial(text: "这是一段比较长的中文内容", firstSegmentTimestamp: nil)
    applyEditToScreen(&screenNoTS, edit: noTSTracker.computeIncrementalEdit(targetFullText: n1))
    let n2 = noTSTracker.applyPartial(text: "后面", firstSegmentTimestamp: nil)
    let ne2 = noTSTracker.computeIncrementalEdit(targetFullText: n2)
    applyEditToScreen(&screenNoTS, edit: ne2)
    expectEqual(noTSTracker.committedPrefix, "这是一段比较长的中文内容", "无时间戳文本骤短无前缀时必须归档前段防丢前文")
    expectEqual(ne2.deleteCount, 0, "无时间戳重置归档后绝不回删前段")
    expectEqual(screenNoTS, "这是一段比较长的中文内容后面", "无时间戳重置后应保留完整前后文")

    // 5) 极端异常抖动超过 16 字防误删底线
    var guardTracker = StreamingSpeechTextTracker()
    var screenGuard = ""
    let longOld = "一二三四五六七八九十甲乙丙丁戊己庚辛壬癸" // 20 字
    let g1 = guardTracker.applyPartial(text: longOld, firstSegmentTimestamp: 1.0)
    applyEditToScreen(&screenGuard, edit: guardTracker.computeIncrementalEdit(targetFullText: g1))
    // 故意构造需要回删 20 字（>16）的极端目标文本
    let extremeEdit = guardTracker.computeIncrementalEdit(targetFullText: "完全不同的二十个字换掉前面全部的句子呀")
    expectEqual(extremeEdit.deleteCount, 0, "极端异常需删超过 16 字时必须安全降级 deleteCount=0 防止狂删正文")
    applyEditToScreen(&screenGuard, edit: extremeEdit)
    expectEqual(screenGuard, guardTracker.injectedOnScreen, "降级后 injectedOnScreen 必须与实际屏幕状态严格保持同步")

    // 6) 滚动接力 commitCurrentSegmentForRollover() 多段无缝拼接 + 结束收敛零重复打字
    var rollTracker = StreamingSpeechTextTracker()
    var rollScreen = ""
    let s1 = rollTracker.applyPartial(text: "第一段语音内容，", firstSegmentTimestamp: 0.3)
    applyEditToScreen(&rollScreen, edit: rollTracker.computeIncrementalEdit(targetFullText: s1))
    rollTracker.commitCurrentSegmentForRollover()
    expectEqual(rollTracker.committedPrefix, "第一段语音内容，", "滚动切段后前段必须锁定在 committedPrefix")
    expectEqual(rollTracker.currentSegment, "", "滚动切段后 currentSegment 应清空")
    expect(rollTracker.lastFirstSegmentTimestamp == nil, "滚动切段后时间戳应复位")

    let s2 = rollTracker.applyPartial(text: "第二段无缝接力", firstSegmentTimestamp: 0.1)
    let se2 = rollTracker.computeIncrementalEdit(targetFullText: s2)
    applyEditToScreen(&rollScreen, edit: se2)
    expectEqual(se2.deleteCount, 0, "滚动接力新段绝不回删已锁定前段")
    expectEqual(se2.appendText, "第二段无缝接力", "滚动接力应只追加新段")

    // 结束收敛：若引擎补了一个句号，只补 1 个句号；再次收敛零重复输出
    let sFinal = rollTracker.applyPartial(text: "第二段无缝接力。", firstSegmentTimestamp: 0.1)
    let finalEdit = rollTracker.computeIncrementalEdit(targetFullText: sFinal)
    applyEditToScreen(&rollScreen, edit: finalEdit)
    expectEqual(finalEdit.deleteCount, 0, "最终补句号不应退格")
    expectEqual(finalEdit.appendText, "。", "最终收敛应只补差量句号")
    expectEqual(rollScreen, "第一段语音内容，第二段无缝接力。", "多段滚动接力收敛后屏幕文本必须完整无重复")

    let repeatEndEdit = rollTracker.computeIncrementalEdit(targetFullText: rollTracker.fullText)
    expectEqual(repeatEndEdit.deleteCount, 0, "已完全上屏后重复结算 deleteCount 必须为 0")
    expectEqual(repeatEndEdit.appendText, "", "已完全上屏后重复结算 appendText 必须为空，严禁重复打字")

    // 7) N2（可靠同起点时间戳防误归档）：prevTS > 0 && newTS > 0 && |newTS - prevTS| <= 0.05 时，同音词改短绝不误归档成重复字
    var sameStartTracker = StreamingSpeechTextTracker()
    var sameStartScreen = ""
    let ss1 = sameStartTracker.applyPartial(text: "一二三四五六", firstSegmentTimestamp: 0.50)
    applyEditToScreen(&sameStartScreen, edit: sameStartTracker.computeIncrementalEdit(targetFullText: ss1))
    let ss2 = sameStartTracker.applyPartial(text: "甲乙", firstSegmentTimestamp: 0.52)
    let sse2 = sameStartTracker.computeIncrementalEdit(targetFullText: ss2)
    applyEditToScreen(&sameStartScreen, edit: sse2)
    expectEqual(sameStartTracker.committedPrefix, "", "可靠同起点时间戳下同音词改短绝不可误归档进 committedPrefix")
    expectEqual(sameStartTracker.currentSegment, "甲乙", "同起点修订应更新当前段而非拼接重复旧字")
    expectEqual(sameStartScreen, "甲乙", "同起点修订后屏幕应精准变为「甲乙」且无重复前缀")

    // 8) B3（16 字降级保护后最终 outcome 严格对齐 injectedOnScreen，按 charCount 撤回绝不删穿输入框老文字）
    var b3Tracker = StreamingSpeechTextTracker()
    let existingOldPrefix = "已有老文字："
    var editorBox = existingOldPrefix
    let b3Init = b3Tracker.applyPartial(text: "一二三四五六七八九十甲乙丙丁戊己庚辛壬癸", firstSegmentTimestamp: 0.3)
    applyEditToScreen(&editorBox, edit: b3Tracker.computeIncrementalEdit(targetFullText: b3Init))
    // 构造 24 字完全不同文本触发 16 字防误删保护，故意造成 fullText 与 injectedOnScreen 长度差异
    let b3Mutated = b3Tracker.applyPartial(text: "全新二十四个完全不同的中文字符用来验证撤回不删穿", firstSegmentTimestamp: 0.3)
    let b3Edit = b3Tracker.computeIncrementalEdit(targetFullText: b3Mutated)
    expectEqual(b3Edit.deleteCount, 0, "B3 场景下超 16 字抖动应触发安全降级不狂删")
    applyEditToScreen(&editorBox, edit: b3Edit)
    let b3Outcome = b3Tracker.resolveFinalOutcome(hasStreamingInjector: true)
    expect(b3Outcome.ok && b3Outcome.alreadyInjected, "B3 启用流式注入且屏幕已写入时应返回 ok=true, alreadyInjected=true")
    expectEqual(b3Outcome.text, b3Tracker.injectedOnScreen, "B3 最终 outcome.text 必须严格等于真实上屏文本 injectedOnScreen")
    expectEqual(b3Outcome.charCount, b3Tracker.injectedOnScreen.count, "B3 最终 charCount 必须与真实上屏字数完全一致")
    // 模拟 iOS 6 秒撤回胶囊按 outcome.charCount 退格，验证输入框前置老文字零受损
    let afterUndo = String(editorBox.prefix(max(0, editorBox.count - b3Outcome.charCount)))
    expectEqual(afterUndo, existingOldPrefix, "按 outcome.charCount 撤回后必须精确还原至老文字，绝不删穿 1 个老字符")

    // 未实际注入上屏但 tracker 有文本时，resolveFinalOutcome 应回退 fullText 且 alreadyInjected=false
    var uninjectedTracker = StreamingSpeechTextTracker()
    _ = uninjectedTracker.applyPartial(text: "未上屏兜底文本", firstSegmentTimestamp: 0.2)
    let uninjectedOutcome = uninjectedTracker.resolveFinalOutcome(hasStreamingInjector: true)
    expect(uninjectedOutcome.ok && !uninjectedOutcome.alreadyInjected && uninjectedOutcome.text == "未上屏兜底文本", "屏幕未实写时应回退 fullText 且 alreadyInjected=false")

    // 9) B1（结束冲刷跨 45s / 180s 边界绝不触发滚动切段或重入 endSession）
    var b1Policy = SpeechLifecycleRolloverPolicy()
    let d44 = b1Policy.noteAudioDuration(44.9, allowLifecycleTransition: true, hasAudioEnded: false)
    expectEqual(d44, .none, "44.9s 尚未到达 45s 切段阈值")
    let flushAcross45 = b1Policy.noteAudioDuration(0.3, allowLifecycleTransition: false, hasAudioEnded: true)
    expectEqual(flushAcross45, .none, "B1：结束冲刷尾包跨过 45.0s 边界绝不可触发 rollover 扔掉尾包")

    var b1Policy180 = SpeechLifecycleRolloverPolicy()
    _ = b1Policy180.noteAudioDuration(44.0, allowLifecycleTransition: true, hasAudioEnded: false)
    b1Policy180.markRolloverStarted()
    _ = b1Policy180.noteAudioDuration(44.0, allowLifecycleTransition: true, hasAudioEnded: false)
    b1Policy180.markRolloverStarted()
    _ = b1Policy180.noteAudioDuration(44.0, allowLifecycleTransition: true, hasAudioEnded: false)
    b1Policy180.markRolloverStarted()
    _ = b1Policy180.noteAudioDuration(47.9, allowLifecycleTransition: false, hasAudioEnded: false)
    let flushAcross180 = b1Policy180.noteAudioDuration(0.3, allowLifecycleTransition: false, hasAudioEnded: true)
    expectEqual(flushAcross180, .none, "B1：结束冲刷尾包跨过 180.0s 边界绝不可重入 endSession")

    // 正常录音态跨 45s 正常返回 .rollover，跨 180s 正常返回 .endSession
    var normalPolicy = SpeechLifecycleRolloverPolicy()
    expectEqual(normalPolicy.noteAudioDuration(45.1, allowLifecycleTransition: true, hasAudioEnded: false), .rollover, "正常录音满 45s 应触发 rollover")
    normalPolicy.markRolloverStarted()
    expectEqual(normalPolicy.noteAudioDuration(135.0, allowLifecycleTransition: true, hasAudioEnded: false), .endSession, "正常录音累计满 180s 应触发 endSession")

    // 10) B2（正常停顿 >8 次不提前截断 + 连续快错 3 次止损熔断 + 150ms 错误退避 + 正常出字清零快错）
    var b2NormalPolicy = SpeechLifecycleRolloverPolicy()
    for step in 1...12 {
        _ = b2NormalPolicy.noteAudioDuration(3.0, allowLifecycleTransition: true, hasAudioEnded: false)
        b2NormalPolicy.noteTextProducedInCurrentSegment()
        let dir = b2NormalPolicy.decideOnTaskEvent(isFinal: true, hasError: false, hasAudioEnded: false)
        expectEqual(dir, .rolloverImmediate, "B2：3 分钟长语音第 \(step) 次正常停顿（>8 次，<=24 次）必须无缝接力，绝不提前截断")
        b2NormalPolicy.markRolloverStarted()
    }
    expectEqual(b2NormalPolicy.rolloverCount, 12, "应顺利完成 12 次正常停顿滚动接力")

    var b2FastErrPolicy = SpeechLifecycleRolloverPolicy()
    _ = b2FastErrPolicy.noteAudioDuration(0.2, allowLifecycleTransition: true, hasAudioEnded: false)
    expectEqual(b2FastErrPolicy.decideOnTaskEvent(isFinal: false, hasError: true, hasAudioEnded: false), .rolloverAfterBackoff(0.15), "B2：第 1 次快速错误应 150ms 退避接力")
    b2FastErrPolicy.markRolloverStarted()

    _ = b2FastErrPolicy.noteAudioDuration(0.2, allowLifecycleTransition: true, hasAudioEnded: false)
    expectEqual(b2FastErrPolicy.decideOnTaskEvent(isFinal: false, hasError: true, hasAudioEnded: false), .rolloverAfterBackoff(0.15), "B2：第 2 次快速错误应 150ms 退避接力")
    b2FastErrPolicy.markRolloverStarted()

    _ = b2FastErrPolicy.noteAudioDuration(0.2, allowLifecycleTransition: true, hasAudioEnded: false)
    expectEqual(b2FastErrPolicy.decideOnTaskEvent(isFinal: false, hasError: true, hasAudioEnded: false), .finalize, "B2：连续 3 次快速失败（<0.8s 且无出字）必须立即止损熔断返回 .finalize")

    // 2 次快错后若新段产出文本或存活 >= 1.0s，必须清零连续快错计数
    var b2RecoverPolicy = SpeechLifecycleRolloverPolicy()
    _ = b2RecoverPolicy.noteAudioDuration(0.2, allowLifecycleTransition: true, hasAudioEnded: false)
    _ = b2RecoverPolicy.decideOnTaskEvent(isFinal: false, hasError: true, hasAudioEnded: false)
    b2RecoverPolicy.markRolloverStarted()
    _ = b2RecoverPolicy.noteAudioDuration(0.2, allowLifecycleTransition: true, hasAudioEnded: false)
    _ = b2RecoverPolicy.decideOnTaskEvent(isFinal: false, hasError: true, hasAudioEnded: false)
    b2RecoverPolicy.markRolloverStarted()
    expectEqual(b2RecoverPolicy.consecutiveFastErrorCount, 2, "前 2 次快错后计数应为 2")
    b2RecoverPolicy.noteTextProducedInCurrentSegment()
    expectEqual(b2RecoverPolicy.consecutiveFastErrorCount, 0, "新段正常出字后必须清零连续快错计数")
    _ = b2RecoverPolicy.noteAudioDuration(0.3, allowLifecycleTransition: true, hasAudioEnded: false)
    expectEqual(b2RecoverPolicy.decideOnTaskEvent(isFinal: false, hasError: true, hasAudioEnded: false), .rolloverAfterBackoff(0.15), "有出字段遇错应继续 150ms 退避接力而不误熔断")
}

func testIdleAutoDisconnectFallbackWatchdog() {
    let fm = FileManager.default
    let tmpDir = fm.temporaryDirectory.appendingPathComponent("screenclip-idle-watchdog-\(UUID().uuidString)", isDirectory: true)
    try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpDir) }

    // 核验语音活跃状态属性在空闲时安全返回 false（绝不阻塞）
    expectEqual(LocalSpeechRecognizer().isSessionActive, false, "未开始录音时 isSessionActive 必须为 false")

    let readyBin = tmpDir.appendingPathComponent("mock-sunshine-idle.sh")
    let readyScript = """
    #!/bin/sh
    echo "Info: Starting main loop"
    trap 'exit 0' TERM INT
    while true; do sleep 0.1; done
    """
    try? Data(readyScript.utf8).write(to: readyBin)
    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readyBin.path)

    let mgr = SunshineManager(executablePath: readyBin.path, configDirectoryURL: tmpDir.appendingPathComponent("conf", isDirectory: true))
    let ctrl = OfficeCompanionController(
        sunshineManager: mgr,
        hostName: "IdleGuard-Mac",
        hardwareActionsEnabled: false
    )
    // 加速缩放参数：1 分钟映射 0.08s + grace 0.12s = 0.20s 阈值，每 30ms 巡检一次
    ctrl.idleTimeoutUnitSeconds = 0.08
    ctrl.idleFallbackGraceSeconds = 0.12
    ctrl.idleWatchdogPollNanoseconds = 30_000_000
    ctrl.postRestoreLockDelayNanoseconds = 50_000_000

    let stateCounterLock = NSLock()
    var simulatedHIDIdle: TimeInterval = 999.0
    var idleTriggeredCount = 0
    var lockExecutedCount = 0

    ctrl.hidIdleSecondsProvider = {
        stateCounterLock.withLock { simulatedHIDIdle }
    }
    ctrl.onIdleAutoDisconnectTriggered = { _, _ in
        stateCounterLock.withLock { idleTriggeredCount += 1 }
    }
    ctrl.onLockAndSleepExecuted = {
        stateCounterLock.withLock { lockExecutedCount += 1 }
    }

    let token = "IDLE9942"
    let port: UInt16 = 19475
    let logFile = tmpDir.appendingPathComponent("idle-companion.log")
    let server = OfficeCompanionServer(port: port, token: token, controller: ctrl, logFileURL: logFile)
    _ = try? server.start()
    defer { server.stop() }
    usleep(120_000)

    let reqURL: (String) -> URL = { path in
        URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    let sem = DispatchSemaphore(value: 0)
    Task {
        _ = await ctrl.prepareSession(
            enableSunshine: false,
            standbyModeEnabled: true,
            preventSystemSleepInStandby: false,
            lockAndSleepOnDisconnect: true
        )

        // 1) idleTimeoutMinutes == 0（或 nil）绝不触发自动退出
        let wakeZero = await ctrl.wakeSession(CompanionWakeRequest(preset: "landscape_1152", idleTimeoutMinutes: 0))
        expectEqual(wakeZero.status, 200, "idleTimeoutMinutes=0 唤醒应返回 200")
        try? await Task.sleep(nanoseconds: 320_000_000)
        expect(mgr.isRunning, "idleTimeoutMinutes=0 时等待超阈值后 Sunshine 仍应保持运行")
        expectEqual(stateCounterLock.withLock { idleTriggeredCount }, 0, "idleTimeoutMinutes=0 绝不触发空闲守卫")

        // 2) 开启 idleTimeoutMinutes=1（阈值 0.20s），持续有 HID 活动（hidIdle=0.01s）时不触发自动退出
        stateCounterLock.withLock { simulatedHIDIdle = 0.01 }
        let wakeHID = await ctrl.wakeSession(CompanionWakeRequest(preset: "landscape_1152", idleTimeoutMinutes: 1))
        expectEqual(wakeHID.status, 200, "开启空闲守卫唤醒应返回 200")
        try? await Task.sleep(nanoseconds: 340_000_000)
        expect(mgr.isRunning, "持续有系统 HID 键鼠活动时绝不可误触发空闲自动退出")
        expectEqual(stateCounterLock.withLock { idleTriggeredCount }, 0, "持续 HID 活动期间空闲守卫触发数必须为 0")

        // 3) 模拟刚完成一次伴随交互后不再有 HID 活动（hidIdle=999s），持续通过 HTTP POST /api/key 交互保活，绝不触发自动退出
        let primeKey = httpRequestSync(
            url: reqURL("/api/key"),
            method: "POST",
            token: token,
            body: Data("{\"action\":\"enter\"}".utf8)
        )
        expectEqual(primeKey.status, 200, "切换前初始 /api/key 应返回 200")
        stateCounterLock.withLock { simulatedHIDIdle = 999.0 }
        for _ in 0..<4 {
            try? await Task.sleep(nanoseconds: 90_000_000)
            let keyResp = httpRequestSync(
                url: reqURL("/api/key"),
                method: "POST",
                token: token,
                body: Data("{\"action\":\"enter\"}".utf8)
            )
            expectEqual(keyResp.status, 200, "持续 /api/key 伴随交互应返回 200")
        }
        expect(mgr.isRunning, "持续有伴随交互（/api/key）时绝不可误触发空闲自动退出")
        expectEqual(stateCounterLock.withLock { idleTriggeredCount }, 0, "伴随交互保活期间空闲守卫触发数必须为 0")

        // 4) 停止交互且无 HID 活动，仅持续轮询 GET /api/status：必须按时触发二道兜底归位并自动锁屏！
        for _ in 0..<5 {
            try? await Task.sleep(nanoseconds: 70_000_000)
            let st = httpRequestSync(url: reqURL("/api/status"), method: "GET", token: token)
            expectEqual(st.status, 200, "轮询 GET /api/status 应正常返回 200")
        }
        // 留出 120ms 给 50ms 延迟锁屏完成
        try? await Task.sleep(nanoseconds: 160_000_000)
        expect(!mgr.isRunning, "纯 GET /api/status 轮询绝不续命，超阈值后必须自动停 Sunshine 回归零紫点待命")
        expectEqual(stateCounterLock.withLock { idleTriggeredCount }, 1, "无交互超时后空闲二道兜底守卫应恰好触发 1 次")
        expectEqual(stateCounterLock.withLock { lockExecutedCount }, 1, "空闲超时归位后应按开关触发自动锁屏 1 次")
        if let logStr = try? String(contentsOf: logFile, encoding: .utf8) {
            expect(logStr.contains("IDLE_FALLBACK_DISCONNECT"), "脱敏运行日志应记录 IDLE_FALLBACK_DISCONNECT 便于现场排障")
        }

        // 5) 新 wakeSession（推进代次并关闭守卫）必须安全取消旧守卫任务，绝不反杀新会话
        let wakeWithGuard = await ctrl.wakeSession(CompanionWakeRequest(preset: "landscape_1152", idleTimeoutMinutes: 1))
        expectEqual(wakeWithGuard.status, 200, "二次开启空闲守卫唤醒应返回 200")
        try? await Task.sleep(nanoseconds: 80_000_000)
        let wakeDisable = await ctrl.wakeSession(CompanionWakeRequest(preset: "landscape_1152", idleTimeoutMinutes: 0))
        expectEqual(wakeDisable.status, 200, "新 wakeSession 推进代次并关闭空闲守卫应返回 200")
        try? await Task.sleep(nanoseconds: 320_000_000)
        expect(mgr.isRunning, "旧守卫任务被新 wakeSession 取消后绝不可反杀新会话")
        expectEqual(stateCounterLock.withLock { idleTriggeredCount }, 1, "旧守卫取消后触发次数必须维持为 1")

        _ = await ctrl.shutdownAndRestore(reason: .hostShutdown)
        sem.signal()
    }
    _ = sem.wait(timeout: .now() + 8.0)
}

func testLongSpeechDeduplicationAndDiagnosticsRegression() {
    func applyEditToScreen(_ screen: inout String, edit: (deleteCount: Int, appendText: String)) {
        if edit.deleteCount > 0 {
            let keep = max(0, screen.count - edit.deleteCount)
            screen = String(screen.prefix(keep))
        }
        screen += edit.appendText
    }

    // ------------------------------------------------------------
    // 回归 1（根因 1）：committedPrefix 非空 + 当前段 >20 字 -> 句首第 5 字处插逗号 + 句尾增 1 字（触发 >16 降级）
    // 随后连续 5 次每 0.18s 各新增 2 字，必须绝不整段复读、绝不落入复读死循环！
    // ------------------------------------------------------------
    var t1 = StreamingSpeechTextTracker()
    var s1 = ""
    let p0 = t1.applyPartial(text: "前导归档句子。", firstSegmentTimestamp: 0.4)
    applyEditToScreen(&s1, edit: t1.computeIncrementalEdit(targetFullText: p0))
    t1.commitCurrentSegmentForRollover()

    let baseSeg = "我今天下午准备去公司整理一下项目的全部会议纪要" // 23 字
    let p1 = t1.applyPartial(text: baseSeg, firstSegmentTimestamp: 0.5)
    applyEditToScreen(&s1, edit: t1.computeIncrementalEdit(targetFullText: p1))
    expectEqual(s1, "前导归档句子。我今天下午准备去公司整理一下项目的全部会议纪要", "回归 1：初始长段应完整上屏")

    // 苹果在句首第 5 字后插入逗号，同时句尾新增 1 字「和」 -> 公共前缀到第 5 字，rawDeleteCount = 18 > 16
    let commaInserted = "我今天下午，准备去公司整理一下项目的全部会议纪要和"
    let p2 = t1.applyPartial(text: commaInserted, firstSegmentTimestamp: 0.5)
    let e2 = t1.computeIncrementalEdit(targetFullText: p2)
    applyEditToScreen(&s1, edit: e2)
    expectEqual(e2.deleteCount, 0, "回归 1：尾部锚点对齐应零退格不狂删")
    expectEqual(e2.appendText, "和", "回归 1：前部插逗号并尾增 1 字时，必须仅追加新尾字「和」，严禁整段复读")
    expectEqual(t1.degradedFallbackCount, 1, "回归 1：本次应记录 1 次安全降级")

    // 随后连续 5 次每次新增 2 字：因为 syncedModelText 已推进，绝不再次进入降级循环！
    let increments = ["开发", "计划", "然后", "同步", "大家"]
    var rollingModelSeg = commaInserted
    for inc in increments {
        rollingModelSeg += inc
        let pf = t1.applyPartial(text: rollingModelSeg, firstSegmentTimestamp: 0.5)
        let ef = t1.computeIncrementalEdit(targetFullText: pf)
        applyEditToScreen(&s1, edit: ef)
        expectEqual(ef.deleteCount, 0, "回归 1：后续增量「\(inc)」绝不应退格")
        expectEqual(ef.appendText, inc, "回归 1：后续增量应精确只追加「\(inc)」，绝不复读")
    }
    expectEqual(t1.degradedFallbackCount, 1, "回归 1：syncedModelText 推进后后续 5 次增量绝不再触发降级")
    expectEqual(
        s1,
        "前导归档句子。我今天下午准备去公司整理一下项目的全部会议纪要和开发计划然后同步大家",
        "回归 1：整段最终屏幕文本必须零重复、严格等于真实上屏内容"
    )
    expectEqual(s1, t1.injectedOnScreen, "回归 1：injectedOnScreen 必须与模拟屏幕完全一致")

    // ------------------------------------------------------------
    // 回归 2：>20 字长句前部插逗号的同时，最末 1 字改同音字 -> trimTail=1 锚点精准退 1 字补正，零重复不删穿 16 字
    // ------------------------------------------------------------
    var t2 = StreamingSpeechTextTracker()
    var s2 = ""
    let long2Old = "今天早上开会讨论了新版本发布流程和上线验首" // 21 字，尾字「首」同音错字
    applyEditToScreen(&s2, edit: t2.computeIncrementalEdit(targetFullText: t2.applyPartial(text: long2Old, firstSegmentTimestamp: 0.6)))
    let long2New = "今天早上，开会讨论了新版本发布流程和上线验收" // 第 4 字后插逗号 + 尾字「首」->「收」
    let eLong2 = t2.computeIncrementalEdit(targetFullText: t2.applyPartial(text: long2New, firstSegmentTimestamp: 0.6))
    applyEditToScreen(&s2, edit: eLong2)
    expectEqual(eLong2.deleteCount, 1, "回归 2：插逗号同时改末 1 字同音字应通过 trimTail 仅退格 1 字")
    expectEqual(eLong2.appendText, "收", "回归 2：应仅补正尾字「收」且零复读")
    expectEqual(s2, "今天早上开会讨论了新版本发布流程和上线验收", "回归 2：屏幕上应精准修正末字且零重复")
    // 接着再增 3 字确认不复读
    let eLong2Next = t2.computeIncrementalEdit(targetFullText: t2.applyPartial(text: long2New + "的工作", firstSegmentTimestamp: 0.6))
    applyEditToScreen(&s2, edit: eLong2Next)
    expectEqual(eLong2Next.deleteCount, 0, "回归 2：后续增量不应退格")
    expectEqual(eLong2Next.appendText, "的工作", "回归 2：后续增量应仅追加「的工作」")
    expectEqual(s2, "今天早上开会讨论了新版本发布流程和上线验收的工作", "回归 2：后续追加后零重复")

    // ------------------------------------------------------------
    // 回归 2B：高频词「可以」同时出现在句首与句尾 + 前部插逗号 + 句尾「可以」->「行不行」
    // Stage B 必须优先于 2 字短锚点命中高置信长锚点「最后再确认一下」，输出 deleteCount=2, appendText="行不行"，零 23 字复读！
    // ------------------------------------------------------------
    var t2b = StreamingSpeechTextTracker()
    var s2b = ""
    let repeatWordOld = "今天可以先把功能做完然后测试一下最后再确认一下可以" // 25 字
    applyEditToScreen(&s2b, edit: t2b.computeIncrementalEdit(targetFullText: t2b.applyPartial(text: repeatWordOld, firstSegmentTimestamp: 0.6)))
    let repeatWordNew = "今天可以，先把功能做完然后测试一下最后再确认一下行不行" // 第 4 字后插逗号 + 句尾「可以」->「行不行」
    let e2b = t2b.computeIncrementalEdit(targetFullText: t2b.applyPartial(text: repeatWordNew, firstSegmentTimestamp: 0.6))
    applyEditToScreen(&s2b, edit: e2b)
    expectEqual(e2b.deleteCount, 2, "回归 2B：Stage B 应优先命中长锚点并精准退格 2 字（「可以」）")
    expectEqual(e2b.appendText, "行不行", "回归 2B：应仅补正「行不行」，绝不可命中开头「可以」复读 23 字")
    expectEqual(s2b, "今天可以先把功能做完然后测试一下最后再确认一下行不行", "回归 2B：最终屏幕必须精准修正句尾且零复读")

    // ------------------------------------------------------------
    // 回归 2C：句尾整体重写（末尾 6 字全改）且前文含相同 2 字高频词「可以」防倒跳误命中
    // Stage C 必须拒绝开头第 2 位「可以」的远距误命中，安全降级返回 (0, "")；随后多说「好的」仅追加「好的」！
    // ------------------------------------------------------------
    var t2c = StreamingSpeechTextTracker()
    var s2c = ""
    applyEditToScreen(&s2c, edit: t2c.computeIncrementalEdit(targetFullText: t2c.applyPartial(text: repeatWordOld, firstSegmentTimestamp: 0.6)))
    let rewriteTailNew = "今天可以，先把功能做完然后测试一下已经全部改掉了"
    let e2c = t2c.computeIncrementalEdit(targetFullText: t2c.applyPartial(text: rewriteTailNew, firstSegmentTimestamp: 0.6))
    applyEditToScreen(&s2c, edit: e2c)
    expectEqual(e2c.deleteCount, 0, "回归 2C：句尾全重写且无邻近锚点时应安全降级零退格")
    expectEqual(e2c.appendText, "", "回归 2C：Stage C 必须拒绝早位「可以」误命中，返回空追加杜绝整段复读")
    expectEqual(s2c, repeatWordOld, "回归 2C：安全降级后屏幕零复读")

    let e2cNext = t2c.computeIncrementalEdit(targetFullText: t2c.applyPartial(text: rewriteTailNew + "好的", firstSegmentTimestamp: 0.6))
    applyEditToScreen(&s2c, edit: e2cNext)
    expectEqual(e2cNext.deleteCount, 0, "回归 2C：后续多说「好的」绝不应退格")
    expectEqual(e2cNext.appendText, "好的", "回归 2C：推进 syncedModelText 后后续增量应精确只追加「好的」")
    expectEqual(s2c, repeatWordOld + "好的", "回归 2C：最终屏幕仅新增「好的」零重复")

    // ------------------------------------------------------------
    // 回归 3（根因 2）：30 字长句识别中 firstSegmentTimestamp 从 0.42 -> 0.0 -> 0.34 -> 0.45 抖动，
    // 且伴随句首改 1 字与插逗号 -> 必须一票否决重置，committedPrefix == ""、engineResetCount == 0、屏幕零翻倍！
    // ------------------------------------------------------------
    var t3 = StreamingSpeechTextTracker()
    var s3 = ""
    let stepA = "我们现在正在测试长语音边说边上屏在苹果离线引擎上的实际稳定表现" // 31 字
    applyEditToScreen(&s3, edit: t3.computeIncrementalEdit(targetFullText: t3.applyPartial(text: stepA, firstSegmentTimestamp: 0.42)))

    // 时间戳抖动归零 0.0 + 句首微调「我们」->「他们」+ 句尾新增 2 字
    let stepB = "他们现在正在测试长语音边说边上屏在苹果离线引擎上的实际稳定表现很好"
    applyEditToScreen(&s3, edit: t3.computeIncrementalEdit(targetFullText: t3.applyPartial(text: stepB, firstSegmentTimestamp: 0.0)))

    // 时间戳再微倒退到 0.34（比之前有效 0.42 小 0.08s > 0.05s）+ 前部插逗号 + 句尾新增 2 字
    let stepC = "他们现在，正在测试长语音边说边上屏在苹果离线引擎上的实际稳定表现很好对吧"
    applyEditToScreen(&s3, edit: t3.computeIncrementalEdit(targetFullText: t3.applyPartial(text: stepC, firstSegmentTimestamp: 0.34)))

    // 时间戳回到 0.45 + 句尾加句号
    let stepD = "他们现在，正在测试长语音边说边上屏在苹果离线引擎上的实际稳定表现很好对吧。"
    applyEditToScreen(&s3, edit: t3.computeIncrementalEdit(targetFullText: t3.applyPartial(text: stepD, firstSegmentTimestamp: 0.45)))

    expectEqual(t3.committedPrefix, "", "回归 3：同一长句时间戳归零/微倒退抖动绝不可误归档成双份")
    expectEqual(t3.engineResetCount, 0, "回归 3：engineResetCount 必须为 0")
    expectEqual(s3, "我们现在正在测试长语音边说边上屏在苹果离线引擎上的实际稳定表现很好对吧。", "回归 3：屏幕文本必须连贯且零翻倍重复")

    // ------------------------------------------------------------
    // 回归 3B（B1 反例 1）：同首字停顿重置（「我今天下午去开会」-> 停顿 -> 「我」-> 「我想明天再确认」）
    // 必须正常归档第 1 句、零退格不擦除前句！
    // ------------------------------------------------------------
    var t3b = StreamingSpeechTextTracker()
    var s3b = ""
    applyEditToScreen(&s3b, edit: t3b.computeIncrementalEdit(targetFullText: t3b.applyPartial(text: "我今天下午去开会", firstSegmentTimestamp: 0.5)))
    let e3bReset = t3b.computeIncrementalEdit(targetFullText: t3b.applyPartial(text: "我", firstSegmentTimestamp: 3.2))
    applyEditToScreen(&s3b, edit: e3bReset)
    expectEqual(t3b.committedPrefix, "我今天下午去开会", "回归 3B：同首字停顿重置必须归档第 1 句进 committedPrefix")
    expectEqual(e3bReset.deleteCount, 0, "回归 3B：同首字停顿重置绝不可退格擦除第 1 句")
    expectEqual(e3bReset.appendText, "我", "回归 3B：停顿重置首字应平滑追加「我」")
    let e3bNext = t3b.computeIncrementalEdit(targetFullText: t3b.applyPartial(text: "我想明天再确认", firstSegmentTimestamp: 3.2))
    applyEditToScreen(&s3b, edit: e3bNext)
    expectEqual(e3bNext.deleteCount, 0, "回归 3B：新句继续增长不应退格")
    expectEqual(s3b, "我今天下午去开会我想明天再确认", "回归 3B：最终屏幕必须完整保留前后两句")

    // ------------------------------------------------------------
    // 回归 3C（B1 反例 2）：同前两字停顿重置（「我们今天先做到这里」->「我们明天再继续聊」，分别验证 ts=3.5 跳跃与 ts=0.1 倒退）
    // ------------------------------------------------------------
    for nextTS in [3.5, 0.1] {
        var t3c = StreamingSpeechTextTracker()
        var s3c = ""
        applyEditToScreen(&s3c, edit: t3c.computeIncrementalEdit(targetFullText: t3c.applyPartial(text: "我们今天先做到这里", firstSegmentTimestamp: 0.5)))
        let e3c = t3c.computeIncrementalEdit(targetFullText: t3c.applyPartial(text: "我们明天再继续聊", firstSegmentTimestamp: nextTS))
        applyEditToScreen(&s3c, edit: e3c)
        expectEqual(t3c.committedPrefix, "我们今天先做到这里", "回归 3C(ts=\(nextTS))：同前两字停顿重置必须归档第 1 句")
        expectEqual(e3c.deleteCount, 0, "回归 3C(ts=\(nextTS))：同前两字停顿重置绝不可退格擦除第 1 句")
        expectEqual(s3c, "我们今天先做到这里我们明天再继续聊", "回归 3C(ts=\(nextTS))：最终屏幕应完整拼接两句")
    }

    // ------------------------------------------------------------
    // 回归 3D（B1 反例 3）：25 字长句内含高频 3 字词「我觉得」，停顿后第 2 句刚吐出「我觉得」（ts=3.6）
    // ------------------------------------------------------------
    var t3d = StreamingSpeechTextTracker()
    var s3d = ""
    let longWithPhrase = "今天把核心接口都梳理了一遍我觉得这套方案落地很稳妥" // 25 字，内含「我觉得」
    applyEditToScreen(&s3d, edit: t3d.computeIncrementalEdit(targetFullText: t3d.applyPartial(text: longWithPhrase, firstSegmentTimestamp: 0.5)))
    let e3d = t3d.computeIncrementalEdit(targetFullText: t3d.applyPartial(text: "我觉得", firstSegmentTimestamp: 3.6))
    applyEditToScreen(&s3d, edit: e3d)
    expectEqual(t3d.committedPrefix, longWithPhrase, "回归 3D：长句含高频 3 字词停顿重置必须归档第 1 句")
    expectEqual(e3d.deleteCount, 0, "回归 3D：停顿重置绝不可退格擦除前句")
    expectEqual(e3d.appendText, "我觉得", "回归 3D：应平滑追加新句开头「我觉得」")
    expectEqual(s3d, longWithPhrase + "我觉得", "回归 3D：最终屏幕应完整保留前句并接续新句")

    // ------------------------------------------------------------
    // 回归 4：节流窗口内跨真实重置不丢前段尾字、不重复打字
    // ------------------------------------------------------------
    var t4 = StreamingSpeechTextTracker()
    var s4 = ""
    let w1 = t4.applyPartial(text: "第一句前半", firstSegmentTimestamp: 0.5)
    applyEditToScreen(&s4, edit: t4.computeIncrementalEdit(targetFullText: w1))
    // 节流窗口内未调用 computeIncrementalEdit，又新识别了尾字「和后半」
    _ = t4.applyPartial(text: "第一句前半和后半", firstSegmentTimestamp: 0.5)
    // 紧接着停顿 3 秒开启全新第二句（触发真实重置）
    let w3 = t4.applyPartial(text: "全新第二句开始了", firstSegmentTimestamp: 3.5)
    let ew3 = t4.computeIncrementalEdit(targetFullText: w3)
    applyEditToScreen(&s4, edit: ew3)
    expectEqual(t4.engineResetCount, 1, "回归 4：真实停顿新段应触发 1 次引擎重置")
    expectEqual(ew3.deleteCount, 0, "回归 4：跨重置同步绝不应退格")
    expectEqual(ew3.appendText, "和后半全新第二句开始了", "回归 4：必须无遗漏补齐节流期间的前段尾字「和后半」并衔接新段")
    expectEqual(s4, "第一句前半和后半全新第二句开始了", "回归 4：最终屏幕内容必须完整零丢字零重复")

    // ------------------------------------------------------------
    // 回归 5：长重叠归档去重（>12 字重叠与完整前缀包含去重）+ 纯数字诊断计数校验
    // ------------------------------------------------------------
    var t5 = StreamingSpeechTextTracker()
    let overlap18 = "这是一段超过十二个字的长重叠公共尾巴内容" // 19 字
    _ = t5.applyPartial(text: "前文开头" + overlap18, firstSegmentTimestamp: 0.3)
    t5.commitCurrentSegmentForRollover()
    // 模拟滚段边界引擎重吐了整整 19 字重叠尾巴 + 新内容
    _ = t5.applyPartial(text: overlap18 + "紧接着的新正文", firstSegmentTimestamp: 0.2)
    t5.commitCurrentSegmentForRollover()
    expectEqual(
        t5.committedPrefix,
        "前文开头" + overlap18 + "紧接着的新正文",
        "回归 5：超过 12 字（19 字）的跨段重叠必须全量去重，绝不被旧 12 字上限截断导致重复"
    )
    // 模拟极端情况：新段以完整 committedPrefix 开头，归档时不得翻倍
    _ = t5.applyPartial(text: t5.committedPrefix + "尾巴", firstSegmentTimestamp: 0.2)
    t5.commitCurrentSegmentForRollover()
    expectEqual(
        t5.committedPrefix,
        "前文开头" + overlap18 + "紧接着的新正文尾巴",
        "回归 5：新段完整包含前段时归档绝不可翻倍"
    )

    // 纯数值诊断摘要校验（确认字段精确且不含任何文本）
    let diagOutcome = t1.resolveFinalOutcome(
        hasStreamingInjector: true,
        durationSeconds: 29.8,
        chunkCount: 146,
        rolloverCount: 1
    )
    if let diag = diagOutcome.diagnostics {
        expectEqual(diag.chunkCount, 146, "诊断摘要 chunkCount 应为 146")
        expectEqual(diag.rolloverCount, 1, "诊断摘要 rolloverCount 应为 1")
        expectEqual(diag.engineResetCount, 0, "诊断摘要 engineResetCount 应为 0")
        expectEqual(diag.degradedFallbackCount, 1, "诊断摘要 degradedFallbackCount 应为 1")
        expectEqual(diag.totalDeletedChars, 0, "诊断摘要 totalDeletedChars 应为 0")
        expectEqual(diag.finalCharCount, t1.injectedOnScreen.count, "诊断摘要 finalCharCount 必须严格等于实写屏幕字数")
        let logExtra = diag.sanitizedLogExtra
        expect(logExtra.contains("dur=29.8s chunks=146 rollovers=1 resets=0 degrades=1"), "脱敏诊断字符串格式应完整精确：\(logExtra)")
        expect(!logExtra.contains("前导") && !logExtra.contains("会议"), "脱敏诊断日志严禁包含任何识别文本内容")
    } else {
        expect(false, "resolveFinalOutcome 必须附带 SpeechTurnDiagnostics")
    }

    // ------------------------------------------------------------
    // 回归 6：HTTP /api/voice/chunk 200 正常分片不刷爆日志 + /api/voice/end 写入纯数字脱敏摘要
    // ------------------------------------------------------------
    let fm = FileManager.default
    let tmpDir = fm.temporaryDirectory.appendingPathComponent("screenclip-voice-log-\(UUID().uuidString)", isDirectory: true)
    try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpDir) }

    let mgr = SunshineManager(executablePath: "/nonexistent/sunshine", configDirectoryURL: tmpDir.appendingPathComponent("conf", isDirectory: true))
    let ctrl = OfficeCompanionController(sunshineManager: mgr, hostName: "VoiceLog-Mac", hardwareActionsEnabled: false)
    let token = "VLOG4433"
    let port: UInt16 = 19477
    let logFile = tmpDir.appendingPathComponent("voice-companion.log")
    let server = OfficeCompanionServer(port: port, token: token, controller: ctrl, logFileURL: logFile)
    _ = try? server.start()
    defer { server.stop() }
    usleep(120_000)

    let reqURL: (String) -> URL = { path in URL(string: "http://127.0.0.1:\(port)\(path)")! }
    let startResp = httpRequestSync(url: reqURL("/api/voice/start"), method: "POST", token: token, body: Data("{\"sampleRate\":16000}".utf8))
    expectEqual(startResp.status, 200, "POST /api/voice/start 应返回 200")
    var turnId = ""
    if let dict = try? JSONSerialization.jsonObject(with: startResp.data) as? [String: Any] {
        turnId = dict["turnId"] as? String ?? ""
    }
    expect(!turnId.isEmpty, "start 应返回有效 turnId")

    // 发送 6 片合法 PCM16（全 200）+ 1 片非偶数长度非法分片（400 错误应落日志）
    let validPCM = Data(repeating: 0, count: 640)
    for seq in 0..<6 {
        let r = httpRequestSync(url: reqURL("/api/voice/chunk?turnId=\(turnId)&seq=\(seq)"), method: "POST", token: token, body: validPCM, contentType: "application/octet-stream")
        expectEqual(r.status, 200, "正常 /api/voice/chunk seq=\(seq) 应返回 200")
    }
    let badChunk = httpRequestSync(url: reqURL("/api/voice/chunk?turnId=\(turnId)&seq=99"), method: "POST", token: token, body: Data([0x01, 0x02, 0x03]), contentType: "application/octet-stream")
    expectEqual(badChunk.status, 400, "奇数长度非法 PCM16 分片应返回 400")

    let endResp = httpRequestSync(url: reqURL("/api/voice/end?turnId=\(turnId)"), method: "POST", token: token, body: Data("{}".utf8))
    expectEqual(endResp.status, 200, "POST /api/voice/end 应返回 200")

    if let logContent = try? String(contentsOf: logFile, encoding: .utf8) {
        let lines = logContent.split(separator: "\n").map(String.init)
        let okChunkLogLines = lines.filter { $0.contains("path=/api/voice/chunk") && $0.contains("status=200") }
        let errChunkLogLines = lines.filter { $0.contains("path=/api/voice/chunk") && $0.contains("status=400") }
        let endLogLines = lines.filter { $0.contains("path=/api/voice/end") && $0.contains("status=200") }
        expectEqual(okChunkLogLines.count, 0, "正常 200 的 /api/voice/chunk 绝不可逐片刷盘污染 200KB 日志")
        expectEqual(errChunkLogLines.count, 1, "异常 400 的 /api/voice/chunk 必须保留错误日志便于排障")
        expectEqual(endLogLines.count, 1, "POST /api/voice/end 应记录 1 条脱敏诊断汇总日志")
        if let endLine = endLogLines.first {
            expect(endLine.contains("chunks=6") && endLine.contains("resets=0") && endLine.contains("degrades=0"), "/api/voice/end 日志应包含纯数值诊断摘要：\(endLine)")
        }
    } else {
        expect(false, "伴随诊断日志应可读")
    }
}

func testVoiceChunkInactivityWatchdogAndSourceIPAllowlist() {
    // 1) 20 秒无新音频分片自动收尾看门狗（防 5G 断网后 _isSessionActive 永远为 true 旁路自动锁屏）
    let recognizer = LocalSpeechRecognizer()
    expectEqual(recognizer.chunkInactivityTimeoutSeconds, 20.0, "默认语音无分片自动收尾超时必须为 20.0 秒")

    recognizer.chunkInactivityTimeoutSeconds = 0.18
    recognizer.startSimulatedSessionForTesting(id: "turn-watchdog-1")
    expectEqual(recognizer.isSessionActive, true, "启动语音会话后 isSessionActive 必须为 true")

    // 100ms 时喂入一片新 PCM 分片刷新计时器 -> 再过 100ms（总 200ms > 180ms）仍应保持活跃
    usleep(100_000)
    recognizer.appendRawPCMChunk(id: "turn-watchdog-1", seq: 0, pcmData: Data(repeating: 0, count: 320))
    usleep(100_000)
    expectEqual(recognizer.isSessionActive, true, "收到新音频分片后看门狗应重置续命，绝不误中断正在说的话")

    // 停止发分片超过 180ms 后，看门狗必须自动收尾并将 isSessionActive 归 false
    usleep(260_000)
    expectEqual(recognizer.isSessionActive, false, "无新分片超时后看门狗必须自动收尾并将 isSessionActive 置为 false")
    recognizer.cancelActiveSession()

    // 2) 19450 极简来源 IP 白名单正反例全覆盖
    let allowedIPs = [
        "127.0.0.1",
        "::1",
        "192.168.1.10",
        "10.0.0.5",
        "172.20.10.2",
        "100.64.10.20",
        "::ffff:100.64.10.20",
        "::ffff:192.168.1.5",
        "fd7a:115c:a1e0::1",
        "fe80::1%en0",
        "169.254.12.34"
    ]
    for ip in allowedIPs {
        expect(CompanionNetworkHelper.isAllowedCompanionSourceIP(ip), "受信任来源 IP 必须放行：\(ip)")
    }

    let blockedIPs = [
        "2606:4700:4700::1111",
        "2001:4860::8888",
        "8.8.8.8",
        "1.1.1.1",
        "100.63.255.255",
        "100.128.0.1",
        "::ffff:8.8.8.8",
        "fd12:3456:789a::1",
        "",
        "not-an-ip"
    ]
    for ip in blockedIPs {
        expect(!CompanionNetworkHelper.isAllowedCompanionSourceIP(ip), "公网或非法来源 IP 必须拒绝：\(ip)")
    }
}

func testCaptureAndVoiceReanchorEndpoints() {
    let fm = FileManager.default
    let tmpDir = fm.temporaryDirectory.appendingPathComponent("screenclip-cap-reanchor-\(UUID().uuidString)", isDirectory: true)
    try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpDir) }

    // 1) HTTP 集成验证：POST /api/capture 与 POST /api/voice/reanchor（401 未鉴权 + 200 合法鉴权）
    let mgr = SunshineManager(executablePath: "/nonexistent/sunshine", configDirectoryURL: tmpDir.appendingPathComponent("conf", isDirectory: true))
    let ctrl = OfficeCompanionController(sunshineManager: mgr, hostName: "CaptureReanchor-Mac", hardwareActionsEnabled: false)
    let token = "CAPR7788"
    let port: UInt16 = 19479
    let logFile = tmpDir.appendingPathComponent("cap-reanchor.log")
    let server = OfficeCompanionServer(port: port, token: token, controller: ctrl, logFileURL: logFile)
    _ = try? server.start()
    defer { server.stop() }
    usleep(120_000)

    let reqURL: (String) -> URL = { path in URL(string: "http://127.0.0.1:\(port)\(path)")! }

    let capUnauth = httpRequestSync(url: reqURL("/api/capture"), method: "POST", token: nil, body: Data("{}".utf8))
    expectEqual(capUnauth.status, 401, "未带 Token 调用 POST /api/capture 必须返回 401")

    let capOK = httpRequestSync(url: reqURL("/api/capture"), method: "POST", token: token, body: Data("{}".utf8))
    expectEqual(capOK.status, 200, "携带正确 Token 调用 POST /api/capture 应返回 200")
    if let dict = try? JSONSerialization.jsonObject(with: capOK.data) as? [String: Any] {
        expectEqual(dict["ok"] as? Bool, true, "POST /api/capture 返回体 ok 必须为 true")
    } else {
        expect(false, "POST /api/capture 返回体应为合法 JSON")
    }

    let reanchorUnauth = httpRequestSync(url: reqURL("/api/voice/reanchor"), method: "POST", token: nil, body: Data("{}".utf8))
    expectEqual(reanchorUnauth.status, 401, "未带 Token 调用 POST /api/voice/reanchor 必须返回 401")

    let reanchorOK = httpRequestSync(url: reqURL("/api/voice/reanchor"), method: "POST", token: token, body: Data("{}".utf8))
    expectEqual(reanchorOK.status, 200, "携带正确 Token 调用 POST /api/voice/reanchor 应返回 200")
    if let dict = try? JSONSerialization.jsonObject(with: reanchorOK.data) as? [String: Any] {
        expectEqual(dict["ok"] as? Bool, true, "POST /api/voice/reanchor 返回体 ok 必须为 true")
        expectEqual(dict["reanchored"] as? Bool, true, "POST /api/voice/reanchor 应返回 reanchored=true")
    } else {
        expect(false, "POST /api/voice/reanchor 返回体应为合法 JSON")
    }

    // 2) InputInjector.drainPendingEventsAsync() 零阻塞排空 + LocalSpeechRecognizer 重锚定全链路验证
    let sem = DispatchSemaphore(value: 0)
    Task {
        let injector = InputInjector()
        await injector.drainPendingEventsAsync()

        let recognizer = LocalSpeechRecognizer()
        // 无活跃会话时重锚定返回 false
        let idleReanchor = await recognizer.reanchorForCursorMoveAsync()
        expectEqual(idleReanchor, false, "无活跃语音会话时 reanchorForCursorMoveAsync 应返回 false")

        // 模拟带真实光标位置的编辑器文档
        var docChars: [Character] = []
        var cursorPos = 0
        var emittedEdits: [(deleteCount: Int, appendText: String)] = []
        recognizer.onIncrementalInject = { _, deleteCount, appendText in
            emittedEdits.append((deleteCount, appendText))
            if deleteCount > 0 {
                let start = max(0, cursorPos - deleteCount)
                docChars.removeSubrange(start..<cursorPos)
                cursorPos = start
            }
            if !appendText.isEmpty {
                let inserted = Array(appendText)
                docChars.insert(contentsOf: inserted, at: cursorPos)
                cursorPos += inserted.count
            }
        }

        // 启动第 1 轮语音并模拟已上屏「今天测试一段语音」
        recognizer.startSimulatedSessionForTesting(id: "reanchor-turn-1")
        recognizer.simulatePartialForTesting(turnId: "reanchor-turn-1", text: "今天测试一段语音", firstSegmentTimestamp: 0.3)
        expectEqual(String(docChars), "今天测试一段语音", "重锚定前文档应已写入「今天测试一段语音」")
        expectEqual(recognizer.injectedOnScreenCharCountForTesting, 8, "重锚定前已上屏字数应为 8")

        // 模拟用户在录音中途点击把光标移到「今天|测试一段语音」（位置 2），点击前先触发重锚定
        let editsBeforeReanchor = emittedEdits.count
        let didReanchor = await recognizer.reanchorForCursorMoveAsync()
        expectEqual(didReanchor, true, "活跃语音会话中重锚定必须返回 true")
        expectEqual(emittedEdits.count, editsBeforeReanchor, "重锚定过程绝不可向旧光标补发任何滞后退格或残余文字")
        expectEqual(recognizer.injectedOnScreenCharCountForTesting, 0, "重锚定后旧段状态必须清零（maxDeletableOnScreen == 0）")

        // 光标安全移动到位置 2（「今天|测试一段语音」）
        cursorPos = 2

        // 新识别段在新光标处吐出「我要超」-> 同音字微调「我要炒菜」（仅退 1 字补「炒菜」，数学上绝不吃掉新光标前「今天」）
        recognizer.simulatePartialForTesting(turnId: "reanchor-turn-1", text: "我要超", firstSegmentTimestamp: 0.1)
        recognizer.simulatePartialForTesting(turnId: "reanchor-turn-1", text: "我要炒菜", firstSegmentTimestamp: 0.1)
        let newSegmentEdits = Array(emittedEdits.dropFirst(editsBeforeReanchor))
        expectEqual(newSegmentEdits.count, 2, "重锚定后新段应产生 2 次增量编辑")
        if newSegmentEdits.count == 2 {
            expectEqual(newSegmentEdits[0].deleteCount, 0, "新段首次出字 deleteCount 必须为 0，绝不吃新光标前 1 字")
            expectEqual(newSegmentEdits[0].appendText, "我要超", "新段首次出字应追加「我要超」")
            expectEqual(newSegmentEdits[1].deleteCount, 1, "新段同音字微调退格绝不超出新段已写字数")
            expectEqual(newSegmentEdits[1].appendText, "炒菜", "新段同音微调应补入「炒菜」")
        }
        expectEqual(String(docChars), "今天我要炒菜测试一段语音", "重锚定移动光标补说后，新光标前的「今天」必须完好无损")

        let outcome1 = await recognizer.endSessionAndWait(id: "reanchor-turn-1")
        expect(outcome1.ok && outcome1.alreadyInjected && outcome1.text == "我要炒菜", "重锚定后补说结束应正常收敛为新段文本")

        // 第 2 轮：重锚定后不再说话直接停录 -> 必须返回 ok=true, alreadyInjected=true，绝不误报 no_speech
        recognizer.startSimulatedSessionForTesting(id: "reanchor-turn-2")
        recognizer.simulatePartialForTesting(turnId: "reanchor-turn-2", text: "前一句已经说完", firstSegmentTimestamp: 0.2)
        let didReanchor2 = await recognizer.reanchorForCursorMoveAsync()
        expectEqual(didReanchor2, true, "第 2 轮重锚定应返回 true")
        let outcome2 = await recognizer.endSessionAndWait(id: "reanchor-turn-2")
        expectEqual(outcome2.ok, true, "重锚定后未再说话直接停录必须返回 ok=true，避免误报错误弹窗")
        expectEqual(outcome2.text, "", "重锚定后未再说话停录 text 应为空串")
        expectEqual(outcome2.alreadyInjected, true, "重锚定后未再说话停录 alreadyInjected 应为 true")
        expect(outcome2.errorCode == nil, "重锚定后未再说话停录 errorCode 必须为 nil（绝不误报 no_speech）")

        sem.signal()
    }
    _ = sem.wait(timeout: .now() + 5.0)
}

// MARK: - 入口执行

@main
struct HelperCoreTestsMain {
    static func main() {
        testUnicodeChunker()
        testW3CKeyMap()
        testResolutionsAndAuthLimiter()
        testKeyCodeMapperAll95ASCII()
        testOrderedPCMQueueAndDecoder()
        testRestoreBaselineAndIPC()
        testSunshineManagerLifecycle()
        testRealSunshineBinaryIsolatedLifecycle()
        testSunshineOrphanProcessCleanup()
        testCustomCursorlessSunshineSelectionAndConfig()
        testArm64DDCSingleChannelAndVerification()
        testOfficeCompanionServerEndToEnd()
        testStandbyWakeDisconnectAndHeadlessVirtualLifecycle()
        testEncryptedUnlockAndDisconnectLockBehavior()
        testLockRaceGuardAndLogPersistence()
        testUnlockSerializationBoundedDDCAndUserActivityStateMachine()
        testLANEightBugFixesEndToEnd()
        testAudioSyncControlPlanB()
        testStreamingSpeechTextTrackerAndLongVoice()
        testIdleAutoDisconnectFallbackWatchdog()
        testLongSpeechDeduplicationAndDiagnosticsRegression()
        testVoiceChunkInactivityWatchdogAndSourceIPAllowlist()
        testCaptureAndVoiceReanchorEndpoints()

        print("HelperCoreTests completed: \(totalAssertions - failedAssertions)/\(totalAssertions) assertions passed (failed: \(failedAssertions))")
        exit(failedAssertions == 0 ? 0 : 1)
    }
}
