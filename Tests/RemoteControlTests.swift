import AppKit
import Darwin
import Foundation

// MARK: - 零依赖断言框架

private var assertionCount = 0
private var failureCount = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: String = #file, line: Int = #line) {
    assertionCount += 1
    if !condition() {
        failureCount += 1
        fputs("FAIL [\(URL(fileURLWithPath: file).lastPathComponent):\(line)] \(message)\n", stderr)
    }
}

private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String, file: String = #file, line: Int = #line) {
    assertionCount += 1
    if actual != expected {
        failureCount += 1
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

// MARK: - 1. 两层状态机与 5 通道 DDC 双保险还原测试（GREEN_LOCK-1）

private func testRestoreStateStore() {
    let dir = makeTempDir("sc-restore-test")
    defer { try? FileManager.default.removeItem(at: dir) }
    let fileURL = dir.appendingPathComponent("remote-restore-state.json")
    let store = RemoteRestoreStateStore(fileURL: fileURL)

    expect(store.pendingColdStartBaseline() == nil, "初始状态不应存在残留恢复基线")
    expectEqual(store.decisionOnLayer2Exit(currentStandby: .off), .noop, "无基线时退出应为 noop")

    let originalMode = RemoteDisplayModeSpec(
        width: 1920,
        height: 1080,
        pixelWidth: 3840,
        pixelHeight: 2160,
        refreshRate: 120.0,
        isHiDPI: true
    )
    let initialBaseline = RemoteRestoreBaseline(
        displayID: 3,
        originalMode: originalMode,
        originalDDCBrightness: 68,
        originalDDCContrast: 50,
        originalDDCRedGain: 52,
        originalDDCGreenGain: 50,
        originalDDCBlueGain: 48,
        standbyMode: .privacyKeepAwake,
        recordedAt: 1_734_567_000
    )

    let first = try! store.recordBaselineIfAbsent(initialBaseline)
    expect(first.created, "首次进入应新建恢复基线")
    expectEqual(first.baseline, initialBaseline, "首次写入基线应与输入一致")
    expect(first.baseline.hasAnyDDCBaseline, "含 5 通道 DDC 时 hasAnyDDCBaseline 应为 true")
    expectEqual(posixPermissions(of: fileURL.path), 0o600, "remote-restore-state.json 权限必须为 0600")

    // 切分辨率/压暗后再次尝试写入 -> 绝不允许覆写原始基线
    let tempMode = RemoteDisplayModeSpec(width: 1152, height: 648, pixelWidth: 2304, pixelHeight: 1296, refreshRate: 60.0, isHiDPI: true)
    let overwriteAttempt = RemoteRestoreBaseline(
        displayID: 3,
        originalMode: tempMode,
        originalDDCBrightness: 0,
        originalDDCContrast: 0,
        originalDDCRedGain: 0,
        originalDDCGreenGain: 0,
        originalDDCBlueGain: 0,
        standbyMode: .privacyKeepAwake,
        recordedAt: 1_734_567_500
    )
    let second = try! store.recordBaselineIfAbsent(overwriteAttempt)
    expect(!second.created, "已有活跃基线时不应视为新建")
    expectEqual(second.baseline.originalMode, originalMode, "绝不能覆写 originalMode")
    expectEqual(second.baseline.originalDDCBrightness, 68, "绝不能覆写 originalDDCBrightness")
    expectEqual(second.baseline.originalDDCContrast, 50, "绝不能覆写 originalDDCContrast")
    expectEqual(second.baseline.originalDDCRedGain, 52, "绝不能覆写 originalDDCRedGain")
    expectEqual(second.baseline.originalDDCGreenGain, 50, "绝不能覆写 originalDDCGreenGain")
    expectEqual(second.baseline.originalDDCBlueGain, 48, "绝不能覆写 originalDDCBlueGain")

    expectEqual(
        store.decisionOnLayer2Exit(currentStandby: .privacyKeepAwake),
        .restoreDisplayOnlyKeepPrivacy(initialBaseline),
        "privacyKeepAwake 下退出仅还原分辨率并保留暗屏"
    )
    _ = try! store.updateStandbyMode(.off)
    if case .restoreAllAndClearState(let b) = store.decisionOnLayer2Exit(currentStandby: .off) {
        expectEqual(b.originalMode, originalMode, "全量还原应精确恢复原始模式")
        expectEqual(b.originalDDCBrightness, 68, "全量还原应精确恢复原亮度")
        expectEqual(b.originalDDCRedGain, 52, "全量还原应精确恢复原红增益")
    } else {
        expect(false, "off 态退出必须触发 restoreAllAndClearState")
    }

    // 向后兼容旧版缺省 DDC 增益 JSON
    let legacyJSON = """
    {"displayID":3,"originalMode":{"width":1920,"height":1080,"pixelWidth":3840,"pixelHeight":2160,"refreshRate":120,"isHiDPI":true},"originalDDCBrightness":75,"standbyMode":"off","recordedAt":1734567000}
    """
    let decodedLegacy = try? JSONDecoder().decode(RemoteRestoreBaseline.self, from: Data(legacyJSON.utf8))
    expectEqual(decodedLegacy?.originalDDCBrightness, 75, "旧版 JSON 亮度应正确解码")
    expect(decodedLegacy?.originalDDCRedGain == nil, "旧版 JSON 缺省 RGB 增益应解码为 nil")

    store.clear()
    expect(store.pendingColdStartBaseline() == nil, "clear 后状态文件应彻底删除")
}

// MARK: - 2. 连按 3 次 Esc 禁止任意键解除测试（2.0s 窗口）

private func testTripleEscapeDetector() {
    var detector = TripleEscapeDetector()
    expectEqual(detector.windowSeconds, 2.0, "默认连按 3 次 Esc 检测窗口必须为 2.0s")

    let p1 = detector.recordKeyDownWithProgress(keyCode: 53, at: 10.0)
    expect(!p1.triggered && p1.count == 1, "第 1 次 Esc 进度 1/3")
    let p2 = detector.recordKeyDownWithProgress(keyCode: 53, at: 10.9)
    expect(!p2.triggered && p2.count == 2, "第 2 次 Esc 进度 2/3")
    let pOther = detector.recordKeyDownWithProgress(keyCode: 49, at: 11.1)
    expect(!pOther.triggered && pOther.count == 0, "普通键必须清零计数")

    expect(!detector.recordKeyDown(keyCode: 53, at: 12.0), "打断后第 1 次 Esc")
    expect(!detector.recordKeyDown(keyCode: 53, at: 12.9), "第 2 次 Esc")
    expect(detector.recordKeyDown(keyCode: 53, at: 13.8), "1.8s 内连按第 3 次 Esc 必须触发")
    expectEqual(detector.currentCount, 0, "触发后计数清零")
}

// MARK: - 3. 伴随配置、8 位 Token 持久化与 Tailscale 网段识别测试

private func testConfigTokenAndNetworkHelper() {
    let dir = makeTempDir("sc-config-token-test")
    defer { try? FileManager.default.removeItem(at: dir) }

    let cfgURL = dir.appendingPathComponent("remote-config.json")
    let cfgStore = RemoteControlConfigStore(fileURL: cfgURL)
    let defaults = cfgStore.load()
    expectEqual(defaults.companionPort, 19450, "默认伴随服务端口必须为 19450")
    expectEqual(defaults.autoLaunchSunshine, true, "默认开启远控应按需拉起 Sunshine")
    expectEqual(defaults.defaultDDCDim, false, "压暗外接屏默认必须关闭，由用户在手机工具箱按需开关")
    expectEqual(defaults.defaultBlackout, false, "默认黑幕必须关闭，规避遮挡 Sunshine 采集风险")
    try! cfgStore.save(defaults)
    expectEqual(posixPermissions(of: cfgURL.path), 0o600, "remote-config.json 权限必须为 0600")

    let tokURL = dir.appendingPathComponent("companion-token")
    let tokStore = HostCompanionTokenStore(fileURL: tokURL)
    let tok1 = tokStore.loadOrCreate()
    expectEqual(tok1.count, 8, "默认配对码应为 8 位")
    expect(!tok1.contains("0") && !tok1.contains("O") && !tok1.contains("1") && !tok1.contains("I"), "配对码不应含易混淆字符 0/O/1/I")
    expectEqual(posixPermissions(of: tokURL.path), 0o600, "companion-token 权限必须为 0600")
    expectEqual(tokStore.loadOrCreate(), tok1, "重复加载应返回同一持久化配对码")
    let tok2 = try! tokStore.regenerate()
    expectEqual(tok2.count, 8, "刷新配对码应为 8 位")
    expectEqual(tokStore.readExisting(), tok2, "刷新后应落盘新配对码")

    // Tailscale CGNAT (100.64.0.0/10) 精准识别
    expect(HostNetworkAddressHelper.isTailscaleCGNAT("100.64.0.1"), "100.64.0.1 应识别为 Tailscale CGNAT")
    expect(HostNetworkAddressHelper.isTailscaleCGNAT("100.100.25.8"), "100.100.25.8 应识别为 Tailscale CGNAT")
    expect(HostNetworkAddressHelper.isTailscaleCGNAT("100.127.255.254"), "100.127.255.254 应识别为 Tailscale CGNAT")
    expect(!HostNetworkAddressHelper.isTailscaleCGNAT("100.63.255.255"), "100.63.x.x 不在 CGNAT 网段")
    expect(!HostNetworkAddressHelper.isTailscaleCGNAT("100.128.0.1"), "100.128.x.x 不在 CGNAT 网段")
    expect(!HostNetworkAddressHelper.isTailscaleCGNAT("192.168.1.10"), "局域网私网不应误判为 Tailscale")
}

// MARK: - 4. 真实 Unix Domain Socket (RemoteIPCServer) 双向收发与启动参数测试

private func testRealUnixSocketIPC() {
    let server = RemoteIPCServer()
    let sockPath = try! server.start()
    let sockDir = URL(fileURLWithPath: sockPath).deletingLastPathComponent().path

    expectEqual(posixPermissions(of: sockDir), 0o700, "IPC Socket 目录权限必须为 0700")
    expectEqual(posixPermissions(of: sockPath), 0o600, "IPC Socket 文件权限必须为 0600")

    var receivedFromHelper: HelperToHostMessage?
    let msgSem = DispatchSemaphore(value: 0)
    server.onMessage = { msg in
        receivedFromHelper = msg
        msgSem.signal()
    }
    let connectedSem = DispatchSemaphore(value: 0)
    server.onClientConnected = { connectedSem.signal() }

    let clientFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    expect(clientFD >= 0, "测试客户端应能创建 AF_UNIX socket")
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(sockPath.utf8)
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        ptr.withMemoryRebound(to: UInt8.self, capacity: pathBytes.count + 1) { dst in
            for i in 0..<pathBytes.count { dst[i] = pathBytes[i] }
            dst[pathBytes.count] = 0
        }
    }
    let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + pathBytes.count + 1)
    let connRes = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            Darwin.connect(clientFD, sockPtr, addrLen)
        }
    }
    expectEqual(connRes, 0, "POSIX 客户端应成功连接 RemoteIPCServer")

    let deadlineConn = Date().addingTimeInterval(2.0)
    while connectedSem.wait(timeout: .now()) != .success && Date() < deadlineConn {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }

    // Helper -> Host: invoke_host_action (screenclip_clipboard)
    let helperMsg = HelperToHostMessage(type: "invoke_host_action", action: "screenclip_clipboard", hotkeyId: "screenclip_clipboard")
    let line = try! RemoteNDJSONCodec.encodeLine(helperMsg)
    _ = line.withUnsafeBytes { raw in Darwin.write(clientFD, raw.baseAddress!, line.count) }

    let deadlineMsg = Date().addingTimeInterval(2.0)
    while msgSem.wait(timeout: .now()) != .success && Date() < deadlineMsg {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    expectEqual(receivedFromHelper?.type, "invoke_host_action", "服务端应收到 invoke_host_action")
    expectEqual(receivedFromHelper?.action, "screenclip_clipboard", "服务端应收到 screenclip_clipboard 动作")

    // Host -> Helper: init_session + submit_sunshine_pin
    expect(server.send(HostToHelperMessage(
        type: "init_session",
        companionPort: 19450,
        companionToken: "ABCD2345",
        enableSunshine: true,
        defaultDDCDim: true,
        defaultBlackout: false
    )), "服务端 send init_session 应成功")

    var buf = [UInt8](repeating: 0, count: 8192)
    let n = Darwin.read(clientFD, &buf, buf.count)
    expect(n > 0, "客户端应读回 init_session")
    if n > 0 {
        let rawLine = Data(buf[0..<n]).split(separator: 0x0A).first ?? Data()
        let decoded = try? RemoteNDJSONCodec.decodeLine(HostToHelperMessage.self, from: rawLine)
        expectEqual(decoded?.type, "init_session", "应解出 init_session")
        expectEqual(decoded?.companionPort, 19450, "应透传 companionPort=19450")
        expectEqual(decoded?.defaultDDCDim, true, "应透传 defaultDDCDim=true")
        expectEqual(decoded?.defaultBlackout, false, "应透传 defaultBlackout=false")
    }

    expect(server.send(HostToHelperMessage(type: "submit_sunshine_pin", pin: "2468")), "服务端应可下发 submit_sunshine_pin")
    let n2 = Darwin.read(clientFD, &buf, buf.count)
    if n2 > 0 {
        let rawLine = Data(buf[0..<n2]).split(separator: 0x0A).first ?? Data()
        let decoded = try? RemoteNDJSONCodec.decodeLine(HostToHelperMessage.self, from: rawLine)
        expectEqual(decoded?.type, "submit_sunshine_pin", "应解出 submit_sunshine_pin")
        expectEqual(decoded?.pin, "2468", "应透传 4 位 PIN 码 2468")
    } else {
        expect(false, "客户端未收到 submit_sunshine_pin")
    }

    let args = RemoteControlCoordinator.companionHelperArguments(
        port: 19450,
        token: "ABCD2345",
        ipcSocketPath: sockPath,
        restoreStatePath: "/tmp/restore.json"
    )
    expectEqual(
        args,
        ["--companion", "--port", "19450", "--token", "ABCD2345", "--ipc-socket", sockPath, "--restore-state", "/tmp/restore.json", "--lock-on-disconnect"],
        "伴随 Helper 启动参数必须准确对齐"
    )

    Darwin.close(clientFD)
    server.stop()
    expect(!FileManager.default.fileExists(atPath: sockPath), "stop 后 socket 文件应被清理")
    expect(!FileManager.default.fileExists(atPath: sockDir), "stop 后临时目录应被清理")
}

// MARK: - 5. RemoteSafePaster 零剪贴板污染测试（PROTECT-2）

@MainActor
private func testSafePasterNoClipboardPollution() {
    let isolatedBoard = NSPasteboard(name: NSPasteboard.Name("com.local.screenclip.remote.test.\(UUID().uuidString)"))
    defer { isolatedBoard.releaseGlobally() }

    isolatedBoard.clearContents()
    isolatedBoard.setString("original-user-clipboard", forType: .string)

    var internalWriteCount = 0
    var pastedSeenText: String?
    var pastedIgnoredByHistory = false
    var completed = false

    RemoteSafePaster.performSafePaste(
        text: "手机语音听写安全粘贴内容",
        board: isolatedBoard,
        restoreDelayNanoseconds: 60_000_000,
        noteInternalWrite: { internalWriteCount += 1 },
        dispatchCommandV: {
            pastedSeenText = isolatedBoard.string(forType: .string)
            pastedIgnoredByHistory = (ClipboardCapture.read(isolatedBoard) == nil)
        },
        completion: { completed = true }
    )

    let deadline = Date().addingTimeInterval(2.0)
    while !completed && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }

    expect(completed, "安全粘贴应在超时内完成并还原")
    expectEqual(pastedSeenText, "手机语音听写安全粘贴内容", "派发 ⌘V 瞬间剪贴板内容应为目标文本")
    expect(pastedIgnoredByHistory, "粘贴瞬间 ClipboardCapture.read 必须返回 nil（跳过剪贴板历史）")
    expectEqual(isolatedBoard.string(forType: .string), "original-user-clipboard", "完成后必须精确还原用户原剪贴板文本")
    expectEqual(internalWriteCount, 2, "noteInternalPasteboardWrite 应恰好调用 2 次")
}

// MARK: - 6. 极简苹果原生「远程控制面板」实例化冒烟测试

@MainActor
private func testControlPanelWindowSmoke() {
    _ = NSApplication.shared
    let panel = RemoteControlPanelWindow(state: .init(
        isRunning: true,
        lanIP: "192.168.1.10",
        publicIPv6: "2001:db8::10",
        companionPort: 19450,
        companionToken: "ABCD2345",
        sunshineInstalled: true,
        sunshineRunning: true,
        displayPreset: "landscape_1152",
        ddcDimmed: true
    ))
    panel.contentView?.layoutSubtreeIfNeeded()
    let asPanel: NSPanel = panel
    expect(type(of: asPanel).isSubclass(of: NSPanel.self), "远程控制面板必须继承 NSPanel")
    expect(asPanel.canBecomeKey && asPanel.canBecomeMain, "远程控制面板必须允许成为 key/main 窗口")
    expect(asPanel.styleMask.contains(.fullSizeContentView), "远程控制面板必须包含 .fullSizeContentView 消除漂浮标题栏")
    expectEqual(asPanel.titleVisibility, .hidden, "远程控制面板必须隐藏系统标题文字")
    expect(asPanel.titlebarAppearsTransparent, "远程控制面板标题栏必须透明")
    expect(asPanel.isFloatingPanel && !asPanel.hidesOnDeactivate, "远程控制面板必须为浮动面板且失焦不自动消失")
    expect(asPanel.isMovable && asPanel.isMovableByWindowBackground, "远程控制面板必须支持整窗拖动")
    expect(!panel.isPairingSectionExpanded, "4 位 PIN 配对区默认必须处于折叠状态")
    for btnType in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
        expectEqual(panel.standardWindowButton(btnType)?.isHidden, true, "外漂系统三圆点 \(btnType.rawValue) 必须隐藏")
    }
    expectEqual(panel.title, "远程控制面板", "远程控制面板标题应正确")
    panel.showPINFeedback("已提交", isError: false)
    expect(panel.isPairingSectionExpanded, "收到 PIN 反馈后应自动展开配对区")
    panel.apply(state: .init(
        isRunning: true,
        lanIP: "192.168.1.10",
        publicIPv6: nil,
        companionPort: 19450,
        companionToken: "ABCD2345",
        sunshineInstalled: true,
        sunshineRunning: true,
        sunshinePermissionMissing: true,
        usingCustomCursorlessSunshine: true,
        accessibilityGranted: false,
        displayPreset: "landscape_1152",
        ddcDimmed: true
    ))
    panel.contentView?.layoutSubtreeIfNeeded()
    panel.cancelOperation(nil)
    expect(!panel.isVisible, "调用 cancelOperation(nil) 后面板应被 orderOut 隐藏")
}

// MARK: - 7. 架构与退役静态门禁（PROTECT-1 / PROTECT-4 / GREEN_LOCK-1）

private func testStaticArchitectureGuardrails() {
    let fm = FileManager.default
    let root = URL(fileURLWithPath: fm.currentDirectoryPath)

    // 确认退役模块与临时探针/退役蓝图均已彻底清理，保留权威台账与现役交接文档
    for retired in [
        "RemoteControl/PWA",
        "RemoteControl/Worker",
        "RemoteControl/UnlockProbe",
        "Resources/ThirdPartyLicenses/WebRTC-LICENSE.txt",
        "docs/REMOTE-CONTROL-BLUEPRINT.md",
        "docs/NATIVE-IOS-REMOTE-BLUEPRINT.md",
        "docs/NATIVE-IOS-HANDOFF.md"
    ] {
        expect(!fm.fileExists(atPath: root.appendingPathComponent(retired).path), "退役路径 \(retired) 必须已删除")
    }
    for keptDoc in ["docs/EXECUTION-LEDGER.md", "docs/SUNSHINE-MOONLIGHT-HANDOFF.md"] {
        expect(fm.fileExists(atPath: root.appendingPathComponent(keptDoc).path), "现役核心文档 \(keptDoc) 必须保留")
    }
    let probesDir = root.appendingPathComponent("RemoteControl/Probes")
    if fm.fileExists(atPath: probesDir.path),
       let enumerator = fm.enumerator(at: probesDir, includingPropertiesForKeys: nil) {
        var remainingSourceFiles: [String] = []
        for case let fileURL as URL in enumerator {
            let ext = fileURL.pathExtension.lowercased()
            if ["swift", "m", "h", "yml", "yaml", "pbxproj", "sh", "plist", "md"].contains(ext) {
                remainingSourceFiles.append(fileURL.lastPathComponent)
            }
        }
        expect(remainingSourceFiles.isEmpty, "RemoteControl/Probes 不得残留任何源码或工程文件：\(remainingSourceFiles)")
    }

    // HostSources 物理零 ScreenCaptureKit / SCStream / WebRTC
    let hostDir = root.appendingPathComponent("RemoteControl/HostSources")
    let hostFiles = (try? fm.contentsOfDirectory(at: hostDir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }) ?? []
    expect(hostFiles.count >= 4, "HostSources 应包含核心主进程远控文件")
    for file in hostFiles {
        let content = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        expect(!content.contains("import ScreenCaptureKit"), "\(file.lastPathComponent) 严禁导入 ScreenCaptureKit")
        expect(!content.contains("SCStream("), "\(file.lastPathComponent) 严禁创建 SCStream")
        expect(!content.contains("import WebRTC"), "\(file.lastPathComponent) 严禁导入 WebRTC")
    }

    // Helper 物理零 WebRTC / ScreenCaptureKit（视频采集全部由外部按需拉起的 Sunshine 独立进程承担）
    let helperDir = root.appendingPathComponent("RemoteControl/Helper")
    let helperFiles = (try? fm.contentsOfDirectory(at: helperDir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }) ?? []
    expect(helperFiles.count >= 6, "Helper 应包含 SunshineManager 与 OfficeCompanionServer 等核心文件")
    for file in helperFiles {
        let content = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        expect(!content.contains("import WebRTC"), "\(file.lastPathComponent) 严禁导入 WebRTC")
        expect(!content.contains("import ScreenCaptureKit"), "\(file.lastPathComponent) 严禁导入 ScreenCaptureKit（平时零录屏）")
    }

    // 孤儿 Sunshine 清理与自定义无光标版 5 级路径优先级护栏（零硬编码个人目录）
    expectEqual(HostSunshineOrphanCleaner.managedConfigMarker, "ScreenClip/sunshine/sunshine.conf", "孤儿 Sunshine 清理标记必须精确指向 ScreenClip 隔离配置")
    expectEqual(
        HostSunshineOrphanCleaner.applicationsCustomSunshinePath,
        "/Applications/ScreenClipSunshine.app/Contents/MacOS/Sunshine",
        "Host 侧 /Applications 自定义无光标版路径常量应准确"
    )
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("sc-host-sun-pref-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let fakeHome = tmpDir.appendingPathComponent("home", isDirectory: true)
    let fakeEnvCustom = tmpDir.appendingPathComponent("env/ScreenClipSunshine.app/Contents/MacOS/Sunshine")
    let fakeAppSupport = fakeHome.appendingPathComponent("Library/Application Support/ScreenClip/ScreenClipSunshine.app/Contents/MacOS/Sunshine")
    let fakeOfficial = tmpDir.appendingPathComponent("Sunshine.app/Contents/MacOS/Sunshine")
    try? FileManager.default.createDirectory(at: fakeEnvCustom.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: fakeAppSupport.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: fakeOfficial.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? "#!/bin/sh\nexit 0\n".write(to: fakeOfficial, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeOfficial.path)
    expectEqual(
        HostSunshineOrphanCleaner.resolvePreferredSunshinePath(candidatePaths: [fakeEnvCustom.path, fakeAppSupport.path], fallbackPath: fakeOfficial.path),
        fakeOfficial.path,
        "Host 侧在自定义版缺失时必须回退官方路径"
    )
    try? "#!/bin/sh\nexit 0\n".write(to: fakeAppSupport, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeAppSupport.path)
    expectEqual(
        HostSunshineOrphanCleaner.resolvePreferredSunshinePath(candidatePaths: [fakeEnvCustom.path, fakeAppSupport.path], fallbackPath: fakeOfficial.path),
        fakeAppSupport.path,
        "Host 侧在 Application Support 自定义版存在时必须优先选用"
    )
    try? "#!/bin/sh\nexit 0\n".write(to: fakeEnvCustom, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeEnvCustom.path)
    expectEqual(
        HostSunshineOrphanCleaner.resolvePreferredSunshinePath(
            fallbackPath: fakeOfficial.path,
            homeDirectoryURL: fakeHome,
            environment: [HostSunshineOrphanCleaner.customPathEnvironmentKey: fakeEnvCustom.path]
        ),
        fakeEnvCustom.path,
        "Host 侧环境变量 SCREENCLIP_SUNSHINE_PATH 必须拥有最高优先级"
    )
    let forbiddenHomePrefix = "/" + "Users" + "/"
    for file in hostFiles + helperFiles {
        let content = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        expect(!content.contains(forbiddenHomePrefix), "\(file.lastPathComponent) 严禁硬编码个人主目录前缀")
    }
    let coordPath = hostDir.appendingPathComponent("RemoteControlCoordinator.swift").path
    let coordContent = (try? String(contentsOfFile: coordPath, encoding: .utf8)) ?? ""
    let orphanCallCount = coordContent.components(separatedBy: "HostSunshineOrphanCleaner.terminateManagedSunshineIfOrphaned").count - 1
    expect(orphanCallCount >= 4, "RemoteControlCoordinator 必须在 startRemoteControl / stop / emergencyStop / handleHelperTerminated 均接入孤儿 Sunshine 清理（当前 \(orphanCallCount) 处）")

    // 方案 A 稳定路径护栏：
    // - InputInjector 必须统一回归 .privateState 原生 ⌃←/⌃→，严禁调用私有 CGSManagedDisplaySetCurrentSpace / CGSHideSpaces / CGSShowSpaces
    // - OfficeCompanionServer 不再激活软件黑色隐私窗 PrivacyBlackoutWindowController
    let injectorPath = helperDir.appendingPathComponent("InputInjector.swift").path
    let injectorContent = (try? String(contentsOfFile: injectorPath, encoding: .utf8)) ?? ""
    expect(!injectorContent.contains("CGSManagedDisplaySetCurrentSpace"), "方案 A 下 InputInjector 严禁调用私有 CGSManagedDisplaySetCurrentSpace")
    expect(!injectorContent.contains("CGSHideSpaces"), "方案 A 下 InputInjector 严禁调用私有 CGSHideSpaces")
    expect(!injectorContent.contains("CGSShowSpaces"), "方案 A 下 InputInjector 严禁调用私有 CGSShowSpaces")
    expect(injectorContent.contains(".privateState"), "InputInjector 必须使用独立 .privateState 投递原生 ⌃←/⌃→")

    let serverPath = helperDir.appendingPathComponent("OfficeCompanionServer.swift").path
    let serverContent = (try? String(contentsOfFile: serverPath, encoding: .utf8)) ?? ""
    expect(!serverContent.contains("PrivacyBlackoutWindowController"), "方案 A 下 OfficeCompanionServer 不再弹出软件黑色隐私窗")

    let displayAndPrivacy = (try? String(contentsOfFile: helperDir.appendingPathComponent("DisplayAndPrivacy.swift").path, encoding: .utf8)) ?? ""
    expect(displayAndPrivacy.contains("readBrightnessWithRetryLocked"), "Arm64DDCController 必须具备切分辨率重握手期有界退避重试 readBrightnessWithRetryLocked")
    expect(displayAndPrivacy.contains("HeadlessVirtualDisplayController"), "DisplayAndPrivacy 必须提供 HeadlessVirtualDisplayController 自动虚拟横屏兜底")
    expect(displayAndPrivacy.contains("acquirePreventSystemSleep"), "LockAndPowerHelper 必须提供待命防系统休眠断言 acquirePreventSystemSleep")
    expect(displayAndPrivacy.contains("performHardwareScreenUnlock"), "LockAndPowerHelper 必须内置免 root 硬件锁屏解锁引擎")
    expect(!displayAndPrivacy.contains("keyCodeEscape"), "硬件锁屏解锁严禁发送 Escape 键（锁屏按 Esc 会直接熄屏）")

    let sunshineMgrCode = (try? String(contentsOfFile: helperDir.appendingPathComponent("SunshineManager.swift").path, encoding: .utf8)) ?? ""
    expect(sunshineMgrCode.contains("address_family = both"), "SunshineManager 必须写入 address_family = both 支持 IPv6 双栈")

    let settingsWindowCode = (try? String(contentsOfFile: hostDir.appendingPathComponent("RemoteControlSettingsWindow.swift").path, encoding: .utf8)) ?? ""
    expect(!settingsWindowCode.contains("Tailscale"), "新版远控面板不得残留旧版 Tailscale 文案")

    // 过期黑幕与私有 CGS 死代码清零门禁
    for file in hostFiles + helperFiles {
        let content = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        expect(!content.contains("PrivacyBlackoutWindowController"), "\(file.lastPathComponent) 不应残留已退役的 PrivacyBlackoutWindowController")
        expect(!content.contains("HostPrivacyBlackoutController"), "\(file.lastPathComponent) 不应残留已退役的 HostPrivacyBlackoutController")
        expect(!content.contains("SpaceSwitchPlanner"), "\(file.lastPathComponent) 不应残留已退役的 SpaceSwitchPlanner")
        expect(!content.contains("FocusWindowSelector"), "\(file.lastPathComponent) 不应残留已退役的 FocusWindowSelector")
    }

    let vBridgeHeader = (try? String(contentsOfFile: helperDir.appendingPathComponent("VirtualDisplayBridge.h").path, encoding: .utf8)) ?? ""
    expect(vBridgeHeader.contains("activateHeadlessLandscapeHiDPIWithWidth"), "VirtualDisplayBridge.h 必须声明 activateHeadlessLandscapeHiDPIWithWidth")

    // 清理护栏：确认已彻底移除无效的 RemoteCursorHider 与 /api/cursor，绝不触碰 Mac 本地光标显示状态
    for file in helperFiles {
        let content = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        expect(!content.contains("RemoteCursorHider"), "\(file.lastPathComponent) 不应残留 RemoteCursorHider")
        expect(!content.contains("/api/cursor"), "\(file.lastPathComponent) 不应残留 /api/cursor")
        expect(!content.contains("CGDisplayHideCursor"), "\(file.lastPathComponent) 严禁触碰 CGDisplayHideCursor")
    }

    // 纯亮度单通道 DDC 安全护栏：Helper 与 Host 的 DDC 控制器绝不能写入对比度(0x12)或 RGB 增益(0x16/0x18/0x1A)
    let restorerCode = (try? String(contentsOfFile: hostDir.appendingPathComponent("RemoteDisplayRestorer.swift").path, encoding: .utf8)) ?? ""
    for forbidden in ["vcp: 0x12", "vcp: 0x16", "vcp: 0x18", "vcp: 0x1A", "setVCP(0x12", "setVCP(0x16", "setVCP(0x18", "setVCP(0x1A", "setContrast("] {
        expect(!displayAndPrivacy.contains(forbidden), "DisplayAndPrivacy.swift 严禁触碰非亮度通道：\(forbidden)")
        expect(!restorerCode.contains(forbidden), "RemoteDisplayRestorer.swift 严禁触碰非亮度通道：\(forbidden)")
    }
}

// MARK: - 8. HostDDCController 纯亮度单通道（VCP 0x10）+ 写后 120ms 回读验证与退避重试测试

private func testHostDDCSingleChannelAndVerify() {
    var liveBrightness = 68
    var writtenVCPs: [UInt8] = []
    var readVCPs: [UInt8] = []
    var sleepCalls: [UInt32] = []
    var writeCount = 0
    var resolveCount = 0

    let ddc = HostDDCController(transport: HostDDCTransport(
        resolveService: {
            resolveCount += 1
            return NSObject()
        },
        readVCP: { _, vcp in
            readVCPs.append(vcp)
            guard vcp == 0x10 else { return nil }
            return (liveBrightness, 100)
        },
        writeVCP: { _, vcp, val in
            writtenVCPs.append(vcp)
            guard vcp == 0x10 else { return false }
            writeCount += 1
            // 第 1 次恢复故意漏包（不更新 liveBrightness），第 2 次生效且落在 ±1 容差内
            if val == 68 && writeCount == 2 {
                return true
            }
            liveBrightness = (val == 68) ? 67 : Int(val)
            return true
        },
        sleepMicroseconds: { us in
            sleepCalls.append(us)
        }
    ))

    expectEqual(ddc.readBrightness(), 68, "HostDDCController 应正确读取 VCP 0x10 亮度")
    expect(ddc.dimToZero(), "HostDDCController.dimToZero 应通过 120ms 回读验证成功")
    expectEqual(liveBrightness, 0, "压暗后当前亮度应为 0")
    expect(sleepCalls.contains(120_000), "写入后必须等待 120ms 再回读验证")

    let resolveBeforeRestore = resolveCount
    let restored = ddc.restoreDisplayDDC(
        brightness: 68,
        contrast: 50,
        redGain: 50,
        greenGain: 50,
        blueGain: 50,
        didSwitchMode: false
    )
    expect(restored, "restoreDisplayDDC 第 1 次漏包后应自动清缓存重试并在 ±1 容差内恢复成功")
    expect(resolveCount > resolveBeforeRestore, "漏包重试时必须清空缓存重新解析 IOAVService")
    expectEqual(liveBrightness, 67, "回读值 67 应在目标 68 的 ±1 容差内通过校验")
    expect(writtenVCPs.allSatisfy { $0 == 0x10 } && !writtenVCPs.isEmpty, "HostDDCController 严禁向除 0x10 外的任何 VCP 写入")
    expect(readVCPs.allSatisfy { $0 == 0x10 } && !readVCPs.isEmpty, "HostDDCController 严禁向除 0x10 外的任何 VCP 读取")
}

// MARK: - 9. 零紫点待命配置向后兼容、CLI 参数与面板待命/虚拟横屏状态渲染测试

@MainActor
private func testStandbyConfigArgsAndPanelStates() {
    // 1) 旧版 remote-config.json 缺省新字段平滑兼容
    let legacyJSON = """
    {"companionPort":19450,"autoLaunchSunshine":true,"defaultDDCDim":false,"defaultBlackout":false,"standbyMode":"off"}
    """
    if let decoded = try? JSONDecoder().decode(RemoteControlConfig.self, from: Data(legacyJSON.utf8)) {
        expectEqual(decoded.lightweightStandbyEnabled, false, "旧版配置缺省 lightweightStandbyEnabled 应默认 false")
        expectEqual(decoded.preventSystemSleepInStandby, true, "旧版配置缺省 preventSystemSleepInStandby 应默认 true")
        expectEqual(decoded.lockAndSleepOnDisconnect, true, "旧版配置缺省 lockAndSleepOnDisconnect 应默认 true")
    } else {
        expect(false, "旧版 RemoteControlConfig JSON 解码失败")
    }

    // 2) 新字段往返序列化
    let modern = RemoteControlConfig(
        companionPort: 19450,
        autoLaunchSunshine: true,
        defaultDDCDim: false,
        defaultBlackout: false,
        standbyMode: .off,
        lightweightStandbyEnabled: true,
        preventSystemSleepInStandby: false,
        lockAndSleepOnDisconnect: false
    )
    if let encoded = try? JSONEncoder().encode(modern),
       let roundTrip = try? JSONDecoder().decode(RemoteControlConfig.self, from: encoded) {
        expectEqual(roundTrip, modern, "RemoteControlConfig 待命与自动锁屏新字段应完整往返编解码")
    } else {
        expect(false, "RemoteControlConfig 新字段编解码失败")
    }

    // 3) Helper 待命与退出自动锁屏 CLI 参数构造
    let standbyArgs = RemoteControlCoordinator.companionHelperArguments(
        port: 19450,
        token: "ABCD1234",
        ipcSocketPath: "/tmp/test.sock",
        restoreStatePath: "/tmp/restore.json",
        standby: true,
        preventSystemSleep: true,
        lockOnDisconnect: true
    )
    expect(standbyArgs.contains("--standby"), "待命模式启动参数必须包含 --standby")
    expect(standbyArgs.contains("--prevent-system-sleep"), "开启防休眠时启动参数必须包含 --prevent-system-sleep")
    expect(standbyArgs.contains("--lock-on-disconnect"), "开启退出锁屏时启动参数必须包含 --lock-on-disconnect")

    let normalArgs = RemoteControlCoordinator.companionHelperArguments(
        port: 19450,
        token: "ABCD1234",
        ipcSocketPath: "/tmp/test.sock",
        restoreStatePath: "/tmp/restore.json",
        lockOnDisconnect: false
    )
    expect(!normalArgs.contains("--standby"), "非待命启动参数不应包含 --standby")
    expect(normalArgs.contains("--no-lock-on-disconnect"), "关闭退出锁屏时启动参数必须包含 --no-lock-on-disconnect")

    // 4) 面板零紫点待命态 & 虚拟横屏兜底态视图渲染冒烟
    let standbyState = RemoteControlPanelWindow.ViewState(
        isRunning: true,
        lanIP: "192.168.1.88",
        publicIPv6: "2001:db8::88",
        companionPort: 19450,
        companionToken: "ABCD1234",
        sunshineInstalled: true,
        sunshineRunning: false,
        standbyModeEnabled: true,
        preventSystemSleepInStandby: true,
        lockAndSleepOnDisconnect: true,
        headlessVirtualActive: false,
        onlineDisplayCount: 1
    )
    let panel = RemoteControlPanelWindow(state: standbyState)
    expect(panel.isMovableByWindowBackground, "面板应保持可拖动")
    expect(!panel.isPairingSectionExpanded, "待命正常态首次配对区域默认应折叠")

    let headlessState = RemoteControlPanelWindow.ViewState(
        isRunning: true,
        lanIP: "192.168.1.88",
        publicIPv6: nil,
        companionPort: 19450,
        companionToken: "ABCD1234",
        sunshineInstalled: true,
        sunshineRunning: true,
        standbyModeEnabled: true,
        preventSystemSleepInStandby: true,
        lockAndSleepOnDisconnect: true,
        headlessVirtualActive: true,
        onlineDisplayCount: 0
    )
    panel.apply(state: headlessState)
    panel.orderOut(nil)

    // 5) 零紫点待命空闲态停用 Esc×3 监听、活跃远控态自动启用监听的纯判定矩阵
    expect(
        !RemoteControlCoordinator.shouldArmEmergencyExit(
            helperRunning: false,
            standbyModeEnabled: false,
            sunshineRunning: false,
            headlessVirtualActive: false,
            hasPendingRestoreBaseline: true
        ),
        "Helper 未运行时不应启用 Esc×3 监听"
    )
    expect(
        !RemoteControlCoordinator.shouldArmEmergencyExit(
            helperRunning: true,
            standbyModeEnabled: true,
            sunshineRunning: false,
            headlessVirtualActive: false,
            hasPendingRestoreBaseline: false
        ),
        "零紫点待命空闲态（无串流、无虚拟屏、无未还原基线）必须停用 Esc×3 监听，杜绝日常办公按 Esc 弹窗"
    )
    expect(
        RemoteControlCoordinator.shouldArmEmergencyExit(
            helperRunning: true,
            standbyModeEnabled: true,
            sunshineRunning: true,
            headlessVirtualActive: false,
            hasPendingRestoreBaseline: false
        ),
        "待命被手机唤醒（sunshineRunning=true）时必须立即启用 Esc×3 监听"
    )
    expect(
        RemoteControlCoordinator.shouldArmEmergencyExit(
            helperRunning: true,
            standbyModeEnabled: true,
            sunshineRunning: false,
            headlessVirtualActive: true,
            hasPendingRestoreBaseline: false
        ),
        "无头虚拟横屏激活时必须立即启用 Esc×3 监听"
    )
    expect(
        RemoteControlCoordinator.shouldArmEmergencyExit(
            helperRunning: true,
            standbyModeEnabled: true,
            sunshineRunning: false,
            headlessVirtualActive: false,
            hasPendingRestoreBaseline: true
        ),
        "存在尚未还原的显示/亮度基线时必须启用 Esc×3 监听守住 GREEN_LOCK-1"
    )
    expect(
        RemoteControlCoordinator.shouldArmEmergencyExit(
            helperRunning: true,
            standbyModeEnabled: false,
            sunshineRunning: false,
            headlessVirtualActive: false,
            hasPendingRestoreBaseline: false
        ),
        "非待命直连模式必须启用 Esc×3 监听"
    )
}

@MainActor
private func testColdStartRestoreAndStandbyDecoupling() {
    let dir = makeTempDir("sc-coldstart-decouple")
    defer { try? FileManager.default.removeItem(at: dir) }

    let restoreFile = dir.appendingPathComponent("remote-restore-state.json")
    let store = RemoteRestoreStateStore(fileURL: restoreFile)
    let baseline = RemoteRestoreBaseline(
        displayID: 3,
        originalMode: RemoteDisplayModeSpec(width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 120.0, isHiDPI: true),
        originalDDCBrightness: 55,
        standbyMode: .off
    )
    expect((try? store.recordBaselineIfAbsent(baseline))?.created == true, "冷启动测试应成功写入残留基线")
    expect(store.pendingColdStartBaseline() != nil, "冷启动应检测到 pendingColdStartBaseline")

    // 1) 存在残留基线 + lightweightStandbyEnabled=true + 分辨率与 DDC 均成功：清基线且仍自动拉起待命（不再互斥）
    let okPlan = RemoteControlCoordinator.planColdStartAfterRestore(
        hadPendingBaseline: true,
        resolutionRestoredOK: true,
        ddcRestoredOK: true,
        lightweightStandbyEnabled: true,
        helperExecutableAvailable: true
    )
    expect(okPlan.shouldClearBaseline, "冷启动分辨率与 DDC 均确认成功时应清理残留基线")
    expect(okPlan.shouldLaunchLightweightStandby, "冷启动命中残留基线并恢复后，仍必须按 lightweightStandbyEnabled 自动拉起零紫点待命")

    // 2) 存在残留基线 + DDC 还原失败：严守 GREEN_LOCK-1 保留基线不误删，同时仍自动拉起零紫点待命防外网失联
    let ddcFailPlan = RemoteControlCoordinator.planColdStartAfterRestore(
        hadPendingBaseline: true,
        resolutionRestoredOK: true,
        ddcRestoredOK: false,
        lightweightStandbyEnabled: true,
        helperExecutableAvailable: true
    )
    expect(!ddcFailPlan.shouldClearBaseline, "DDC 还原失败时严守 GREEN_LOCK-1 绝不可误删磁盘基线")
    expect(ddcFailPlan.shouldLaunchLightweightStandby, "DDC 还原失败保留基线期间，仍应拉起零紫点待命避免崩溃重启后外网失联")
    if ddcFailPlan.shouldClearBaseline {
        store.clear()
    }
    expect(FileManager.default.fileExists(atPath: restoreFile.path), "模拟 DDC 失败后磁盘上的 remote-restore-state.json 必须依然存在")

    // 3) 分辨率还原失败同样绝不可误删基线
    let resFailPlan = RemoteControlCoordinator.planColdStartAfterRestore(
        hadPendingBaseline: true,
        resolutionRestoredOK: false,
        ddcRestoredOK: true,
        lightweightStandbyEnabled: true,
        helperExecutableAvailable: true
    )
    expect(!resFailPlan.shouldClearBaseline, "分辨率还原失败时严禁删除基线")
    expect(resFailPlan.shouldLaunchLightweightStandby, "分辨率还原失败时仍可拉起零紫点待命")

    // 4) 最终全部确认成功后再清理磁盘基线
    if okPlan.shouldClearBaseline {
        store.clear()
    }
    expect(!FileManager.default.fileExists(atPath: restoreFile.path), "确认还原成功并清理后磁盘基线应被移除")

    // 5) 未开启待命或缺少 Helper 时不拉起待命
    let disabledPlan = RemoteControlCoordinator.planColdStartAfterRestore(
        hadPendingBaseline: false,
        resolutionRestoredOK: true,
        ddcRestoredOK: true,
        lightweightStandbyEnabled: false,
        helperExecutableAvailable: true
    )
    expect(!disabledPlan.shouldLaunchLightweightStandby, "未开启 lightweightStandbyEnabled 时不应自动拉起待命")
    let missingHelperPlan = RemoteControlCoordinator.planColdStartAfterRestore(
        hadPendingBaseline: true,
        resolutionRestoredOK: true,
        ddcRestoredOK: true,
        lightweightStandbyEnabled: true,
        helperExecutableAvailable: false
    )
    expect(!missingHelperPlan.shouldLaunchLightweightStandby, "未找到 Helper 可执行文件时不应尝试拉起待命")
}

// MARK: - 测试入口

@main
struct RemoteControlTestRunner {
    static func main() {
        MainActor.assumeIsolated {
            testRestoreStateStore()
            testTripleEscapeDetector()
            testConfigTokenAndNetworkHelper()
            testRealUnixSocketIPC()
            testSafePasterNoClipboardPollution()
            testControlPanelWindowSmoke()
            testStaticArchitectureGuardrails()
            testHostDDCSingleChannelAndVerify()
            testStandbyConfigArgsAndPanelStates()
            testColdStartRestoreAndStandbyDecoupling()

            if failureCount > 0 {
                fputs("RemoteControlTests FAILED: \(failureCount)/\(assertionCount) assertions failed.\n", stderr)
                exit(1)
            }
            print("RemoteControlTests PASSED (\(assertionCount) assertions).")
        }
    }
}
