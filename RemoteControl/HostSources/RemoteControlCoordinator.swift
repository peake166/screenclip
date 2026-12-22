import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation
import OSLog
import Speech

// MARK: - 主进程安全粘贴助手（零剪贴板历史污染，保护 PROTECT-2）

public struct RemotePasteboardBackup {
    public struct ItemEntry {
        public let representations: [(NSPasteboard.PasteboardType, Data)]
    }
    public let items: [ItemEntry]

    public static func capture(from board: NSPasteboard) -> RemotePasteboardBackup {
        let rawItems = board.pasteboardItems ?? []
        let captured = rawItems.map { item -> ItemEntry in
            let reps: [(NSPasteboard.PasteboardType, Data)] = item.types.compactMap { type in
                if type.rawValue == "org.nspasteboard.TransientType" || type.rawValue == "com.local.screenclip.history-copy" {
                    return nil
                }
                guard let data = item.data(forType: type) else { return nil }
                return (type, data)
            }
            return ItemEntry(representations: reps)
        }
        return RemotePasteboardBackup(items: captured)
    }

    public func restore(to board: NSPasteboard, ownType: NSPasteboard.PasteboardType) {
        board.clearContents()
        guard !items.isEmpty else { return }
        let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        let objects: [NSPasteboardItem] = items.compactMap { entry in
            guard !entry.representations.isEmpty else { return nil }
            let item = NSPasteboardItem()
            for (type, data) in entry.representations {
                item.setData(data, forType: type)
            }
            item.setString("", forType: transientType)
            item.setString("", forType: ownType)
            return item
        }
        if !objects.isEmpty {
            _ = board.writeObjects(objects)
        }
    }
}

@MainActor
public enum RemoteSafePaster {
    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    private static let ownHistoryType = NSPasteboard.PasteboardType("com.local.screenclip.history-copy")

    public static func performSafePaste(
        text: String,
        board: NSPasteboard = .general,
        restoreDelayNanoseconds: UInt64 = 180_000_000,
        noteInternalWrite: @MainActor @escaping () -> Void,
        dispatchCommandV: @MainActor @escaping () -> Void = defaultDispatchCommandV,
        completion: (@MainActor () -> Void)? = nil
    ) {
        guard !text.isEmpty else {
            completion?()
            return
        }

        let backup = RemotePasteboardBackup.capture(from: board)

        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setString("", forType: transientType)
        item.setString("", forType: ownHistoryType)
        board.clearContents()
        _ = board.writeObjects([item])
        noteInternalWrite()

        dispatchCommandV()

        Task { @MainActor in
            if restoreDelayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: restoreDelayNanoseconds)
            }
            backup.restore(to: board, ownType: ownHistoryType)
            noteInternalWrite()
            completion?()
        }
    }

    public static func defaultDispatchCommandV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else {
            return
        }
        let flags = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x000008)
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}

// MARK: - 主进程远控总调度器（按需托管 Sunshine + 办公伴随 Helper，绝对零 ScreenCaptureKit / WebRTC）

@MainActor
public final class RemoteControlCoordinator: NSObject {
    private let logger = Logger(subsystem: "com.local.screenclip", category: "RemoteHost")
    private let ddcQueue = DispatchQueue(label: "com.local.screenclip.remote.ddc", qos: .userInitiated)

    private let configStore: RemoteControlConfigStore
    private let restoreStore: RemoteRestoreStateStore
    private let tokenStore: HostCompanionTokenStore
    private let ddc = HostDDCController()
    private let powerAssertions = HostPowerAssertionManager()
    private let tripleEscMonitor = HostTripleEscapeMonitor()
    private let ipcServer = RemoteIPCServer()

    private var config: RemoteControlConfig
    private var companionToken: String
    private var helperProcess: Process?
    private var helperInitialized = false
    private var lastSunshinePID: Int32?
    private var lastSunshineRunning = false
    private var lastSunshinePermissionMissing = false
    private var lastAccessibilityGranted: Bool?
    private var lastDisplayPreset = "original"
    private var lastDDCDimmed = false
    private var lastDisplayBrightness: Int?
    private var lastBlackoutEnabled = false
    private var lastStandbyModeEnabled = false
    private var lastHeadlessVirtualActive = false
    private var lastOnlineDisplayCount = 1
    private var pendingLaunchAsStandby = false
    private var pendingEndReason: String?
    private var clientEndedToastShown = false

    // 菜单项引用
    private var statusMenuItem: NSMenuItem?
    private var standbyMenuItem: NSMenuItem?
    private var preventSleepMenuItem: NSMenuItem?
    private var lockOnDisconnectMenuItem: NSMenuItem?
    private var toggleRemoteItem: NSMenuItem?
    private var emergencyStopItem: NSMenuItem?

    // 面板窗口引用
    private var panelWindow: RemoteControlPanelWindow?

    // 宿主回调（由 Sources/main.swift AppDelegate 注入）
    public var onInvokeHostAction: ((_ action: String) -> Void)?
    public var onNoteInternalPasteboardWrite: (() -> Void)?
    public var onShowToast: ((_ message: String) -> Void)?

    public init(
        configStore: RemoteControlConfigStore = RemoteControlConfigStore(),
        restoreStore: RemoteRestoreStateStore = RemoteRestoreStateStore(),
        tokenStore: HostCompanionTokenStore = HostCompanionTokenStore()
    ) {
        self.configStore = configStore
        self.restoreStore = restoreStore
        self.tokenStore = tokenStore
        self.config = configStore.load()
        self.companionToken = tokenStore.loadOrCreate()
        super.init()
        wireCallbacks()
    }

    // MARK: - 菜单栏构建与生命周期入口（与 Sources/main.swift 100% 兼容）

    public func makeMenuItem() -> NSMenuItem {
        let rootItem = NSMenuItem(title: "远程控制", action: nil, keyEquivalent: "")
        let sub = NSMenu(title: "远程控制")

        let status = NSMenuItem(title: "状态：已停止", action: nil, keyEquivalent: "")
        status.isEnabled = false
        sub.addItem(status)
        statusMenuItem = status

        sub.addItem(.separator())

        let standbyItem = addSubmenuItem(sub, "零紫点远控待命（推荐）", #selector(toggleStandbyModeAction))
        standbyMenuItem = standbyItem

        let preventSleepItem = addSubmenuItem(sub, "待命期间防系统休眠断网", #selector(togglePreventSystemSleepAction))
        preventSleepMenuItem = preventSleepItem

        let lockOnDiscItem = addSubmenuItem(sub, "退出远程还原后自动锁屏并熄屏", #selector(toggleLockOnDisconnectAction))
        lockOnDisconnectMenuItem = lockOnDiscItem

        sub.addItem(.separator())

        let toggleItem = addSubmenuItem(sub, "立即开启远程…", #selector(toggleRemoteControlAction))
        toggleRemoteItem = toggleItem

        _ = addSubmenuItem(sub, "打开远程控制面板…", #selector(openControlPanelAction))

        sub.addItem(.separator())

        let stopItem = addSubmenuItem(sub, "强制关闭远程并还原显示", #selector(emergencyStopAction))
        emergencyStopItem = stopItem

        rootItem.submenu = sub
        refreshUIState()
        return rootItem
    }

    private func addSubmenuItem(_ menu: NSMenu, _ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return item
    }

    /// 冷启动恢复后决策结构（纯可测：残留基线恢复与零紫点待命自动拉起解耦，DDC/分辨率失败严守 GREEN_LOCK-1 保留基线）
    public struct ColdStartLaunchPlan: Equatable {
        public let shouldClearBaseline: Bool
        public let shouldLaunchLightweightStandby: Bool
    }

    nonisolated public static func planColdStartAfterRestore(
        hadPendingBaseline: Bool,
        resolutionRestoredOK: Bool,
        ddcRestoredOK: Bool,
        lightweightStandbyEnabled: Bool,
        helperExecutableAvailable: Bool
    ) -> ColdStartLaunchPlan {
        let shouldClear = hadPendingBaseline && resolutionRestoredOK && ddcRestoredOK
        let shouldLaunch = lightweightStandbyEnabled && helperExecutableAvailable
        return ColdStartLaunchPlan(
            shouldClearBaseline: shouldClear,
            shouldLaunchLightweightStandby: shouldLaunch
        )
    }

    /// App 启动时调用：先检查并自动恢复异常中断残留的显示/DDC 基线（仅全部确认成功才清基线），
    /// 随后仍按 lightweightStandbyEnabled 自动静默恢复零紫点待命，防止崩溃重启后外网失联。
    public func startOnLaunch() {
        // 先兜底清理上次意外崩溃可能遗留的托管 Sunshine 进程
        DispatchQueue.global(qos: .utility).async {
            HostSunshineOrphanCleaner.terminateManagedSunshineIfOrphaned(knownPID: nil)
        }

        if let pending = restoreStore.pendingColdStartBaseline() {
            logger.notice("Cold start detected residual remote-restore-state.json; restoring display \(pending.displayID)")
            powerAssertions.releaseAll()
            config.standbyMode = .off
            try? configStore.save(config)

            restoreDisplayAndDDC(baseline: pending, synchronously: false) { [weak self] resolutionOK, ddcOK in
                guard let self else { return }
                let plan = Self.planColdStartAfterRestore(
                    hadPendingBaseline: true,
                    resolutionRestoredOK: resolutionOK,
                    ddcRestoredOK: ddcOK,
                    lightweightStandbyEnabled: self.config.lightweightStandbyEnabled,
                    helperExecutableAvailable: self.resolveHelperExecutableURL() != nil
                )
                if plan.shouldClearBaseline {
                    self.restoreStore.clear()
                    self.onShowToast?("已自动还原上次异常中断前的显示与亮度设置")
                } else {
                    self.logger.warning("Cold start restore incomplete (resolutionOK=\(resolutionOK), ddcOK=\(ddcOK)); keeping baseline per GREEN_LOCK-1")
                }
                if plan.shouldLaunchLightweightStandby && self.helperProcess == nil {
                    self.launchHelperProcess(asLightweightStandby: true, openPanel: false)
                }
                self.refreshUIState()
            }
        } else {
            let plan = Self.planColdStartAfterRestore(
                hadPendingBaseline: false,
                resolutionRestoredOK: true,
                ddcRestoredOK: true,
                lightweightStandbyEnabled: config.lightweightStandbyEnabled,
                helperExecutableAvailable: resolveHelperExecutableURL() != nil
            )
            if plan.shouldLaunchLightweightStandby && helperProcess == nil {
                // 用户主动开启过「零紫点远控待命」时，冷启动自动静默恢复待命（0 录屏、0 紫点、不弹面板）
                launchHelperProcess(asLightweightStandby: true, openPanel: false)
            }
        }
        refreshUIState()
    }

    /// App 退出前同步终止 Helper 与托管 Sunshine 并精准还原显示
    public func shutdownOnAppTerminate() {
        tripleEscMonitor.stop()
        terminateHelperSynchronously()
        HostSunshineOrphanCleaner.terminateManagedSunshineIfOrphaned(knownPID: lastSunshinePID)
        ipcServer.stop()
        panelWindow?.close()
        panelWindow = nil

        if let baseline = restoreStore.load() {
            restoreDisplayAndDDC(baseline: baseline, synchronously: true)
            restoreStore.clear()
        }
        powerAssertions.releaseAll()
        resetRuntimeFlags()
    }

    // MARK: - 构造 Helper 启动参数（纯静态函数，供单测校验）

    nonisolated public static func companionHelperArguments(
        port: UInt16,
        token: String,
        ipcSocketPath: String,
        restoreStatePath: String,
        standby: Bool = false,
        preventSystemSleep: Bool = false,
        lockOnDisconnect: Bool = true
    ) -> [String] {
        var args = [
            "--companion",
            "--port", String(port),
            "--token", token,
            "--ipc-socket", ipcSocketPath,
            "--restore-state", restoreStatePath
        ]
        if standby {
            args.append("--standby")
            if preventSystemSleep {
                args.append("--prevent-system-sleep")
            }
        }
        args.append(lockOnDisconnect ? "--lock-on-disconnect" : "--no-lock-on-disconnect")
        return args
    }

    // MARK: - 菜单与面板交互

    @objc private func toggleStandbyModeAction() {
        setLightweightStandbyEnabled(!config.lightweightStandbyEnabled)
    }

    @objc private func togglePreventSystemSleepAction() {
        setPreventSystemSleepInStandby(!config.preventSystemSleepInStandby)
    }

    @objc private func toggleLockOnDisconnectAction() {
        setLockAndSleepOnDisconnect(!config.lockAndSleepOnDisconnect)
    }

    @objc private func toggleRemoteControlAction() {
        if helperProcess != nil {
            if lastStandbyModeEnabled && !lastSunshineRunning {
                startRemoteControl()
            } else {
                stopRemoteControlGracefully()
            }
        } else {
            startRemoteControl()
        }
    }

    @objc public func openControlPanelAction() {
        presentControlPanel()
    }

    @objc private func emergencyStopAction() {
        emergencyStopAndRestore(notifyMessage: "已强制关闭远程控制并还原显示")
    }

    /// 切换「零紫点远控待命（推荐）」开关并持久化
    public func setLightweightStandbyEnabled(_ enabled: Bool) {
        config.lightweightStandbyEnabled = enabled
        try? configStore.save(config)

        if enabled {
            if helperProcess == nil {
                launchHelperProcess(asLightweightStandby: true, openPanel: false)
            } else if helperInitialized {
                lastStandbyModeEnabled = true
                _ = ipcServer.send(HostToHelperMessage(
                    type: "set_standby_options",
                    standbyModeEnabled: true,
                    preventSystemSleepInStandby: config.preventSystemSleepInStandby
                ))
                onShowToast?("已开启零紫点远控待命 · 手机断开后自动回归待命")
            }
        } else {
            lastStandbyModeEnabled = false
            if helperProcess != nil {
                if !lastSunshineRunning {
                    stopRemoteControlGracefully()
                } else if helperInitialized {
                    _ = ipcServer.send(HostToHelperMessage(
                        type: "set_standby_options",
                        standbyModeEnabled: false,
                        preventSystemSleepInStandby: false
                    ))
                    onShowToast?("已关闭零紫点待命 · 本次远控断开后将彻底退出")
                }
            }
        }
        refreshUIState()
    }

    /// 切换「待命期间防系统休眠断网」开关并持久化
    public func setPreventSystemSleepInStandby(_ enabled: Bool) {
        config.preventSystemSleepInStandby = enabled
        try? configStore.save(config)
        if helperProcess != nil && helperInitialized {
            _ = ipcServer.send(HostToHelperMessage(
                type: "set_standby_options",
                standbyModeEnabled: config.lightweightStandbyEnabled,
                preventSystemSleepInStandby: enabled,
                lockAndSleepOnDisconnect: config.lockAndSleepOnDisconnect
            ))
        }
        refreshUIState()
    }

    /// 切换「退出远程还原后自动锁屏并熄屏」开关并持久化（仅手机正常断开生效，本机紧急退出绝不锁屏）
    public func setLockAndSleepOnDisconnect(_ enabled: Bool) {
        config.lockAndSleepOnDisconnect = enabled
        try? configStore.save(config)
        if helperProcess != nil && helperInitialized {
            _ = ipcServer.send(HostToHelperMessage(
                type: "set_standby_options",
                standbyModeEnabled: config.lightweightStandbyEnabled,
                preventSystemSleepInStandby: config.preventSystemSleepInStandby,
                lockAndSleepOnDisconnect: enabled
            ))
        }
        refreshUIState()
    }

    /// 开启远程控制：若 Helper 已处于零紫点待命则直接唤醒 Sunshine，否则拉起 Helper 并启动 Sunshine
    public func startRemoteControl() {
        if helperProcess != nil {
            if !lastSunshineRunning && helperInitialized {
                if HostDisplaySnapshotter.isScreenLocked() {
                    showSimpleError(
                        title: "电脑当前已锁屏",
                        detail: "Mac 当前处于锁屏状态。您可直接从手机端使用面容 ID 加密解锁并连接，或在电脑解锁后再启动。"
                    )
                    return
                }
                ensureOriginalBaselineRecorded(for: .off)
                _ = ipcServer.send(HostToHelperMessage(type: "wake_now"))
                presentControlPanel()
                onShowToast?("正在唤醒 Sunshine 视频底座…")
                return
            }
            presentControlPanel()
            return
        }

        if HostDisplaySnapshotter.isScreenLocked() {
            showSimpleError(
                title: "电脑当前已锁屏",
                detail: "Mac 当前处于锁屏状态。请先解锁电脑再启动，或平时开启「零紫点远控待命」以便手机端使用面容 ID 加密解锁。"
            )
            return
        }

        launchHelperProcess(asLightweightStandby: false, openPanel: true)
    }

    private func launchHelperProcess(asLightweightStandby: Bool, openPanel: Bool) {
        guard let helperURL = resolveHelperExecutableURL() else {
            showSimpleError(
                title: "未找到远控 Helper 组件",
                detail: "当前应用包未包含 ScreenClipRemoteHelper，请使用 SCREENCLIP_REMOTE=1 ./build.sh 重新构建。"
            )
            if asLightweightStandby {
                config.lightweightStandbyEnabled = false
                try? configStore.save(config)
                refreshUIState()
            }
            return
        }

        if !asLightweightStandby {
            ensureOriginalBaselineRecorded(for: .off)
        }
        requestSpeechRecognitionPermissionIfNeeded()

        // 启动 Helper 前先同步清理可能残留的托管 Sunshine 孤儿进程（无残留约 10ms 返回，有残留最长 0.4s）
        HostSunshineOrphanCleaner.terminateManagedSunshineIfOrphaned(knownPID: lastSunshinePID)

        let sockPath: String
        do {
            sockPath = try ipcServer.start()
        } catch {
            showSimpleError(title: "启动本地 IPC 服务失败", detail: error.localizedDescription)
            return
        }

        companionToken = tokenStore.loadOrCreate()
        let proc = Process()
        proc.executableURL = helperURL
        proc.arguments = Self.companionHelperArguments(
            port: config.companionPort,
            token: companionToken,
            ipcSocketPath: sockPath,
            restoreStatePath: restoreStore.fileURL.path,
            standby: asLightweightStandby,
            preventSystemSleep: config.preventSystemSleepInStandby,
            lockOnDisconnect: config.lockAndSleepOnDisconnect
        )

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        outPipe.fileHandleForReading.readabilityHandler = { _ = $0.availableData }
        errPipe.fileHandleForReading.readabilityHandler = { _ = $0.availableData }

        proc.terminationHandler = { [weak self, weak proc] terminated in
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor in
                guard let self, let proc else { return }
                self.handleHelperTerminated(proc, status: terminated.terminationStatus, reason: terminated.terminationReason)
            }
        }

        do {
            try proc.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            ipcServer.stop()
            showSimpleError(title: "启动远程控制伴随服务失败", detail: error.localizedDescription)
            return
        }

        helperProcess = proc
        helperInitialized = false
        pendingLaunchAsStandby = asLightweightStandby
        pendingEndReason = nil
        clientEndedToastShown = false
        lastSunshinePID = nil
        lastSunshineRunning = false
        lastSunshinePermissionMissing = false
        lastAccessibilityGranted = nil
        lastStandbyModeEnabled = asLightweightStandby || config.lightweightStandbyEnabled
        lastHeadlessVirtualActive = false
        syncEmergencyExitMonitorState()
        if openPanel {
            presentControlPanel()
        }
        refreshUIState()
        if asLightweightStandby {
            onShowToast?("零紫点远控待命已开启 · 0 录屏 0 紫点，手机点连接自动唤醒")
        } else {
            onShowToast?("远程控制已开启 · 连按 3 次 Esc 或按 ⌃⌥⌘Esc 可随时停止还原")
        }
    }

    /// 优雅停止远程控制：关停伴随服务 + 彻底强杀 Sunshine + 还原原分辨率与纯亮度单通道 DDC（VCP 0x10）
    public func stopRemoteControlGracefully() {
        let wasStandbyIdle = (lastStandbyModeEnabled && !lastSunshineRunning)
        if wasStandbyIdle && config.lightweightStandbyEnabled {
            config.lightweightStandbyEnabled = false
            try? configStore.save(config)
        }
        guard let proc = helperProcess else {
            emergencyStopAndRestore(notifyMessage: "已停止远程控制并还原显示")
            return
        }
        if helperInitialized {
            let sent = ipcServer.send(HostToHelperMessage(
                type: "shutdown",
                keepPrivacyShell: false,
                reason: "host_shutdown"
            ))
            if !sent {
                proc.terminate()
            }
        } else {
            proc.terminate()
        }

        let pid = proc.processIdentifier
        let knownSunshine = lastSunshinePID
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 2.0) { [weak proc] in
            if let proc, proc.isRunning {
                kill(pid, SIGKILL)
            }
            HostSunshineOrphanCleaner.terminateManagedSunshineIfOrphaned(knownPID: knownSunshine)
        }
        onShowToast?(wasStandbyIdle ? "正在关闭零紫点远控待命…" : "正在停止远程控制并还原显示…")
    }

    /// 紧急一键终止（菜单栏、连按 3 次 Esc 或 ⌃⌥⌘Esc 调用）：
    /// <= 0.8s 强杀 Helper 与托管 Sunshine，随后精准还原原分辨率与纯亮度单通道 DDC（VCP 0x10），绝不触发锁屏熄屏
    public func emergencyStopAndRestore(notifyMessage: String) {
        logger.notice("Emergency stop and restore triggered (<=0.8s fast path)")
        tripleEscMonitor.stop()
        powerAssertions.releaseAll()

        let activeProc = helperProcess
        let wasInitialized = helperInitialized
        let knownSunshine = lastSunshinePID
        helperProcess = nil
        resetRuntimeFlags()

        let baseline = restoreStore.load()
        restoreStore.clear()

        if let proc = activeProc {
            if wasInitialized {
                _ = ipcServer.send(HostToHelperMessage(
                    type: "shutdown",
                    keepPrivacyShell: false,
                    reason: "emergency_stop"
                ))
            }
            let pid = proc.processIdentifier
            if proc.isRunning {
                proc.terminate()
            }

            let ddcController = self.ddc
            let ddcQ = self.ddcQueue
            DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                let deadline = Date().addingTimeInterval(0.8)
                while proc.isRunning && Date() < deadline {
                    usleep(20_000)
                }
                if proc.isRunning {
                    kill(pid, SIGKILL)
                    let killDeadline = Date().addingTimeInterval(0.15)
                    while proc.isRunning && Date() < killDeadline {
                        usleep(10_000)
                    }
                }
                // 双保险彻底清除托管 Sunshine（0 录屏、0 紫点）
                HostSunshineOrphanCleaner.terminateManagedSunshineIfOrphaned(knownPID: knownSunshine)

                Task { @MainActor [weak self] in
                    if let self, self.helperProcess == nil {
                        self.ipcServer.stop()
                    }
                }

                if let baseline {
                    let result = HostDisplaySnapshotter.restoreModeDetailed(
                        displayID: baseline.displayID,
                        spec: baseline.originalMode
                    )
                    let didSwitch = (result == .switched)
                    if baseline.originalDDCBrightness != nil {
                        ddcQ.async {
                            _ = ddcController.restoreDisplayDDC(
                                brightness: baseline.originalDDCBrightness,
                                didSwitchMode: didSwitch
                            )
                        }
                    }
                }
            }
        } else {
            ipcServer.stop()
            DispatchQueue.global(qos: .userInteractive).async {
                HostSunshineOrphanCleaner.terminateManagedSunshineIfOrphaned(knownPID: knownSunshine)
            }
            if let baseline {
                restoreDisplayAndDDC(baseline: baseline, synchronously: false)
            }
        }

        refreshUIState()
        onShowToast?(notifyMessage)
    }

    // MARK: - 面板展示与控制动作

    private func presentControlPanel() {
        let state = buildPanelViewState()
        if let win = panelWindow {
            win.apply(state: state)
            NSApp.activate(ignoringOtherApps: true)
            win.orderFrontRegardless()
            win.makeKeyAndOrderFront(nil)
            return
        }
        let win = RemoteControlPanelWindow(state: state)
        win.onToggleRemote = { [weak self] in
            self?.startRemoteControl()
        }
        win.onStartRemoteNow = { [weak self] in
            self?.startRemoteControl()
        }
        win.onStopAndRestore = { [weak self] in
            self?.stopRemoteControlGracefully()
        }
        win.onToggleStandbyMode = { [weak self] enabled in
            self?.setLightweightStandbyEnabled(enabled)
        }
        win.onTogglePreventSystemSleep = { [weak self] enabled in
            self?.setPreventSystemSleepInStandby(enabled)
        }
        win.onToggleLockOnDisconnect = { [weak self] enabled in
            self?.setLockAndSleepOnDisconnect(enabled)
        }
        win.onCopyText = { [weak self] text, toast in
            self?.copyTextWithoutPollutingHistory(text, toast: toast)
        }
        win.onRegenerateToken = { [weak self] in
            self?.regenerateCompanionToken()
        }
        win.onSubmitSunshinePIN = { [weak self] pin in
            self?.submitSunshinePIN(pin)
        }
        panelWindow = win
        NSApp.activate(ignoringOtherApps: true)
        win.orderFrontRegardless()
        win.makeKeyAndOrderFront(nil)
    }

    private func regenerateCompanionToken() {
        guard let fresh = try? tokenStore.regenerate() else { return }
        companionToken = fresh
        if helperProcess != nil && helperInitialized {
            _ = ipcServer.send(HostToHelperMessage(type: "regenerate_token", companionToken: fresh))
        }
        refreshUIState()
        onShowToast?("已刷新 8 位配对码")
    }

    private func submitSunshinePIN(_ pin: String) {
        guard helperProcess != nil && helperInitialized else {
            panelWindow?.showPINFeedback("请先开启远程控制再提交 PIN 码", isError: true)
            return
        }
        let ok = ipcServer.send(HostToHelperMessage(type: "submit_sunshine_pin", pin: pin))
        if !ok {
            panelWindow?.showPINFeedback("发送 PIN 码失败，请重试", isError: true)
        }
    }

    // MARK: - IPC 消息处理与 Helper 退出兜底恢复

    private func handleHelperIPCMessage(_ msg: HelperToHostMessage) {
        switch msg.type {
        case "ready":
            helperInitialized = true
            updateStateFromHelperMessage(msg)
            let launchAsStandby = pendingLaunchAsStandby
            let initMsg = HostToHelperMessage(
                type: "init_session",
                companionPort: config.companionPort,
                companionToken: companionToken,
                enableSunshine: launchAsStandby ? false : config.autoLaunchSunshine,
                defaultDDCDim: config.defaultDDCDim,
                defaultBlackout: config.defaultBlackout,
                hostPID: ProcessInfo.processInfo.processIdentifier,
                restoreStatePath: restoreStore.fileURL.path,
                standbyMode: config.standbyMode,
                standbyModeEnabled: launchAsStandby || config.lightweightStandbyEnabled,
                preventSystemSleepInStandby: config.preventSystemSleepInStandby,
                lockAndSleepOnDisconnect: config.lockAndSleepOnDisconnect
            )
            _ = ipcServer.send(initMsg)
            refreshUIState()

        case "status":
            let prevDimmed = lastDDCDimmed
            let prevBrightness = lastDisplayBrightness
            updateStateFromHelperMessage(msg)
            if prevDimmed != lastDDCDimmed || prevBrightness != lastDisplayBrightness {
                var info: [AnyHashable: Any] = [:]
                if let b = lastDisplayBrightness {
                    info["brightness"] = b
                } else if lastDDCDimmed {
                    info["brightness"] = 0
                }
                NotificationCenter.default.post(
                    name: Notification.Name("ScreenClipExternalDisplayBrightnessDidChange"),
                    object: nil,
                    userInfo: info.isEmpty ? nil : info
                )
            }
            refreshUIState()

        case "pin_result":
            let ok = msg.ok == true
            let text = msg.message ?? (ok ? "配对 PIN 已提交给 Sunshine" : "提交 PIN 失败")
            panelWindow?.showPINFeedback(text, isError: !ok)
            if ok {
                onShowToast?("已向 Sunshine 提交配对 PIN")
            }

        case "invoke_host_action":
            if let action = msg.action, !action.isEmpty {
                logger.info("Helper invoked host action via IPC: \(action, privacy: .public)")
                onInvokeHostAction?(action)
            }

        case "safe_paste_request":
            if let text = msg.text, !text.isEmpty {
                RemoteSafePaster.performSafePaste(
                    text: text,
                    noteInternalWrite: { [weak self] in
                        self?.onNoteInternalPasteboardWrite?()
                    }
                )
            }

        case "error":
            if let message = msg.message, !message.isEmpty {
                onShowToast?(message)
            }

        case "ended":
            pendingEndReason = msg.reason
            if msg.reason == "client_ended" {
                if msg.restoredResolution == true {
                    restoreStore.clear()
                }
                if !clientEndedToastShown {
                    clientEndedToastShown = true
                    onShowToast?("手机已断开 · 远程控制已关闭并还原显示")
                }
            }
            NotificationCenter.default.post(name: Notification.Name("ScreenClipExternalDisplayBrightnessDidChange"), object: nil)
            refreshUIState()

        default:
            break
        }
    }

    private func updateStateFromHelperMessage(_ msg: HelperToHostMessage) {
        if let tok = msg.companionToken, !tok.isEmpty {
            companionToken = tok
        }
        if let sRunning = msg.sunshineRunning {
            lastSunshineRunning = sRunning
        }
        if let permMissing = msg.sunshinePermissionMissing {
            lastSunshinePermissionMissing = permMissing
        }
        if let ax = msg.axTrusted {
            lastAccessibilityGranted = ax
        }
        if let sPID = msg.sunshinePID {
            lastSunshinePID = sPID
        } else if msg.sunshineRunning == false {
            lastSunshinePID = nil
        }
        if let preset = msg.displayPreset {
            lastDisplayPreset = preset
        }
        if let dim = msg.ddcDimmed {
            lastDDCDimmed = dim
        }
        if let bright = msg.displayBrightness {
            lastDisplayBrightness = bright
        }
        if let bo = msg.blackoutEnabled {
            lastBlackoutEnabled = bo
        }
        if let stby = msg.standbyModeEnabled {
            lastStandbyModeEnabled = stby
        }
        if let headless = msg.headlessVirtualActive {
            lastHeadlessVirtualActive = headless
        }
        if let onlineCnt = msg.onlineDisplayCount {
            lastOnlineDisplayCount = onlineCnt
        }
    }

    private func handleHelperTerminated(_ proc: Process, status: Int32, reason: Process.TerminationReason) {
        guard helperProcess === proc else { return }
        logger.notice("Helper terminated (status=\(status), reason=\(reason.rawValue))")

        let knownSunshine = lastSunshinePID
        let endedReason = pendingEndReason
        let alreadyToastedClientEnd = clientEndedToastShown
        helperProcess = nil
        resetRuntimeFlags()
        pendingEndReason = nil
        clientEndedToastShown = false
        ipcServer.stop()
        tripleEscMonitor.stop()

        // 即使 Helper 被 kill -9 强杀，也立刻清零托管 Sunshine 孤儿进程（0 紫点双保险）
        DispatchQueue.global(qos: .userInteractive).async {
            HostSunshineOrphanCleaner.terminateManagedSunshineIfOrphaned(knownPID: knownSunshine)
        }

        // 无条件按两层状态机决策精确还原原始分辨率与纯亮度单通道 DDC（VCP 0x10）基线（GREEN_LOCK-1）
        let decision = restoreStore.decisionOnLayer2Exit(currentStandby: config.standbyMode)
        switch decision {
        case .noop:
            break
        case .restoreDisplayOnlyKeepPrivacy(let baseline):
            let didSwitch = (HostDisplaySnapshotter.restoreModeDetailed(displayID: baseline.displayID, spec: baseline.originalMode) == .switched)
            powerAssertions.apply(for: .privacyKeepAwake)
            ddcQueue.async { [ddc] in
                _ = ddc.dimToZero(afterModeSwitch: didSwitch)
            }
        case .restoreAllAndClearState(let baseline):
            restoreDisplayAndDDC(baseline: baseline, synchronously: false)
            powerAssertions.releaseAll()
            restoreStore.clear()
        }

        if endedReason == "client_ended" {
            restoreStore.clear()
            if !alreadyToastedClientEnd {
                onShowToast?("手机已断开 · 远程控制已关闭并还原显示")
            }
        }

        refreshUIState()
    }

    // MARK: - 紧急退出监听门控（零紫点待命空闲态彻底停用，活跃远控态自动启用）

    /// 纯可测判定：仅在活跃远控态（Sunshine 运行 / 虚拟横屏激活 / 非待命直连模式 / 存在未还原显示基线）时启用 Esc×3 与 ⌃⌥⌘Esc 监听；
    /// 零紫点待命空闲态或已停止态返回 false，彻底避免日常办公按 Esc 弹窗或误杀待命 Helper。
    nonisolated public static func shouldArmEmergencyExit(
        helperRunning: Bool,
        standbyModeEnabled: Bool,
        sunshineRunning: Bool,
        headlessVirtualActive: Bool,
        hasPendingRestoreBaseline: Bool
    ) -> Bool {
        guard helperRunning else { return false }
        return sunshineRunning || headlessVirtualActive || !standbyModeEnabled || hasPendingRestoreBaseline
    }

    private var shouldArmEmergencyExitMonitor: Bool {
        Self.shouldArmEmergencyExit(
            helperRunning: helperProcess != nil,
            standbyModeEnabled: lastStandbyModeEnabled,
            sunshineRunning: lastSunshineRunning,
            headlessVirtualActive: lastHeadlessVirtualActive,
            hasPendingRestoreBaseline: restoreStore.load() != nil
        )
    }

    private func syncEmergencyExitMonitorState() {
        if shouldArmEmergencyExitMonitor {
            tripleEscMonitor.start()
        } else {
            tripleEscMonitor.stop()
        }
    }

    // MARK: - 内部辅助方法

    private func wireCallbacks() {
        tripleEscMonitor.onTripleEscape = { [weak self] in
            guard let self, self.shouldArmEmergencyExitMonitor else { return }
            self.emergencyStopAndRestore(notifyMessage: "检测到连按 3 次 Esc · 已退出远控并还原显示")
        }

        tripleEscMonitor.onEmergencyHotkey = { [weak self] in
            guard let self, self.shouldArmEmergencyExitMonitor else { return }
            self.emergencyStopAndRestore(notifyMessage: "检测到 ⌃⌥⌘Esc · 已退出远控并还原显示")
        }

        tripleEscMonitor.onEscapeProgress = { [weak self] count in
            guard let self, self.shouldArmEmergencyExitMonitor else { return }
            let remaining = max(1, 3 - count)
            self.onShowToast?("已按 Esc (\(count)/3) · 2 秒内再连按 \(remaining) 次停止远控并还原显示")
        }

        ipcServer.onMessage = { [weak self] msg in
            Task { @MainActor in
                self?.handleHelperIPCMessage(msg)
            }
        }
    }

    private func resetRuntimeFlags() {
        helperInitialized = false
        pendingLaunchAsStandby = false
        lastSunshinePID = nil
        lastSunshineRunning = false
        lastSunshinePermissionMissing = false
        lastAccessibilityGranted = nil
        lastDisplayPreset = "original"
        lastDDCDimmed = false
        lastDisplayBrightness = nil
        lastBlackoutEnabled = false
        lastStandbyModeEnabled = false
        lastHeadlessVirtualActive = false
        lastOnlineDisplayCount = 1
    }

    private func ensureOriginalBaselineRecorded(for standbyMode: RemoteStandbyMode) {
        if restoreStore.load() != nil {
            _ = try? restoreStore.updateStandbyMode(standbyMode)
            return
        }
        guard let snapshot = HostDisplaySnapshotter.captureCurrentMode() else { return }
        // 仅记录纯亮度（VCP 0x10）基线，且当读到 0 时不覆盖为原始亮度；绝不读写对比度与 RGB 校色增益
        let rawBrightness = ddc.readBrightness()
        let safeBrightness: Int? = (rawBrightness ?? 0) > 0 ? rawBrightness : nil
        let baseline = RemoteRestoreBaseline(
            displayID: snapshot.displayID,
            originalMode: snapshot.mode,
            originalDDCBrightness: safeBrightness,
            originalDDCContrast: nil,
            originalDDCRedGain: nil,
            originalDDCGreenGain: nil,
            originalDDCBlueGain: nil,
            standbyMode: standbyMode
        )
        _ = try? restoreStore.recordBaselineIfAbsent(baseline)
    }

    private func requestSpeechRecognitionPermissionIfNeeded() {
        guard SFSpeechRecognizer.authorizationStatus() == .notDetermined else { return }
        let log = self.logger
        SFSpeechRecognizer.requestAuthorization { status in
            log.info("Speech recognition authorization status: \(status.rawValue)")
        }
    }

    private func restoreDisplayAndDDC(
        baseline: RemoteRestoreBaseline,
        synchronously: Bool,
        completion: ((_ resolutionOK: Bool, _ ddcOK: Bool) -> Void)? = nil
    ) {
        let modeResult = HostDisplaySnapshotter.restoreModeDetailed(
            displayID: baseline.displayID,
            spec: baseline.originalMode
        )
        let resolutionOK = (modeResult != .failed)
        let didSwitchMode = (modeResult == .switched)
        guard let brightness = baseline.originalDDCBrightness else {
            completion?(resolutionOK, true)
            return
        }

        if synchronously {
            let ddcOK = ddc.restoreDisplayDDC(
                brightness: brightness,
                didSwitchMode: didSwitchMode
            )
            NotificationCenter.default.post(
                name: Notification.Name("ScreenClipExternalDisplayBrightnessDidChange"),
                object: nil,
                userInfo: ["brightness": brightness]
            )
            completion?(resolutionOK, ddcOK)
        } else {
            ddcQueue.async { [ddc] in
                let ddcOK = ddc.restoreDisplayDDC(
                    brightness: brightness,
                    didSwitchMode: didSwitchMode
                )
                DispatchQueue.main.async {
                    NotificationCenter.default.post(
                        name: Notification.Name("ScreenClipExternalDisplayBrightnessDidChange"),
                        object: nil,
                        userInfo: ["brightness": brightness]
                    )
                    completion?(resolutionOK, ddcOK)
                }
            }
        }
    }

    private func terminateHelperSynchronously() {
        guard let proc = helperProcess else { return }
        let pid = proc.processIdentifier
        if proc.isRunning {
            if helperInitialized {
                _ = ipcServer.send(HostToHelperMessage(
                    type: "shutdown",
                    keepPrivacyShell: false,
                    reason: "host_terminate"
                ))
            }
            proc.terminate()
            let deadline = Date().addingTimeInterval(1.5)
            while proc.isRunning && Date() < deadline {
                usleep(25_000)
            }
            if proc.isRunning {
                kill(pid, SIGKILL)
            }
        }
        helperProcess = nil
    }

    private func copyTextWithoutPollutingHistory(_ text: String, toast: String) {
        let board = NSPasteboard.general
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        item.setString("", forType: NSPasteboard.PasteboardType("com.local.screenclip.history-copy"))
        board.clearContents()
        _ = board.writeObjects([item])
        onNoteInternalPasteboardWrite?()
        onShowToast?(toast)
    }

    private func resolveHelperExecutableURL() -> URL? {
        let fm = FileManager.default
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/ScreenClipRemoteHelper", isDirectory: false)
        if fm.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        return nil
    }

    private func buildPanelViewState() -> RemoteControlPanelWindow.ViewState {
        let axGranted = lastAccessibilityGranted ?? AXIsProcessTrusted()
        let effectiveStandby = (helperProcess != nil) ? lastStandbyModeEnabled : config.lightweightStandbyEnabled
        return RemoteControlPanelWindow.ViewState(
            isRunning: helperProcess != nil,
            lanIP: HostNetworkAddressHelper.detectLocalLANIPv4(),
            publicIPv6: HostNetworkAddressHelper.detectPublicGlobalIPv6(),
            companionPort: config.companionPort,
            companionToken: companionToken,
            sunshineInstalled: HostSunshineOrphanCleaner.isSunshineInstalled,
            sunshineRunning: lastSunshineRunning,
            sunshinePermissionMissing: lastSunshinePermissionMissing,
            usingCustomCursorlessSunshine: HostSunshineOrphanCleaner.isCustomSunshineInstalled,
            accessibilityGranted: axGranted,
            displayPreset: lastDisplayPreset,
            ddcDimmed: lastDDCDimmed,
            standbyModeEnabled: effectiveStandby,
            preventSystemSleepInStandby: config.preventSystemSleepInStandby,
            lockAndSleepOnDisconnect: config.lockAndSleepOnDisconnect,
            headlessVirtualActive: lastHeadlessVirtualActive,
            onlineDisplayCount: lastOnlineDisplayCount
        )
    }

    private func refreshUIState() {
        let running = (helperProcess != nil)
        standbyMenuItem?.state = config.lightweightStandbyEnabled ? .on : .off
        preventSleepMenuItem?.state = config.preventSystemSleepInStandby ? .on : .off
        preventSleepMenuItem?.isEnabled = config.lightweightStandbyEnabled
        lockOnDisconnectMenuItem?.state = config.lockAndSleepOnDisconnect ? .on : .off

        if running {
            if lastSunshinePermissionMissing {
                statusMenuItem?.title = "状态：运行中（Sunshine 缺录屏权限）"
                toggleRemoteItem?.title = "停止远控并还原显示"
            } else if lastSunshineRunning && lastHeadlessVirtualActive {
                statusMenuItem?.title = "状态：远控中（虚拟横屏兜底）"
                toggleRemoteItem?.title = "停止远控并还原显示"
            } else if lastSunshineRunning {
                statusMenuItem?.title = "状态：远控中（Sunshine 在线）"
                toggleRemoteItem?.title = "停止远控并还原显示"
            } else if lastStandbyModeEnabled {
                statusMenuItem?.title = "状态：零紫点待命中 · 手机点连接自动唤醒"
                toggleRemoteItem?.title = "立即开启远程"
            } else {
                statusMenuItem?.title = "状态：运行中（伴随服务在线）"
                toggleRemoteItem?.title = "停止远控并还原显示"
            }
        } else {
            statusMenuItem?.title = "状态：已停止"
            toggleRemoteItem?.title = "立即开启远程…"
        }

        let hasActiveState = running || restoreStore.load() != nil
        emergencyStopItem?.isEnabled = hasActiveState

        syncEmergencyExitMonitorState()
        panelWindow?.apply(state: buildPanelViewState())
    }

    private func showSimpleError(title: String, detail: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}
