import AppKit
import Carbon
import CoreGraphics
import OSLog
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var item: NSStatusItem!
    private let hotKeys = HotKeys()
    private let selector = SelectionController()
    private var session: LongCapture?
    private var selecting = false
    private var helpWindow: MainWindow?
    private let loginItems = LoginItemController(service: SystemLoginItemService())
    private let translationStore = TranslationSettingsStore(credentials: KeychainTranslationCredentials())
    private var translationWindow: TranslationWindow?
    private var translationOverlay: TranslationOverlayController?
    private var translationSettingsWindow: TranslationSettingsWindow?
    private let clipboardHistory = ClipboardHistory()
    private var clipboardWindow: ClipboardHistoryWindow?
    private let clipboardPaster = ClipboardPaster()
    private var clipboardTarget: ClipboardPasteTarget?
    private var captureMenuItems: [ShortcutAction: NSMenuItem] = [:]
    private var pinnedSeparatorItem: NSMenuItem?
    private var togglePinnedItem: NSMenuItem?
    private var closePinnedItem: NSMenuItem?
    private var recordingShortcut = false
    private lazy var preferences = ShortcutPreferences { [weak self] bindings in
        self?.configureShortcuts(bindings, rollback: true) ?? false
    }
    private var priorApplication: NSRunningApplication?
    private var toast: NSPanel?
    private let captureResult = CaptureResultController()
    private let pinnedImages = PinnedImageManager()
    private let stickyNotes = StickyNotesManager()
    private let displayControl = DisplayControlManager()
    private var displayControlMenuSection: DisplayControlMenuSection?
    private var activationObserver: NSObjectProtocol?
    private var permissionAlertVisible = false
    private let logger = Logger(subsystem: "com.local.screenclip", category: "Capture")
    #if SCREENCLIP_REMOTE
    private var remoteControl: RemoteControlCoordinator?
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        installEditingMenu()
        priorApplication = NSWorkspace.shared.frontmostApplication
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                  app.bundleIdentifier != "com.apple.WindowManager" else { return }
            MainActor.assumeIsolated { self?.priorApplication = app }
        }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "截图助手")
        if let path = Bundle.main.path(forResource: "AppIcon", ofType: "icns"), let icon = NSImage(contentsOfFile: path) {
            NSApp.applicationIconImage = icon
        }
        let menu = NSMenu()
        let displayMenuSection = DisplayControlMenuSection(manager: displayControl)
        displayMenuSection.attachToTop(of: menu)
        displayControlMenuSection = displayMenuSection
        captureMenuItems[.copy] = add(menu, "截图并复制", #selector(captureSingle))
        captureMenuItems[.scroll] = add(menu, "滚动截图 / 完成", #selector(captureLong))
        captureMenuItems[.translate] = add(menu, "截图翻译", #selector(captureTranslate))
        captureMenuItems[.pinCapture] = add(menu, "截图并贴图", #selector(capturePin))
        captureMenuItems[.pinClipboard] = add(menu, "贴出剪贴板图片", #selector(pinClipboardImage))
        add(menu, "选择图片贴到屏幕…", #selector(pinImageFromFile))
        captureMenuItems[.clipboard] = add(menu, "剪贴板历史", #selector(showClipboard))
        captureMenuItems[.quickStickyNote] = add(menu, "快速新建便签", #selector(quickCreateStickyNote))
        captureMenuItems[.stickyNotes] = add(menu, "便签库", #selector(showStickyNotes))
        captureMenuItems[.toggleStickyNotes] = add(menu, "显隐桌面便签", #selector(toggleStickyNotesVisibility))
        let pinnedSep = NSMenuItem.separator()
        menu.addItem(pinnedSep)
        pinnedSeparatorItem = pinnedSep
        togglePinnedItem = add(menu, "隐藏全部贴图", #selector(togglePinnedVisibility))
        closePinnedItem = add(menu, "关闭全部贴图", #selector(closeAllPinnedImages))
        menu.addItem(.separator())
        add(menu, "打开窗口", #selector(showHelp))
        add(menu, "快捷键…", #selector(showShortcuts))
        add(menu, "翻译设置…", #selector(showTranslationSettings))
        #if SCREENCLIP_REMOTE
        let remote = RemoteControlCoordinator()
        remote.onInvokeHostAction = { [weak self] action in
            self?.handleRemoteHostAction(action)
        }
        remote.onNoteInternalPasteboardWrite = { [weak self] in
            self?.clipboardHistory.noteInternalPasteboardWrite(sourceApplicationID: self?.priorApplication?.bundleIdentifier ?? Bundle.main.bundleIdentifier)
        }
        remote.onShowToast = { [weak self] message in
            self?.showToast(message)
        }
        remoteControl = remote
        menu.addItem(remote.makeMenuItem())
        #endif
        add(menu, "截图权限…", #selector(requestPermission))
        menu.addItem(.separator())
        add(menu, "退出截图助手", #selector(quit))
        item.menu = menu
        captureResult.onPin = { [weak self] image, region in
            self?.pinImage(image, region: region, sourceApplicationID: self?.priorApplication?.bundleIdentifier)
        }
        pinnedImages.onTranslate = { [weak self] image in self?.translateImage(image) }
        pinnedImages.onNotify = { [weak self] message in self?.showToast(message) }
        pinnedImages.onClipboardWrite = { [weak self] sourceID in
            self?.clipboardHistory.noteInternalPasteboardWrite(sourceApplicationID: sourceID)
        }
        pinnedImages.onChange = { [weak self] in self?.refreshPinnedMenuItems() }
        refreshPinnedMenuItems()
        stickyNotes.onChange = { [weak self] in self?.refreshPermissionLabel() }
        stickyNotes.onNotify = { [weak self] message in self?.showToast(message) }
        let shortcutsOK = configureShortcuts(preferences.bindings, rollback: false)
        logger.notice("Started; shortcuts registered: \(shortcutsOK); screen permission: \(CGPreflightScreenCaptureAccess())")
        TextRecognizer.warmUp()
        clipboardHistory.start()
        stickyNotes.restoreDesktopNotes()
        displayControl.start()
        #if SCREENCLIP_REMOTE
        remoteControl?.startOnLaunch()
        #endif
        if LoginItemLaunch.shouldShowWindow(for: NSAppleEventManager.shared().currentAppleEvent) {
            showHelp()
            if !shortcutsOK {
                helpWindow?.revealSettings()
                helpWindow?.showFeedback("快捷键被占用，请重新设置", isError: true)
            }
        } else {
            refreshPermissionLabel()
        }
    }

    @discardableResult
    private func add(_ menu: NSMenu, _ title: String, _ action: Selector) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
        entry.target = self; menu.addItem(entry)
        return entry
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        logger.info("Application reopened")
        showHelp(); return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidBecomeActive(_ notification: Notification) {
        helpWindow?.updateLoginItem(loginItems.state)
    }

    @objc func showHelp() {
        captureResult.close()
        clipboardPaster.cancel(); clipboardWindow?.dismiss()
        rememberTarget()
        if helpWindow == nil {
            let icon = Bundle.main.path(forResource: "AppIcon", ofType: "icns").flatMap { NSImage(contentsOfFile: $0) }
            let window = MainWindow(icon: icon)
            window.onCapture = { [weak self] action in
                self?.performCapture(action)
            }
            window.onPermission = { [weak self] in self?.requestPermission() }
            window.onTranslationSettings = { [weak self] in self?.showTranslationSettings() }
            window.onPinImageFile = { [weak self] in self?.pinImageFromFile() }
            window.onLoginItemChange = { [weak self] enabled in
                guard let self else { return }
                let change = self.loginItems.setEnabled(enabled)
                self.helpWindow?.updateLoginItem(change.state)
                if let message = change.errorMessage { self.helpWindow?.showLoginItemError(message) }
            }
            window.onLoginItemSettings = { [weak self] in self?.loginItems.openSettings() }
            window.onBeginRecording = { [weak self] in
                guard let self else { return false }
                guard self.session == nil, !self.selecting else {
                    self.helpWindow?.showFeedback("请先结束当前截图", isError: true)
                    return false
                }
                self.recordingShortcut = true
                self.translationOverlay?.close()
                ShortcutAction.allCases.forEach { self.hotKeys.unregister($0.hotKeyID) }
                return true
            }
            window.onEndRecording = { [weak self] in
                guard let self else { return }
                self.recordingShortcut = false
                if !self.configureShortcuts(self.preferences.bindings, rollback: false) {
                    self.helpWindow?.showFeedback("快捷键被占用，请重新设置", isError: true)
                }
            }
            window.onShortcutChange = { [weak self] action, shortcut in
                guard let self else { return "设置未能保存" }
                let error = self.preferences.change(action, to: shortcut)
                self.refreshPermissionLabel()
                return error
            }
            window.onReset = { [weak self] in
                guard let self else { return "设置未能保存" }
                guard self.session == nil, !self.selecting else { return "请先结束当前截图" }
                let error = self.preferences.reset()
                self.refreshPermissionLabel()
                return error
            }
            helpWindow = window
        }
        refreshPermissionLabel()
        helpWindow?.updateLoginItem(loginItems.state)
        NSApp.activate(ignoringOtherApps: true)
        helpWindow?.makeKeyAndOrderFront(nil)
    }

    private func refreshPermissionLabel() {
        helpWindow?.update(bindings: preferences.bindings, permissionGranted: CGPreflightScreenCaptureAccess())
        for action in ShortcutAction.allCases {
            let title: String
            switch action {
            case .scroll:
                title = "滚动截图 / 完成"
            case .toggleStickyNotes:
                let count = stickyNotes.desktopPinnedCount
                captureMenuItems[action]?.isHidden = count == 0
                if count == 0 {
                    title = action.title
                } else {
                    title = stickyNotes.areDesktopNotesHidden ? "恢复桌面便签 (\(count))" : "隐藏全部便签 (\(count))"
                }
            default:
                title = action.title
            }
            captureMenuItems[action]?.title = title + (preferences.bindings[action].map { "    " + $0.display } ?? "")
        }
    }

    @objc private func showShortcuts() {
        showHelp(); helpWindow?.revealSettings()
    }

    private func configureShortcuts(_ bindings: [ShortcutAction: Shortcut], rollback: Bool) -> Bool {
        ShortcutAction.allCases.forEach { hotKeys.unregister($0.hotKeyID) }
        func install(_ values: [ShortcutAction: Shortcut]) -> Bool {
            var success = true
            for action in ShortcutAction.allCases {
                guard let shortcut = values[action] else { continue }
                let registered = hotKeys.register(id: action.hotKeyID, key: shortcut.keyCode, modifiers: shortcut.modifiers) { [weak self] in
                    self?.performCapture(action)
                }
                if !registered { logger.error("Shortcut registration failed for action \(action.rawValue, privacy: .public)") }
                success = registered && success
            }
            return success
        }
        if install(bindings) { return true }
        if rollback {
            ShortcutAction.allCases.forEach { hotKeys.unregister($0.hotKeyID) }
            if !recordingShortcut { _ = install(preferences.bindings) }
        }
        return false
    }

    private func refreshPinnedMenuItems() {
        let count = pinnedImages.count
        let hasPinned = count > 0
        pinnedSeparatorItem?.isHidden = !hasPinned
        togglePinnedItem?.isHidden = !hasPinned
        closePinnedItem?.isHidden = !hasPinned
        togglePinnedItem?.title = pinnedImages.areHidden ? "显示全部贴图 (\(count))" : "隐藏全部贴图 (\(count))"
        closePinnedItem?.title = "关闭全部贴图 (\(count))"
    }

    private func performCapture(_ action: ShortcutAction) {
        guard NSApp.modalWindow == nil else { return }
        logger.notice("Capture requested: \(action.rawValue, privacy: .public)")
        switch action {
        case .copy: captureSingle()
        case .scroll: captureLong()
        case .translate: captureTranslate()
        case .pinCapture: capturePin()
        case .pinClipboard: pinClipboardImage()
        case .clipboard: showClipboard()
        case .quickStickyNote: quickCreateStickyNote()
        case .stickyNotes: showStickyNotes()
        case .toggleStickyNotes: toggleStickyNotesVisibility()
        }
    }

    @objc private func quickCreateStickyNote() {
        guard NSApp.modalWindow == nil else { return }
        guard session == nil, !selecting else { showToast("请先结束当前截图"); return }
        captureResult.close()
        clipboardPaster.cancel(); clipboardWindow?.dismiss()
        helpWindow?.stopRecording()
        rememberTarget()
        if let app = priorApplication, let bundleID = app.bundleIdentifier {
            stickyNotes.setActiveExternalApp(StickyNoteAppTarget(bundleID: bundleID, name: app.localizedName ?? bundleID), present: false)
        }
        _ = stickyNotes.quickCreateStickyNote()
    }

    @objc private func showStickyNotes() {
        guard NSApp.modalWindow == nil else { return }
        guard session == nil, !selecting else { showToast("请先结束当前截图"); return }
        captureResult.close()
        clipboardPaster.cancel(); clipboardWindow?.dismiss()
        helpWindow?.stopRecording()
        rememberTarget()
        if let app = priorApplication, let bundleID = app.bundleIdentifier {
            stickyNotes.setActiveExternalApp(StickyNoteAppTarget(bundleID: bundleID, name: app.localizedName ?? bundleID), present: false)
        }
        stickyNotes.toggleHub()
    }

    @objc private func toggleStickyNotesVisibility() {
        guard NSApp.modalWindow == nil else { return }
        stickyNotes.toggleAllDesktopHidden()
    }

    @objc private func showClipboard() {
        guard NSApp.modalWindow == nil else { return }
        guard session == nil, !selecting else { showToast("请先结束当前截图"); return }
        clipboardPaster.cancel()
        captureResult.close()
        if clipboardWindow?.isVisible == true { clipboardWindow?.cancelOperation(nil); return }
        helpWindow?.stopRecording(); rememberTarget()
        clipboardTarget = priorApplication.map { ClipboardPasteTarget(application: $0) }
        helpWindow?.orderOut(nil); translationWindow?.cancelAndHide(); translationOverlay?.close()
        if clipboardWindow == nil {
            let window = ClipboardHistoryWindow(history: clipboardHistory)
            window.onAction = { [weak self] action in
                guard let self else { return }
                let target = self.clipboardTarget; self.clipboardTarget = nil
                if action == .copy {
                    target?.application.activate(options: []); self.showToast("已复制"); return
                }
                self.clipboardPaster.paste(to: target, expectedChangeCount: self.clipboardHistory.lastCopiedChangeCount) { [weak self] outcome in
                    switch outcome {
                    case .sent: break
                    case .copiedOnly(let message): self?.showToast(message)
                    case .needsPermission: self?.showPastePermissionNeeded()
                    }
                }
            }
            window.onPinImageData = { [weak self] data in
                guard let self else { return }
                self.clipboardTarget = nil
                do {
                    _ = try self.pinnedImages.pinFromData(data)
                } catch {
                    self.showToast(error.localizedDescription)
                }
            }
            window.onSaveAsStickyNote = { [weak self] text, suggestedTitle in
                guard let self else { return }
                self.clipboardTarget = nil
                _ = self.stickyNotes.createFromClipboard(text: text, suggestedTitle: suggestedTitle, openInHub: true)
                self.showToast("已保存到桌面便签")
            }
            window.onDismiss = { [weak self] reactivateTarget in
                self?.clipboardPaster.cancel()
                if reactivateTarget { self?.clipboardTarget?.application.activate(options: []) }
                self?.clipboardTarget = nil
            }
            clipboardWindow = window
        }
        clipboardWindow?.present(targetName: clipboardTarget?.name)
    }

    private func showPastePermissionNeeded() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert(); alert.messageText = "允许自动粘贴"
        alert.informativeText = "请在“辅助功能”中允许截图助手。内容已复制，授权前可按 ⌘V 手动粘贴。"
        alert.addButton(withTitle: "打开设置"); alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func installEditingMenu() {
        let menu = NSMenu()
        let appItem = NSMenuItem(); let appMenu = NSMenu()
        let quit = NSMenuItem(title: "退出截图助手", action: #selector(quit), keyEquivalent: "q"); quit.target = self
        appMenu.addItem(quit); appItem.submenu = appMenu; menu.addItem(appItem)
        let editItem = NSMenuItem(); let edit = NSMenu(title: "编辑")
        for (title, action, key) in [("剪切", #selector(NSText.cut(_:)), "x"), ("复制", #selector(NSText.copy(_:)), "c"), ("粘贴", #selector(NSText.paste(_:)), "v"), ("全选", #selector(NSText.selectAll(_:)), "a")] {
            edit.addItem(NSMenuItem(title: title, action: action, keyEquivalent: key))
        }
        editItem.submenu = edit; menu.addItem(editItem); NSApp.mainMenu = menu
    }

    @objc private func showTranslationSettings() {
        captureResult.close()
        helpWindow?.stopRecording()
        clipboardPaster.cancel(); clipboardWindow?.dismiss()
        if let window = translationSettingsWindow, window.isVisible {
            NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil); return
        }
        let window = TranslationSettingsWindow(store: translationStore)
        window.onSaved = { [weak self] in
            self?.translationWindow?.settingsChanged(); self?.translationOverlay?.settingsChanged()
        }
        translationSettingsWindow = window
        NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
    }

    private func translateImage(_ image: Raster, sourceApplicationID: String? = nil) {
        if translationWindow == nil {
            let window = TranslationWindow(store: translationStore)
            window.onSettings = { [weak self] in self?.showTranslationSettings() }
            window.onRecapture = { [weak self] in self?.captureTranslate() }
            translationWindow = window
        }
        let sourceID = sourceApplicationID ?? priorApplication?.bundleIdentifier
        translationWindow?.onClipboardWrite = { [weak self] in
            self?.clipboardHistory.noteInternalPasteboardWrite(sourceApplicationID: sourceID)
        }
        translationWindow?.begin(image)
    }

    private func translateInPlace(_ image: Raster, region: CaptureRegion) {
        if translationOverlay == nil {
            let overlay = TranslationOverlayController(store: translationStore)
            overlay.onSettings = { [weak self] in self?.showTranslationSettings() }
            overlay.onRecapture = { [weak self] in self?.captureTranslate() }
            overlay.onClipboardWrite = { [weak self] in
                self?.clipboardHistory.noteInternalPasteboardWrite(sourceApplicationID: self?.priorApplication?.bundleIdentifier)
            }
            overlay.onClose = { [weak self] in
                self?.hotKeys.unregister(CaptureHotKeyID.translationCancel)
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier {
                    self?.restoreTarget()
                }
            }
            translationOverlay = overlay
        }
        translationOverlay?.begin(image, region: region)
        let registered = hotKeys.register(id: CaptureHotKeyID.translationCancel, key: UInt32(kVK_Escape), modifiers: 0) { [weak self] in
            guard let self else { return }
            if NSApp.modalWindow != nil || self.translationSettingsWindow?.isVisible == true { return }
            if self.translationOverlay?.isPresentingPopover == true {
                self.translationOverlay?.dismissExpandedPopover()
                return
            }
            self.translationOverlay?.close()
        }
        if !registered { logger.error("Overlay Escape shortcut registration failed") }
    }

    @objc func requestPermission() {
        if CGPreflightScreenCaptureAccess() {
            refreshPermissionLabel()
            showToast("截图权限已开启")
            return
        }
        _ = CGRequestScreenCaptureAccess()
        refreshPermissionLabel()
        if !CGPreflightScreenCaptureAccess() {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        }
    }

    private func ready() -> Bool {
        guard NSApp.modalWindow == nil, !selecting else { return false }
        if let window = translationSettingsWindow, window.isVisible {
            window.makeKeyAndOrderFront(nil); showToast("请先保存或关闭翻译设置"); return false
        }
        guard CGPreflightScreenCaptureAccess() else {
            logger.notice("Capture blocked because screen permission is unavailable")
            showPermissionNeeded()
            return false
        }
        helpWindow?.stopRecording()
        clipboardPaster.cancel(); clipboardWindow?.dismiss()
        rememberTarget(); helpWindow?.orderOut(nil); translationWindow?.cancelAndHide()
        translationOverlay?.close()
        captureResult.close()
        return true
    }

    private func showPermissionNeeded() {
        guard !permissionAlertVisible else { return }
        permissionAlertVisible = true
        defer { permissionAlertVisible = false }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "需要开启截图权限"
        alert.informativeText = "请在系统设置的“录屏与系统录音”中允许截图助手。"
        alert.addButton(withTitle: "打开设置")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn { requestPermission() }
    }

    private func rememberTarget() {
        if let app = NSWorkspace.shared.frontmostApplication,
           app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           app.bundleIdentifier != "com.apple.WindowManager" { priorApplication = app }
    }

    private func restoreTarget() {
        guard priorApplication?.bundleIdentifier != "com.apple.WindowManager" else { return }
        priorApplication?.activate(options: [])
    }

    private func selectRegion(scrolling: Bool, prompt: String? = nil, completion: @escaping (CaptureSelection) -> Void) {
        selecting = true
        selector.begin(scrolling: scrolling, prompt: prompt) { [weak self] result in
            guard let self else { return }
            self.restoreTarget()
            defer { self.selecting = false }
            switch result {
            case .success(let selected): if let selected { completion(selected) }
            case .failure(let error): self.showError(error.localizedDescription)
            }
        }
    }

    @objc func captureSingle() {
        guard session == nil else { showToast("请先完成或取消当前滚动截图"); return }
        guard ready() else { return }
        selectRegion(scrolling: false) { [weak self] selected in
            guard let self else { return }
            do {
                guard let image = selected.image else { throw CaptureError.noImage }
                try ImageClipboard.copy(image)
                self.clipboardHistory.noteInternalPasteboardWrite(sourceApplicationID: self.priorApplication?.bundleIdentifier)
                self.captureResult.onClipboardWrite = { [weak self] in
                    self?.clipboardHistory.noteInternalPasteboardWrite(sourceApplicationID: self?.priorApplication?.bundleIdentifier)
                }
                self.captureResult.show(image, region: selected.region, message: "已复制图片")
            } catch { self.showError(error.localizedDescription) }
        }
    }

    @objc func captureTranslate() {
        guard session == nil else { showToast("请先完成或取消当前滚动截图"); return }
        guard ready() else { return }
        selectRegion(scrolling: false) { [weak self] selected in
            guard let self else { return }
            guard let image = selected.image else { self.showError(CaptureError.noImage.localizedDescription); return }
            self.translateInPlace(image, region: selected.region)
        }
    }

    @objc func capturePin() {
        guard session == nil else { showToast("请先完成或取消当前滚动截图"); return }
        guard ready() else { return }
        selectRegion(scrolling: false, prompt: "框选截图区域，松开后贴到屏幕 · Esc 取消") { [weak self] selected in
            guard let self else { return }
            guard let image = selected.image else { self.showError(CaptureError.noImage.localizedDescription); return }
            self.pinImage(image, region: selected.region, sourceApplicationID: self.priorApplication?.bundleIdentifier)
        }
    }

    @objc func pinClipboardImage() {
        guard NSApp.modalWindow == nil else { return }
        captureResult.close()
        clipboardPaster.cancel(); clipboardWindow?.dismiss()
        let board = NSPasteboard.general
        let sourceID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        // Direct PNG/TIFF item bytes decode inline; file URL lists offload disk I/O off the main thread.
        let items = board.pasteboardItems ?? []
        let hasDirectItemImage = items.contains { $0.data(forType: .png) != nil || $0.data(forType: .tiff) != nil }
        let fileURLs = items.compactMap { $0.string(forType: .fileURL).flatMap(URL.init(string:)) }.filter(\.isFileURL)
        if !hasDirectItemImage && !fileURLs.isEmpty {
            let fallbackData = board.data(forType: .png) ?? board.data(forType: .tiff)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let result = Result { () -> Raster in
                    for url in fileURLs {
                        if PinnedImageLoader.isLocalRegularImageFile(url),
                           let raster = try? PinnedImageLoader.load(url: url) {
                            return raster
                        }
                    }
                    if let fallbackData, let raster = try? PinnedImageLoader.load(data: fallbackData) {
                        return raster
                    }
                    throw PinnedImageError.noClipboardImage
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    switch result {
                    case .success(let image): self.pinImage(image, region: nil, sourceApplicationID: sourceID)
                    case .failure(let error): self.showToast(error.localizedDescription)
                    }
                }
            }
            return
        }
        do {
            let image = try PinnedImageLoader.loadFromPasteboard(board)
            pinImage(image, region: nil, sourceApplicationID: sourceID)
        } catch {
            showToast(error.localizedDescription)
        }
    }

    @objc func pinImageFromFile() {
        guard NSApp.modalWindow == nil else { return }
        captureResult.close()
        clipboardPaster.cancel(); clipboardWindow?.dismiss()
        let panel = NSOpenPanel()
        panel.title = "选择要固定在屏幕上的图片"
        panel.prompt = "贴到屏幕"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image]
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let urls = panel.urls
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var loaded: [Raster] = []
            var failed: [String] = []
            for url in urls {
                do {
                    loaded.append(try PinnedImageLoader.load(url: url))
                } catch {
                    failed.append(url.lastPathComponent)
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                for image in loaded { self.pinImage(image, region: nil) }
                if !failed.isEmpty {
                    self.showToast("未能打开：\(failed.joined(separator: "、"))")
                }
            }
        }
    }

    @objc private func togglePinnedVisibility() {
        pinnedImages.toggleHideAll()
    }

    @objc private func closeAllPinnedImages() {
        pinnedImages.closeAll()
    }

    private func pinImage(_ image: Raster, region: CaptureRegion?, sourceApplicationID: String? = nil) {
        do {
            _ = try pinnedImages.pin(image, region: region, sourceApplicationID: sourceApplicationID)
        } catch {
            showError(error.localizedDescription)
        }
    }

    @objc func captureLong() {
        if let session { Task { await session.finish() }; return }
        guard ready() else { return }
        let targetPID = priorApplication?.processIdentifier
        let sourceBundleID = priorApplication?.bundleIdentifier
        selectRegion(scrolling: true) { [weak self] selected in
            guard let self else { return }
            let region = selected.region
            let capture = LongCapture(region: region, finishShortcut: self.preferences.bindings[.scroll]?.display,
                                      targetApplicationPID: targetPID)
            self.session = capture
            self.hotKeys.register(id: CaptureHotKeyID.scrollCancel, key: UInt32(kVK_Escape), modifiers: 0) { [weak capture] in capture?.cancel() }
            capture.onEnd = { [weak self] message in
                guard let self else { return }
                self.session = nil; self.hotKeys.unregister(CaptureHotKeyID.scrollCancel)
                if let message {
                    if message.hasPrefix("已复制") { self.showToast(message) }
                    else { self.showError(message) }
                }
            }
            capture.onClipboardWrite = { [weak self] in
                self?.clipboardHistory.noteInternalPasteboardWrite(sourceApplicationID: sourceBundleID)
            }
            capture.onTranslate = { [weak self] image in self?.translateImage(image, sourceApplicationID: sourceBundleID) }
            capture.onCopied = { [weak self] image, message in
                self?.captureResult.onClipboardWrite = { [weak self] in
                    self?.clipboardHistory.noteInternalPasteboardWrite(sourceApplicationID: sourceBundleID)
                }
                self?.captureResult.show(image, region: region, message: message.components(separatedBy: " · ")[0])
            }
            Task { await capture.start() }
        }
    }

    private func showError(_ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert(); alert.messageText = "未能完成截图"
        alert.informativeText = message; alert.addButton(withTitle: "好")
        alert.runModal()
    }

    private func showToast(_ message: String) {
        toast?.close()
        let font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        let textWidth = ceil((message as NSString).size(withAttributes: [.font: font]).width)
        let width = min(380, max(164, textWidth + 44))
        let height: CGFloat = 40
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: width, height: height),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false; panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hidesOnDeactivate = false; panel.hasShadow = true
        panel.ignoresMouseEvents = true; panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let effect = FrostedSurface(frame: CGRect(x: 0, y: 0, width: width, height: height), radius: height / 2)
        let label = NSTextField(labelWithString: message)
        label.font = font; label.textColor = .labelColor; label.lineBreakMode = .byTruncatingTail
        label.alignment = .center; label.frame = CGRect(x: 16, y: 11, width: width - 32, height: 18)
        effect.addSubview(label); panel.contentView = effect
        if let screen = NSScreen.main {
            panel.setFrameOrigin(CGPoint(x: (screen.visibleFrame.midX - width / 2).rounded(), y: screen.visibleFrame.minY + 64))
        }
        panel.orderFrontRegardless(); toast = panel
        Task { [weak self, weak panel] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            panel?.orderOut(nil); panel?.close()
            if self?.toast === panel { self?.toast = nil }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        #if SCREENCLIP_REMOTE
        remoteControl?.shutdownOnAppTerminate()
        #endif
        displayControl.stop()
        displayControlMenuSection?.hideHUD()
        selector.cancel()
        captureResult.close()
        pinnedImages.closeAll()
        stickyNotes.flush()
        clipboardHistory.stop(); clipboardPaster.cancel()
        Task { @MainActor in
            var replied = false
            let replyOnce = {
                guard !replied else { return }
                replied = true
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                replyOnce()
            }
            await clipboardHistory.flush()
            replyOnce()
        }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) {
        #if SCREENCLIP_REMOTE
        remoteControl?.shutdownOnAppTerminate()
        #endif
        displayControl.stop()
        displayControlMenuSection?.hideHUD()
        stickyNotes.flush(); clipboardHistory.stop()
    }
    @objc func quit() {
        #if SCREENCLIP_REMOTE
        remoteControl?.shutdownOnAppTerminate()
        #endif
        displayControl.stop(); displayControlMenuSection?.hideHUD()
        selector.cancel(); captureResult.close(); pinnedImages.closeAll(); stickyNotes.closeAllPanelsOnly(); clipboardHistory.stop(); clipboardPaster.cancel(); clipboardWindow?.close(); session?.cancel(); translationOverlay?.close(); translationWindow?.close(); translationSettingsWindow?.close(); NSApp.terminate(nil)
    }

    #if SCREENCLIP_REMOTE
    private func handleRemoteHostAction(_ action: String) {
        switch action {
        case "screenclip_clipboard", "clipboard":
            showClipboard()
        case "sticky_notes", "screenclip_notes":
            showStickyNotes()
        case "capture", "screenclip_capture":
            captureSingle()
        case "translate", "screenclip_translate":
            captureTranslate()
        default:
            break
        }
    }
    #endif
}

MainActor.assumeIsolated {
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    application.delegate = delegate
    withExtendedLifetime(delegate) { application.run() }
}
