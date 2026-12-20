import AppKit
import CoreAudio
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

private final class MockDDCBox: @unchecked Sendable {
    private let lock = NSLock()
    var supported = true
    var brightness = 50
    var volume = 40
    var muteVCPValue = 2 // 1 = 静音, 2 = 取消静音
    var volumeSupported = true
    var muteSupported = true
    var writtenLog: [(vcp: UInt8, value: UInt16)] = []
    var readLog: [UInt8] = []

    func makeTransport() -> ExternalDDCTransport {
        ExternalDDCTransport(
            resolveService: { [weak self] in
                guard let self else { return nil }
                self.lock.lock()
                defer { self.lock.unlock() }
                return self.supported ? NSObject() : nil
            },
            readVCP: { [weak self] _, vcp in
                guard let self else { return nil }
                self.lock.lock()
                defer { self.lock.unlock() }
                self.readLog.append(vcp)
                switch vcp {
                case 0x10:
                    return (self.brightness, 100)
                case 0x62:
                    return self.volumeSupported ? (self.volume, 100) : nil
                case 0x8D:
                    return self.muteSupported ? (self.muteVCPValue, 2) : nil
                default:
                    return nil
                }
            },
            writeVCP: { [weak self] _, vcp, value in
                guard let self else { return false }
                self.lock.lock()
                defer { self.lock.unlock() }
                self.writtenLog.append((vcp, value))
                switch vcp {
                case 0x10:
                    self.brightness = Int(value)
                    return true
                case 0x62:
                    guard self.volumeSupported else { return false }
                    self.volume = Int(value)
                    return true
                case 0x8D:
                    guard self.muteSupported else { return false }
                    self.muteVCPValue = Int(value)
                    return true
                default:
                    return false
                }
            }
        )
    }

    func snapshotWrites() -> [(vcp: UInt8, value: UInt16)] {
        lock.lock()
        defer { lock.unlock() }
        return writtenLog
    }

    func snapshotReads() -> [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        return readLog
    }

    func clearLogs() {
        lock.lock()
        writtenLog.removeAll()
        readLog.removeAll()
        lock.unlock()
    }
}

private func makeIsolatedDefaults() -> (defaults: UserDefaults, suiteName: String) {
    let suite = "com.local.screenclip.displaycontrol.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return (defaults, suite)
}

// MARK: - 1. VCP 硬白名单拦截测试（GREEN_LOCK-1）

private func testVCPHardWhitelist() {
    let mock = MockDDCBox()
    let service = ExternalDDCService(transport: mock.makeTransport())

    // 严禁写入对比度(0x12)、RGB增益(0x16/0x18/0x1A)及任意非白名单 VCP
    let forbiddenVCPs: [UInt8] = [0x04, 0x05, 0x12, 0x14, 0x16, 0x18, 0x1A, 0x60, 0xD6, 0xFF]
    for badVCP in forbiddenVCPs {
        expectEqual(SafeDisplayVCP.isAllowed(badVCP), false, "VCP 0x\(String(badVCP, radix: 16)) 不应在白名单内")
        expectEqual(service.writeRawVCP(badVCP, value: 0), false, "非白名单 VCP 0x\(String(badVCP, radix: 16)) 写入必须硬拒绝")
        expect(service.readRawVCP(badVCP) == nil, "非白名单 VCP 0x\(String(badVCP, radix: 16)) 读取必须硬拒绝")
    }
    expect(mock.snapshotWrites().isEmpty, "被白名单拦截的写入绝不能向下游 I2C 传输层发包")
    expect(mock.snapshotReads().isEmpty, "被白名单拦截的读取绝不能向下游 I2C 传输层发包")

    // 白名单 0x10 / 0x62 / 0x8D 合法读写与边界钳位
    expectEqual(service.setBrightness(135), true, "写亮度应成功并钳位到 100")
    expectEqual(mock.brightness, 100, "亮度超过 100 应钳位为 100")
    expectEqual(service.setBrightness(-5), true, "写负亮度应钳位为 0")
    expectEqual(mock.brightness, 0, "负亮度应钳位为 0")
    expectEqual(service.setBrightness(68), true, "写亮度 68 应成功")
    expectEqual(service.readBrightness(), 68, "回读亮度应为 68")

    expectEqual(service.setVolume(77), true, "写音量 77 应成功")
    expectEqual(service.readVolume(), 77, "回读音量应为 77")

    expectEqual(service.writeRawVCP(0x8D, value: 0), false, "0x8D 静音 VCP 非法值 0 必须拒绝")
    expectEqual(service.writeRawVCP(0x8D, value: 3), false, "0x8D 静音 VCP 非法值 3 必须拒绝")
    expectEqual(service.setMuted(true), true, "0x8D 写入静音(1)并回读校验应成功")
    expectEqual(mock.muteVCPValue, 1, "静音应写入 VCP 0x8D = 1")
    expectEqual(service.readMuted(), true, "回读静音状态应为 true")
    expectEqual(service.setMuted(false), true, "0x8D 写入取消静音(2)并回读校验应成功")
    expectEqual(mock.muteVCPValue, 2, "取消静音应写入 VCP 0x8D = 2")
    expectEqual(service.readMuted(), false, "回读静音状态应为 false")

    let allWritten = mock.snapshotWrites()
    expect(allWritten.allSatisfy { SafeDisplayVCP.isAllowed($0.vcp) }, "所有发出的底层 I2C 写包都必须属于 {0x10, 0x62, 0x8D}")
}

// MARK: - 2. CoreAudio 智能音频路由测试

private func testCoreAudioSmartRouting() {
    // DisplayPort / HDMI 外接屏且无原生软件音量 -> 走 DDC
    let dpMonitor = AudioOutputDeviceDescriptor(
        name: "P275MV",
        transportType: kAudioDeviceTransportTypeDisplayPort,
        hasNativeVolumeControl: false
    )
    expectEqual(CoreAudioOutputRouter.classify(dpMonitor), .externalDisplayDDC, "DisplayPort 无原生音量显示器必须走 DDC 音量")

    let hdmiMonitor = AudioOutputDeviceDescriptor(
        name: "HDMI Monitor",
        transportType: kAudioDeviceTransportTypeHDMI,
        hasNativeVolumeControl: false
    )
    expectEqual(CoreAudioOutputRouter.classify(hdmiMonitor), .externalDisplayDDC, "HDMI 无原生音量显示器必须走 DDC 音量")

    // 若外接屏本身具备原生软件音量 -> 放行原生 macOS
    let dpWithNativeVol = AudioOutputDeviceDescriptor(
        name: "Studio Display",
        transportType: kAudioDeviceTransportTypeDisplayPort,
        hasNativeVolumeControl: true
    )
    expectEqual(CoreAudioOutputRouter.classify(dpWithNativeVol), .nativeMacOS, "自带原生软件音量的显示器必须放行原生 macOS")

    // AirPods / 蓝牙耳机 / 内置扬声器 / USB 声卡 -> 一律原生放行，绝不劫持
    let airPods = AudioOutputDeviceDescriptor(
        name: "AirPods Pro",
        transportType: kAudioDeviceTransportTypeBluetooth,
        hasNativeVolumeControl: true
    )
    expectEqual(CoreAudioOutputRouter.classify(airPods), .nativeMacOS, "蓝牙耳机 AirPods 必须放行原生 macOS")

    let btNoVolFlag = AudioOutputDeviceDescriptor(
        name: "Bluetooth Speaker",
        transportType: kAudioDeviceTransportTypeBluetooth,
        hasNativeVolumeControl: false
    )
    expectEqual(CoreAudioOutputRouter.classify(btNoVolFlag), .nativeMacOS, "蓝牙传输类型绝不能误走显示器 DDC")

    let builtIn = AudioOutputDeviceDescriptor(
        name: "MacBook Pro Speakers",
        transportType: kAudioDeviceTransportTypeBuiltIn,
        hasNativeVolumeControl: true
    )
    expectEqual(CoreAudioOutputRouter.classify(builtIn), .nativeMacOS, "Mac 内置扬声器必须放行原生 macOS")

    let usbDac = AudioOutputDeviceDescriptor(
        name: "USB Audio DAC",
        transportType: kAudioDeviceTransportTypeUSB,
        hasNativeVolumeControl: false
    )
    expectEqual(CoreAudioOutputRouter.classify(usbDac), .nativeMacOS, "USB 声卡必须放行原生 macOS")

    expectEqual(CoreAudioOutputRouter.classify(nil), .nativeMacOS, "未知设备安全放行原生 macOS")
}

// MARK: - 3. 亮度/音量步进、Option+Shift 精调、静音态按音量+自动取消静音测试

@MainActor
private func testMediaKeySteppingAndMuteRecovery() {
    let mock = MockDDCBox()
    mock.brightness = 50
    mock.volume = 30
    mock.muteVCPValue = 2
    let service = ExternalDDCService(transport: mock.makeTransport())
    let (defaults, suite) = makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }

    var currentRoute: AudioVolumeRoutingMode = .externalDisplayDDC
    var hudEvents: [MediaKeyHUDFeedback] = []

    let manager = DisplayControlManager(
        ddcService: service,
        userDefaults: defaults,
        writeDebounceSeconds: 0.0,
        installSystemHooks: false,
        audioRoutingProvider: { currentRoute },
        externalDisplayNameProvider: { "P275MV" },
        accessibilityProvider: { true }
    )
    manager.onShowHUD = { fb, _ in hudEvents.append(fb) }
    manager.applyProbedSnapshot(service.probeSnapshot(), externalDisplayName: "P275MV")

    // 常规亮度步进 +6 / -6
    expectEqual(
        manager.handleMediaKeyEvent(keyCode: DisplayControlManager.nxKeyBrightnessUp, isKeyDown: true, isFineStep: false),
        .consumed(.brightness(56)),
        "常规亮度+应增加 6（50 -> 56）"
    )
    expectEqual(
        manager.handleMediaKeyEvent(keyCode: DisplayControlManager.nxKeyBrightnessUp, isKeyDown: false, isFineStep: false),
        .consumeOnly,
        "亮度 keyUp 应消费但不重复步进"
    )
    expectEqual(
        manager.handleMediaKeyEvent(keyCode: DisplayControlManager.nxKeyBrightnessDown, isKeyDown: true, isFineStep: true),
        .consumed(.brightness(55)),
        "Option+Shift 精调亮度-应减少 1（56 -> 55）"
    )

    // 边界钳位：压到 0 和拉到 100
    manager.setBrightnessFromUI(2)
    expectEqual(
        manager.handleMediaKeyEvent(keyCode: DisplayControlManager.nxKeyBrightnessDown, isKeyDown: true, isFineStep: false),
        .consumed(.brightness(0)),
        "亮度下限必须钳位为 0"
    )
    manager.setBrightnessFromUI(98)
    expectEqual(
        manager.handleMediaKeyEvent(keyCode: DisplayControlManager.nxKeyBrightnessUp, isKeyDown: true, isFineStep: false),
        .consumed(.brightness(100)),
        "亮度上限必须钳位为 100"
    )

    // 音频路由为蓝牙/内置时：音量与静音键必须 100% 放行，亮度键依然接管
    currentRoute = .nativeMacOS
    expectEqual(
        manager.handleMediaKeyEvent(keyCode: DisplayControlManager.nxKeySoundUp, isKeyDown: true, isFineStep: false),
        .passThrough,
        "原生可调音频输出（如 AirPods/内置扬声器）下音量+必须放行"
    )
    expectEqual(
        manager.handleMediaKeyEvent(keyCode: DisplayControlManager.nxKeyMute, isKeyDown: true, isFineStep: false),
        .passThrough,
        "原生可调音频输出下静音键必须放行"
    )
    expectEqual(
        manager.handleMediaKeyEvent(keyCode: DisplayControlManager.nxKeyBrightnessDown, isKeyDown: true, isFineStep: false),
        .consumed(.brightness(94)),
        "蓝牙音频下外接屏亮度键仍应正常接管"
    )

    // 切回 DisplayPort 外接屏音频：静音 -> 按音量+ 自动取消静音并升 1 格
    currentRoute = .externalDisplayDDC
    mock.clearLogs()
    expectEqual(
        manager.handleMediaKeyEvent(keyCode: DisplayControlManager.nxKeyMute, isKeyDown: true, isFineStep: false),
        .consumed(.volume(30, muted: true)),
        "按静音键应切入静音态"
    )
    manager.flushPendingWritesForTesting()
    expectEqual(mock.muteVCPValue, 1, "静音态应写入 0x8D = 1")

    mock.clearLogs()
    expectEqual(
        manager.handleMediaKeyEvent(keyCode: DisplayControlManager.nxKeySoundUp, isKeyDown: true, isFineStep: false),
        .consumed(.volume(36, muted: false)),
        "静音态按音量+必须自动取消静音并升 1 格（30 -> 36）"
    )
    manager.flushPendingWritesForTesting()
    expectEqual(mock.muteVCPValue, 2, "静音态按音量+后必须写 0x8D = 2 取消静音")
    expectEqual(mock.volume, 36, "静音态按音量+后音量必须升至 36")
    let seq = mock.snapshotWrites()
    expect(seq.count >= 2 && seq[0].vcp == 0x8D && seq[0].value == 2 && seq[1].vcp == 0x62 && seq[1].value == 36,
           "静音态按音量+应先发取消静音 0x8D=2 再发音量 0x62=36")

    // Option+Shift 精调音量 -1
    expectEqual(
        manager.handleMediaKeyEvent(keyCode: DisplayControlManager.nxKeySoundDown, isKeyDown: true, isFineStep: true),
        .consumed(.volume(35, muted: false)),
        "Option+Shift 精调音量-应减少 1（36 -> 35）"
    )
    expect(!hudEvents.isEmpty, "媒体键操作应触发 HUD 回调")
}

// MARK: - 4. MonitorControl 共存检测与自动让键/接管测试

@MainActor
private func testMonitorControlCoexistence() {
    expect(MonitorControlDetector.isMonitorControlApplication(bundleIdentifier: "me.guillaumeb.MonitorControl", localizedName: nil), "应识别 me.guillaumeb.MonitorControl")
    expect(MonitorControlDetector.isMonitorControlApplication(bundleIdentifier: "app.monitorcontrol.MonitorControl", localizedName: nil), "应识别 app.monitorcontrol.MonitorControl")
    expect(MonitorControlDetector.isMonitorControlApplication(bundleIdentifier: nil, localizedName: "MonitorControl"), "应识别进程名 MonitorControl")
    expect(!MonitorControlDetector.isMonitorControlApplication(bundleIdentifier: "com.local.screenclip", localizedName: "截图助手"), "不应误识别截图助手本身")

    let mock = MockDDCBox()
    let service = ExternalDDCService(transport: mock.makeTransport())
    let (defaults, suite) = makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }

    let manager = DisplayControlManager(
        ddcService: service,
        userDefaults: defaults,
        writeDebounceSeconds: 0.0,
        installSystemHooks: false,
        audioRoutingProvider: { .externalDisplayDDC },
        externalDisplayNameProvider: { "P275MV" },
        accessibilityProvider: { true }
    )
    manager.applyProbedSnapshot(service.probeSnapshot(), externalDisplayName: "P275MV")

    // MonitorControl 运行中：自动暂让所有键盘按键，但菜单栏滑块依然正常可用！
    manager.setMonitorControlRunning(true)
    expectEqual(manager.snapshot.monitorControlRunning, true, "状态应标记 monitorControlRunning=true")
    expectEqual(manager.snapshot.isActivelyInterceptingKeys, false, "MonitorControl 运行时不应拦截键盘")
    expectEqual(
        manager.handleMediaKeyEvent(keyCode: DisplayControlManager.nxKeyBrightnessUp, isKeyDown: true, isFineStep: false),
        .passThrough,
        "MonitorControl 运行中亮度键必须让出放行，避免双倍步进"
    )
    expectEqual(
        manager.handleMediaKeyEvent(keyCode: DisplayControlManager.nxKeySoundUp, isKeyDown: true, isFineStep: false),
        .passThrough,
        "MonitorControl 运行中音量键必须让出放行"
    )
    manager.setBrightnessFromUI(73)
    manager.flushPendingWritesForTesting()
    expectEqual(mock.brightness, 73, "MonitorControl 运行中菜单栏滑块仍必须 100% 可用")

    // MonitorControl 退出后：立刻无感接管键盘按键！
    manager.setMonitorControlRunning(false)
    expectEqual(manager.snapshot.isActivelyInterceptingKeys, true, "MonitorControl 退出后必须自动接管键盘")
    expectEqual(
        manager.handleMediaKeyEvent(keyCode: DisplayControlManager.nxKeyBrightnessUp, isKeyDown: true, isFineStep: false),
        .consumed(.brightness(79)),
        "MonitorControl 退出后亮度键应立即生效（73 -> 79）"
    )

    // 持久化开关关闭后停止拦截并写盘
    manager.setMediaKeysEnabled(false)
    expectEqual(defaults.bool(forKey: DisplayControlManager.mediaKeysPreferenceKey), false, "开关状态必须持久化到 UserDefaults")
    expectEqual(
        manager.handleMediaKeyEvent(keyCode: DisplayControlManager.nxKeyBrightnessDown, isKeyDown: true, isFineStep: false),
        .passThrough,
        "关闭接管开关后媒体键必须放行"
    )
}

// MARK: - 5. 高频拖拽 40ms 合并防抖测试（绝不漏发最后目标值）

private func testHighFrequencyDragCoalescing() {
    let lock = NSLock()
    var flushedBrightness: [Int] = []
    var flushedVolumes: [Int] = []
    let doneSem = DispatchSemaphore(value: 0)

    let coalescer = DisplayDDCWriteCoalescer(
        debounceSeconds: 0.04,
        onFlushBrightness: { val in
            lock.lock()
            flushedBrightness.append(val)
            let hitLast = (val == 87)
            lock.unlock()
            if hitLast { doneSem.signal() }
        },
        onFlushVolume: { val in
            lock.lock()
            flushedVolumes.append(val)
            lock.unlock()
        },
        onFlushMute: { _ in }
    )

    // 模拟 20 次高频连续拖动（间隔 1ms，总耗时 ~20ms < 40ms 防抖窗）
    for step in 1...20 {
        let targetB = (step == 20) ? 87 : (step * 4)
        let targetV = (step == 20) ? 64 : (step * 3)
        coalescer.enqueueBrightness(targetB)
        coalescer.enqueueVolume(targetV)
        usleep(1_000)
    }

    let waited = doneSem.wait(timeout: .now() + 1.5)
    expect(waited == .success, "高频拖拽结束后 40ms 必须自动冲刷最后目标值")
    lock.lock()
    let bList = flushedBrightness
    let vList = flushedVolumes
    lock.unlock()

    expect(bList.count <= 2, "20 次 1ms 连续拖动应合并为 1~2 次 I2C 写入（实际 \(bList.count) 次）")
    expectEqual(bList.last, 87, "亮度最终落盘值必须严格等于最后一次目标值 87")
    expectEqual(vList.last, 64, "音量最终落盘值必须严格等于最后一次目标值 64")
}

// MARK: - 6. 菜单栏双滑块视图与毛玻璃 HUD 冒烟校验

@MainActor
private func testMenuSectionAndHUDSmoke() {
    _ = NSApplication.shared
    let mock = MockDDCBox()
    let service = ExternalDDCService(transport: mock.makeTransport())
    let (defaults, suite) = makeIsolatedDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }

    let manager = DisplayControlManager(
        ddcService: service,
        userDefaults: defaults,
        writeDebounceSeconds: 0.0,
        installSystemHooks: false,
        audioRoutingProvider: { .externalDisplayDDC },
        externalDisplayNameProvider: { "P275MV" },
        accessibilityProvider: { false }
    )
    let section = DisplayControlMenuSection(manager: manager)
    let menu = NSMenu()
    section.attachToTop(of: menu)

    // 未接外接屏/未支持 DDC 时：整组菜单项优雅隐藏，零打扰
    manager.applyProbedSnapshot(.unsupported, externalDisplayName: nil)
    expect(menu.items.allSatisfy { $0.isHidden }, "无 DDC 外接屏时菜单滑块区必须自动折叠隐藏")

    // 接入外接屏但缺辅助功能权限：显示滑块与辅助功能提示行
    manager.applyProbedSnapshot(service.probeSnapshot(), externalDisplayName: "P275MV")
    expectEqual(menu.items[0].isHidden, false, "接入 DDC 外接屏后滑块卡片必须可见")
    expectEqual(menu.items[1].isHidden, false, "未授辅助功能权限时应显示权限引导提示行")
    expectEqual(menu.items[2].isHidden, false, "接管键盘开关项必须可见")
    expectEqual(menu.items[2].state, .on, "接管键盘开关默认应为勾选状态")

    // 共存态下：不显示辅助功能冲突提示，滑块视图高度自适应
    manager.setMonitorControlRunning(true)
    expectEqual(menu.items[1].isHidden, true, "MonitorControl 运行让键态下不应重复弹辅助功能引导行")
    let heightWithHint = menu.items[0].view?.frame.height ?? 0
    manager.setMonitorControlRunning(false)
    let heightWithoutHint = menu.items[0].view?.frame.height ?? 0
    expect(heightWithHint > heightWithoutHint, "显示 MonitorControl 共存提示时卡片高度应自动扩展避免文字裁剪")

    // 收到远控 Helper 亮度变化通知时：仅刷新内存缓存与菜单滑块 UI，绝不向底层 I2C 发读写包与 Helper 撞车
    mock.clearLogs()
    manager.handleExternalBrightnessSyncNotification(brightness: 0)
    expectEqual(manager.snapshot.brightness, 0, "远控同步亮度 0 时应立即更新缓存供滑块展示")
    manager.handleExternalBrightnessSyncNotification(brightness: 15)
    expectEqual(manager.snapshot.brightness, 15, "远控同步亮度 15 时应立即更新缓存供滑块展示")
    expect(mock.snapshotWrites().isEmpty, "收到远控亮度同步通知时绝不能回写 DDC I2C")
    expect(mock.snapshotReads().isEmpty, "收到远控亮度同步通知时绝不能抢占 DDC I2C 读总线")

    // HUD 冒烟（亮度 + 音量 + 静音，不阻塞、立即隐藏清理）
    let hud = DisplayControlHUDPanel()
    hud.show(feedback: .brightness(62), displayName: "P275MV")
    hud.show(feedback: .volume(45, muted: false), displayName: "P275MV")
    hud.show(feedback: .volume(45, muted: true), displayName: "P275MV")
    hud.hideImmediately()
}

// MARK: - 入口执行

@main
struct DisplayControlTestsMain {
    static func main() {
        MainActor.assumeIsolated {
            testVCPHardWhitelist()
            testCoreAudioSmartRouting()
            testMediaKeySteppingAndMuteRecovery()
            testMonitorControlCoexistence()
            testHighFrequencyDragCoalescing()
            testMenuSectionAndHUDSmoke()

            if failureCount > 0 {
                fputs("DisplayControlTests FAILED: \(failureCount)/\(assertionCount) assertions failed.\n", stderr)
                exit(1)
            }
            print("DisplayControlTests PASSED (\(assertionCount) assertions).")
        }
    }
}
