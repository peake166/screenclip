import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import Darwin

// MARK: - 命令行参数解析

private struct CLIOptions {
    var showVersion = false
    var selfCheck = false
    var companionMode = false
    var ipcSocketPath: String?
    var port: UInt16 = HelperConstants.defaultCompanionPort
    var token: String?
    var restoreStatePath: String?
    var noSunshine = false
    var noDDC = false
    var enableBlackout = false
    var noHardware = false
    var standby = false
    var preventSystemSleep = false
    var lockOnDisconnect: Bool? = nil

    static func parse(_ args: [String]) -> CLIOptions {
        var opts = CLIOptions()
        var i = 1
        while i < args.count {
            switch args[i] {
            case "--version", "-v":
                opts.showVersion = true
            case "--self-check", "--companion-self-check":
                opts.selfCheck = true
            case "--companion":
                opts.companionMode = true
            case "--ipc-socket":
                if i + 1 < args.count {
                    i += 1
                    opts.ipcSocketPath = args[i]
                }
            case "--port":
                if i + 1 < args.count {
                    i += 1
                    if let p = UInt16(args[i]) { opts.port = p }
                }
            case "--token":
                if i + 1 < args.count {
                    i += 1
                    opts.token = args[i]
                }
            case "--restore-state":
                if i + 1 < args.count {
                    i += 1
                    opts.restoreStatePath = args[i]
                }
            case "--no-sunshine":
                opts.noSunshine = true
            case "--no-ddc":
                opts.noDDC = true
            case "--enable-blackout":
                opts.enableBlackout = true
            case "--no-hardware":
                opts.noHardware = true
            case "--standby":
                opts.standby = true
            case "--prevent-system-sleep":
                opts.preventSystemSleep = true
            case "--lock-on-disconnect":
                opts.lockOnDisconnect = true
            case "--no-lock-on-disconnect":
                opts.lockOnDisconnect = false
            default:
                break
            }
            i += 1
        }
        return opts
    }
}

// MARK: - 信号捕获（SIGTERM / SIGINT 优雅停 Sunshine 与显示还原）

private final class SignalTrap {
    private var sources: [DispatchSourceSignal] = []

    func install(onSignal: @escaping (Int32) -> Void) {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        signal(SIGPIPE, SIG_IGN)

        for sig in [SIGTERM, SIGINT] {
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .global(qos: .userInitiated))
            src.setEventHandler {
                onSignal(sig)
            }
            src.resume()
            sources.append(src)
        }
    }
}

// MARK: - 伴随服务只读自检（--self-check / --companion-self-check）

private func runCompanionSelfCheck() -> Int32 {
    let displays = DisplayModeController.onlineDisplaySummaries()
    let ddc = Arm64DDCController().probeSupport()
    let locked = LockAndPowerHelper.isScreenLocked()
    let sunshineMgr = SunshineManager()

    // 在 127.0.0.1 随机空闲端口执行一次纯内存环回鉴权与 /api/status 验证（零硬件/显示器副作用）
    var loopbackAuth401OK = false
    var loopbackStatus200OK = false
    let probeToken = CompanionTokenGenerator.generate(length: 8)
    let probeCtrl = OfficeCompanionController(sunshineManager: sunshineMgr, hardwareActionsEnabled: false)
    let probeServer = OfficeCompanionServer(port: 0, token: probeToken, controller: probeCtrl, logFileURL: nil)
    if let boundPort = try? probeServer.start(), boundPort > 0 {
        let baseURL = URL(string: "http://127.0.0.1:\(boundPort)/api/status")!
        let sem = DispatchSemaphore(value: 0)

        var badReq = URLRequest(url: baseURL)
        badReq.httpMethod = "GET"
        badReq.timeoutInterval = 2.0
        URLSession.shared.dataTask(with: badReq) { _, resp, _ in
            if let http = resp as? HTTPURLResponse, http.statusCode == 401 {
                loopbackAuth401OK = true
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 2.5)

        var goodReq = URLRequest(url: baseURL)
        goodReq.httpMethod = "GET"
        goodReq.timeoutInterval = 2.0
        goodReq.setValue(probeToken, forHTTPHeaderField: "X-SC-Token")
        URLSession.shared.dataTask(with: goodReq) { data, resp, _ in
            if let http = resp as? HTTPURLResponse, http.statusCode == 200,
               let data,
               let decoded = try? JSONDecoder().decode(CompanionStatusResponse.self, from: data),
               decoded.ok,
               decoded.resolutions.count == 8 {
                loopbackStatus200OK = true
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 2.5)
        probeServer.stop()
    }

    let ok = loopbackAuth401OK && loopbackStatus200OK
    let report: [String: Any] = [
        "ok": ok,
        "version": HelperConstants.version,
        "pid": ProcessInfo.processInfo.processIdentifier,
        "companionPort": HelperConstants.defaultCompanionPort,
        "loopbackAuth401OK": loopbackAuth401OK,
        "loopbackStatus200OK": loopbackStatus200OK,
        "sunshineInstalled": sunshineMgr.isInstalled,
        "sunshinePath": sunshineMgr.executablePath,
        "cursorHiddenInStream": sunshineMgr.supportsCursorSuppression,
        "speechAvailable": LocalSpeechRecognizer.isAvailable,
        "portraitVirtualSupported": PortraitVirtualDisplayController.isSupported,
        "ddcSupported": ddc.supported,
        "screenLocked": locked,
        "resolutions": CompanionResolutionOption.whitelistLabels,
        "permissions": [
            "accessibility": AXIsProcessTrusted(),
            "postEvent": CGPreflightPostEventAccess(),
            "screenCapture": CGPreflightScreenCaptureAccess()
        ],
        "displayCount": displays.count,
        "displays": displays.map { d -> [String: Any] in
            [
                "id": d.displayID,
                "main": d.isMain,
                "builtin": d.isBuiltin,
                "asleep": d.isAsleep,
                "width": d.mode.width,
                "height": d.mode.height,
                "pixelWidth": d.mode.pixelWidth,
                "pixelHeight": d.mode.pixelHeight,
                "refreshRate": d.mode.refreshRate,
                "isHiDPI": d.mode.isHiDPI
            ]
        }
    ]

    if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]),
       let text = String(data: data, encoding: .utf8) {
        print(text)
    }
    return ok ? 0 : 1
}

// MARK: - 办公伴随与 Sunshine 托管运行模式（--companion / --ipc-socket）

@MainActor
private func runCompanionMode(options: CLIOptions) {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let tokenStore = CompanionTokenStore()
    let initialToken: String
    if let cliToken = options.token?.trimmingCharacters(in: .whitespacesAndNewlines), !cliToken.isEmpty {
        initialToken = cliToken.uppercased()
    } else {
        initialToken = tokenStore.loadOrCreate()
    }

    let sunshineMgr = SunshineManager()
    let controller = OfficeCompanionController(
        sunshineManager: sunshineMgr,
        hardwareActionsEnabled: !options.noHardware
    )
    let server = OfficeCompanionServer(
        port: options.port,
        token: initialToken,
        controller: controller
    )
    let ipc: IPCClient? = {
        guard let sock = options.ipcSocketPath, !sock.isEmpty else { return nil }
        return IPCClient(socketPath: sock)
    }()
    let signalTrap = SignalTrap()

    let exitLock = NSLock()
    var exiting = false

    func emitStatusToHost() {
        guard let ipc else { return }
        let st = controller.currentStatusResponse()
        let dims = controller.currentDisplayDimensions()
        ipc.send(HelperToHostIPCMessage(
            type: "status",
            pid: ProcessInfo.processInfo.processIdentifier,
            companionPort: server.boundPort,
            companionToken: server.currentToken,
            lanIP: CompanionNetworkHelper.detectLocalLANIPv4(),
            tailscaleIP: CompanionNetworkHelper.detectTailscaleIPv4(),
            sunshineInstalled: st.sunshineInstalled,
            sunshineRunning: st.sunshineRunning,
            sunshinePermissionMissing: st.sunshinePermissionMissing,
            sunshinePID: sunshineMgr.processIdentifier,
            displayPreset: st.displayPreset,
            displayWidth: dims.width,
            displayHeight: dims.height,
            ddcSupported: dims.ddcSupported,
            ddcDimmed: st.ddcDimmed,
            displayBrightness: st.brightness,
            blackoutEnabled: st.blackoutEnabled,
            virtualPortrait: st.virtualPortrait,
            standbyModeEnabled: st.standbyMode,
            headlessVirtualActive: st.headlessVirtualActive,
            onlineDisplayCount: st.onlineDisplayCount,
            axTrusted: AXIsProcessTrusted()
        ))
    }

    func triggerShutdown(reason: SessionEndReason, keepPrivacyShell: Bool = false) {
        exitLock.lock()
        if exiting {
            exitLock.unlock()
            return
        }
        exiting = true
        exitLock.unlock()

        Task {
            server.stop()
            let res = await controller.shutdownAndRestore(reason: reason, keepPrivacyShell: keepPrivacyShell)
            ipc?.send(HelperToHostIPCMessage(
                type: "ended",
                reason: reason.rawValue,
                restoredResolution: res.restoredResolution,
                keptPrivacyShell: res.keptPrivacyShell
            ))
            ipc?.close()
            exit(0)
        }
    }

    controller.onInvokeHostAction = { action, hotkeyId in
        guard let ipc else { return false }
        return ipc.send(HelperToHostIPCMessage(
            type: "invoke_host_action",
            action: action,
            hotkeyId: hotkeyId
        ))
    }

    controller.onSafePasteRequest = { text in
        guard let ipc else { return false }
        return ipc.send(HelperToHostIPCMessage(
            type: "safe_paste_request",
            text: text
        ))
    }

    controller.onStatusChanged = {
        emitStatusToHost()
    }

    controller.onClientRequestedDisconnect = {
        triggerShutdown(reason: .clientEnded, keepPrivacyShell: false)
    }

    if let ipc {
        ipc.onMessage = { msg in
            switch msg.type {
            case "init_session":
                if let newTok = msg.companionToken, !newTok.isEmpty {
                    server.updateToken(newTok)
                }
                let wantStandby = (msg.standbyModeEnabled ?? false) || options.standby
                let wantPreventSystemSleep = (msg.preventSystemSleepInStandby ?? false) || options.preventSystemSleep
                let wantLockOnDisconnect = msg.lockAndSleepOnDisconnect ?? options.lockOnDisconnect ?? true
                let wantSunshine = (msg.enableSunshine ?? !wantStandby) && !options.noSunshine
                let wantDDC = (msg.defaultDDCDim ?? false) && !options.noDDC
                let wantBlackout = (msg.defaultBlackout ?? false) || options.enableBlackout
                let restorePath = msg.restoreStatePath ?? options.restoreStatePath
                let standby = msg.standbyMode ?? .off
                let hostPID = msg.hostPID
                Task {
                    let prep = await controller.prepareSession(
                        enableSunshine: wantSunshine,
                        defaultDDCDim: wantDDC,
                        defaultBlackout: wantBlackout,
                        restoreStatePath: restorePath,
                        standbyMode: standby,
                        hostPID: hostPID,
                        standbyModeEnabled: wantStandby,
                        preventSystemSleepInStandby: wantPreventSystemSleep,
                        lockAndSleepOnDisconnect: wantLockOnDisconnect
                    )
                    if prep.screenLocked {
                        ipc.send(HelperToHostIPCMessage(
                            type: "error",
                            code: HelperConstants.screenLockedErrorCode,
                            message: HelperConstants.screenLockedMessage,
                            fatal: true
                        ))
                        triggerShutdown(reason: .screenLocked, keepPrivacyShell: false)
                        return
                    }
                    if let err = prep.sunshineError {
                        ipc.send(HelperToHostIPCMessage(
                            type: "error",
                            code: "sunshine_launch_warning",
                            message: err,
                            fatal: false
                        ))
                    }
                    emitStatusToHost()
                }

            case "set_standby_options":
                let wantStandby = msg.standbyModeEnabled ?? controller.isStandbyModeEnabled
                let wantPrevent = msg.preventSystemSleepInStandby ?? false
                controller.setStandbyOptions(
                    standbyModeEnabled: wantStandby,
                    preventSystemSleepInStandby: wantPrevent,
                    lockAndSleepOnDisconnect: msg.lockAndSleepOnDisconnect
                )
                emitStatusToHost()

            case "wake_now":
                let req = CompanionWakeRequest(preset: msg.preset, width: msg.width, height: msg.height, ddcDim: msg.ddcDim)
                Task {
                    let res = await controller.wakeSession(req)
                    if !res.ok, let errMsg = res.body["message"] as? String {
                        ipc.send(HelperToHostIPCMessage(
                            type: "error",
                            code: (res.body["error"] as? String) ?? "wake_failed",
                            message: errMsg,
                            fatal: false
                        ))
                    }
                    emitStatusToHost()
                }

            case "submit_sunshine_pin":
                let res = controller.submitSunshinePIN(msg.pin ?? "")
                ipc.send(HelperToHostIPCMessage(
                    type: "pin_result",
                    ok: res.ok,
                    code: res.error,
                    message: res.message ?? (res.ok ? "配对 PIN 码已发送至 Sunshine" : "提交 PIN 失败")
                ))

            case "regenerate_token":
                if let newTok = msg.companionToken, !newTok.isEmpty {
                    server.updateToken(newTok)
                    try? tokenStore.save(newTok)
                    emitStatusToHost()
                } else if let generated = try? tokenStore.regenerate() {
                    server.updateToken(generated)
                    emitStatusToHost()
                }

            case "set_privacy":
                Task {
                    _ = await controller.applyPrivacy(ddcDim: msg.ddcDim, blackout: msg.blackout)
                }

            case "set_resolution":
                if let preset = msg.preset {
                    let req = CompanionResolutionRequest(preset: preset, width: msg.width, height: msg.height)
                    Task {
                        _ = await controller.applyResolution(req)
                    }
                }

            case "shutdown":
                triggerShutdown(reason: .hostShutdown, keepPrivacyShell: msg.keepPrivacyShell ?? false)

            default:
                break
            }
        }

        ipc.onDisconnected = {
            triggerShutdown(reason: .hostDisconnected, keepPrivacyShell: false)
        }

        do {
            try ipc.connect()
        } catch {
            fputs("[ScreenClipRemoteHelper] IPC connect error: \(error.localizedDescription)\n", stderr)
            exit(2)
        }
    }

    signalTrap.install { _ in
        triggerShutdown(reason: .signalTerminated, keepPrivacyShell: false)
    }

    let boundPort: UInt16
    do {
        boundPort = try server.start()
    } catch {
        fputs("[ScreenClipRemoteHelper] Companion HTTP start failed: \(error.localizedDescription)\n", stderr)
        ipc?.send(HelperToHostIPCMessage(
            type: "error",
            code: "companion_bind_failed",
            message: error.localizedDescription,
            fatal: true
        ))
        ipc?.close()
        exit(2)
    }

    // 独立 CLI 运行模式（无主进程 IPC 时立即按参数初始化）
    if ipc == nil {
        Task {
            let wantStandby = options.standby
            let prep = await controller.prepareSession(
                enableSunshine: !options.noSunshine && !wantStandby,
                defaultDDCDim: false,
                defaultBlackout: options.enableBlackout,
                restoreStatePath: options.restoreStatePath,
                standbyMode: .off,
                hostPID: nil,
                standbyModeEnabled: wantStandby,
                preventSystemSleepInStandby: options.preventSystemSleep,
                lockAndSleepOnDisconnect: options.lockOnDisconnect ?? true
            )
            let lanIP = CompanionNetworkHelper.detectLocalLANIPv4()
            let tsIP = CompanionNetworkHelper.detectTailscaleIPv4()
            print("[ScreenClipRemoteHelper] Office Companion Server started")
            print("  Listen:    0.0.0.0:\(boundPort)")
            print("  LAN:       http://\(lanIP):\(boundPort)")
            if let tsIP {
                print("  Tailscale: http://\(tsIP):\(boundPort)")
            }
            print("  Sunshine:  \(sunshineMgr.isRunning ? "running" : (sunshineMgr.isInstalled ? "stopped" : "not_installed"))")
            if let err = prep.sunshineError {
                print("  Warning:   \(err)")
            }
            fflush(stdout)
        }
    } else {
        let st = controller.currentStatusResponse()
        let dims = controller.currentDisplayDimensions()
        ipc?.send(HelperToHostIPCMessage(
            type: "ready",
            pid: ProcessInfo.processInfo.processIdentifier,
            version: HelperConstants.version,
            companionPort: boundPort,
            companionToken: server.currentToken,
            lanIP: CompanionNetworkHelper.detectLocalLANIPv4(),
            tailscaleIP: CompanionNetworkHelper.detectTailscaleIPv4(),
            sunshineInstalled: st.sunshineInstalled,
            sunshineRunning: st.sunshineRunning,
            sunshinePermissionMissing: st.sunshinePermissionMissing,
            sunshinePID: sunshineMgr.processIdentifier,
            displayPreset: st.displayPreset,
            displayWidth: dims.width,
            displayHeight: dims.height,
            ddcSupported: dims.ddcSupported,
            ddcDimmed: st.ddcDimmed,
            displayBrightness: st.brightness,
            blackoutEnabled: st.blackoutEnabled,
            virtualPortrait: st.virtualPortrait,
            standbyModeEnabled: st.standbyMode,
            headlessVirtualActive: st.headlessVirtualActive,
            onlineDisplayCount: st.onlineDisplayCount,
            axTrusted: AXIsProcessTrusted()
        ))
    }

    app.run()
}

// MARK: - 程序入口

private let cli = CLIOptions.parse(CommandLine.arguments)

if cli.showVersion {
    print("ScreenClipRemoteHelper \(HelperConstants.version)")
    exit(0)
}

if cli.selfCheck {
    exit(runCompanionSelfCheck())
}

if cli.companionMode || (cli.ipcSocketPath?.isEmpty == false) {
    MainActor.assumeIsolated {
        runCompanionMode(options: cli)
    }
} else {
    print("""
    ScreenClipRemoteHelper \(HelperConstants.version)
    Usage:
      ScreenClipRemoteHelper --version
      ScreenClipRemoteHelper --companion-self-check
      ScreenClipRemoteHelper --companion [--port 19450] [--token <8-char>] [--ipc-socket <path>] [--no-sunshine] [--no-ddc] [--enable-blackout]
    """)
    exit(0)
}
