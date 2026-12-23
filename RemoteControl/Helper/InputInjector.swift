import Foundation
import AppKit
import ApplicationServices
import CoreGraphics

// MARK: - 切桌面方向

public enum DesktopSpaceDirection {
    case left
    case right
}

// MARK: - InputInjector（键鼠/分块 Unicode/原生 .privateState ⌃←/⌃→ 切桌面/IPC 热键委托，严格零剪贴板触碰）

public final class InputInjector {
    private struct PendingMouseMove {
        var absolute: (nx: Double, ny: Double)?
        var relativeDX: Double = 0.0
        var relativeDY: Double = 0.0
    }

    private struct PendingScroll {
        var dx: Double = 0.0
        var dy: Double = 0.0
        var smooth: Bool = true
    }

    private let queue = DispatchQueue(label: "com.local.screenclip.remote.input", qos: .userInteractive)
    private let coalesceLock = NSLock()
    private let sharedEventSource: CGEventSource?
    private var targetDisplayID: CGDirectDisplayID
    private var hostProcessID: pid_t?
    private var lastMouseTimestamp: Double = -1.0
    private var pendingMouseMove: PendingMouseMove?
    private var mouseMoveDrainScheduled = false
    private var pendingScroll: PendingScroll?
    private var scrollDrainScheduled = false
    private var pressedButtons: Set<String> = []
    private var pressedKeyCodes: Set<CGKeyCode> = []
    private var activeModifierFlags: CGEventFlags = []

    /// 委托主进程内部直调截图助手自身动作（如 `screenclip_clipboard` ⇧⌘V、`screenclip_notes`）
    public var onInvokeHostAction: ((_ action: String, _ hotkeyId: String?) -> Bool)?

    /// 委托主进程执行手动「安全粘贴」（主进程通过 noteInternalPasteboardWrite 保护剪贴板历史并还原原剪贴板）
    public var onSafePasteRequest: ((_ text: String) -> Bool)?

    public init(targetDisplayID: CGDirectDisplayID = DisplayModeController.primaryDisplayID()) {
        self.targetDisplayID = targetDisplayID
        let src = CGEventSource(stateID: .hidSystemState)
        src?.localEventsSuppressionInterval = 0.0
        self.sharedEventSource = src
    }

    public func updateTargetDisplay(_ displayID: CGDirectDisplayID) {
        queue.async {
            self.targetDisplayID = displayID
        }
    }

    public func updateHostPID(_ pid: pid_t?) {
        queue.async {
            self.hostProcessID = pid
        }
    }

    /// 断开或结束会话前释放所有未抬起的鼠标按键和键盘按键，防止卡键
    public func releaseAllPressedInputs() {
        coalesceLock.lock()
        pendingMouseMove = nil
        mouseMoveDrainScheduled = false
        pendingScroll = nil
        scrollDrainScheduled = false
        lastMouseTimestamp = -1.0
        coalesceLock.unlock()

        queue.sync {
            let loc = Self.currentCursorLocation()
            let src = self.eventSource()
            for btn in self.pressedButtons {
                let (upType, cgBtn) = Self.mouseUpDescriptor(for: btn)
                if let ev = CGEvent(mouseEventSource: src, mouseType: upType, mouseCursorPosition: loc, mouseButton: cgBtn) {
                    ev.flags = []
                    ev.post(tap: .cghidEventTap)
                }
            }
            self.pressedButtons.removeAll()

            for kc in self.pressedKeyCodes {
                if let up = CGEvent(keyboardEventSource: src, virtualKey: kc, keyDown: false) {
                    up.flags = []
                    up.post(tap: .cghidEventTap)
                }
            }
            self.pressedKeyCodes.removeAll()
            self.activeModifierFlags = []
        }
    }

    // MARK: - 鼠标移动 / 点击 / 拖拽 / 滚轮

    /// 处理鼠标移动（支持归一化绝对坐标 nx/ny 最新帧合并与相对位移 dx/dy 累加，按单调时间戳过滤无序旧包）
    public func handleMouseMove(dx: Double?, dy: Double?, nx: Double?, ny: Double?, timestamp: Double?) {
        let hasAbsolute = (nx != nil && ny != nil)
        let hasRelative = (!hasAbsolute && dx != nil && dy != nil)
        guard hasAbsolute || hasRelative else { return }

        var shouldScheduleDrain = false
        coalesceLock.lock()
        if let ts = timestamp, ts > 0 {
            if lastMouseTimestamp > 0 && ts < lastMouseTimestamp {
                // 丢弃无序 mouse 通道或网络乱序到达的过时移动包
                coalesceLock.unlock()
                return
            }
            lastMouseTimestamp = ts
        }

        var next = pendingMouseMove ?? PendingMouseMove()
        if let nx, let ny {
            // 绝对坐标直接覆盖旧中间帧，零积压、零拖尾
            next.absolute = (nx: nx, ny: ny)
            next.relativeDX = 0.0
            next.relativeDY = 0.0
        } else if let dx, let dy {
            // 相对位移合并累加，确保快速滑动不丢总位移
            next.relativeDX += dx
            next.relativeDY += dy
        }
        pendingMouseMove = next
        if !mouseMoveDrainScheduled {
            mouseMoveDrainScheduled = true
            shouldScheduleDrain = true
        }
        coalesceLock.unlock()

        if shouldScheduleDrain {
            queue.async { [weak self] in
                self?.drainPendingMouseMoveOnQueue()
            }
        }
    }

    private func drainPendingMouseMoveOnQueue() {
        coalesceLock.lock()
        let pending = pendingMouseMove
        pendingMouseMove = nil
        mouseMoveDrainScheduled = false
        coalesceLock.unlock()

        guard let pending else { return }
        applyMouseMoveOnQueue(pending)
    }

    private func flushPendingMouseMoveOnQueue(applyToSystem: Bool) {
        coalesceLock.lock()
        let pending = pendingMouseMove
        pendingMouseMove = nil
        coalesceLock.unlock()

        if applyToSystem, let pending {
            applyMouseMoveOnQueue(pending)
        }
    }

    private func applyMouseMoveOnQueue(_ pending: PendingMouseMove) {
        let bounds = CGDisplayBounds(self.targetDisplayID)
        guard bounds.width > 0 && bounds.height > 0 else { return }

        var nextPoint: CGPoint
        if let abs = pending.absolute {
            let clampedX = min(max(abs.nx, 0.0), 1.0)
            let clampedY = min(max(abs.ny, 0.0), 1.0)
            nextPoint = CGPoint(
                x: bounds.origin.x + clampedX * (bounds.width - 1.0),
                y: bounds.origin.y + clampedY * (bounds.height - 1.0)
            )
            if pending.relativeDX != 0.0 || pending.relativeDY != 0.0 {
                nextPoint = CGPoint(
                    x: min(max(nextPoint.x + pending.relativeDX, bounds.minX), bounds.maxX - 1.0),
                    y: min(max(nextPoint.y + pending.relativeDY, bounds.minY), bounds.maxY - 1.0)
                )
            }
        } else {
            let cur = Self.currentCursorLocation()
            let rawX = cur.x + pending.relativeDX
            let rawY = cur.y + pending.relativeDY
            nextPoint = CGPoint(
                x: min(max(rawX, bounds.minX), bounds.maxX - 1.0),
                y: min(max(rawY, bounds.minY), bounds.maxY - 1.0)
            )
        }

        let src = self.eventSource()
        let eventType: CGEventType
        let button: CGMouseButton
        if self.pressedButtons.contains("left") {
            eventType = .leftMouseDragged
            button = .left
        } else if self.pressedButtons.contains("right") {
            eventType = .rightMouseDragged
            button = .right
        } else if self.pressedButtons.contains("middle") {
            eventType = .otherMouseDragged
            button = .center
        } else {
            eventType = .mouseMoved
            button = .left
        }

        if let ev = CGEvent(mouseEventSource: src, mouseType: eventType, mouseCursorPosition: nextPoint, mouseButton: button) {
            // 无条件显式写入 flags（空时明确为 []），防止继承外部或历史 HID 残留的 Ctrl 等修饰键
            ev.flags = self.activeModifierFlags
            ev.post(tap: .cghidEventTap)
        }
    }

    public func handleMouseButton(button rawButton: String, isDown: Bool, clicks: Int = 1, nx: Double? = nil, ny: Double? = nil) {
        queue.async {
            // 点击前确保已应用最新挂起移动（若点击自带明确绝对坐标，则直接丢弃早先挂起移动以点击坐标为准）
            let hasExplicitCoords = (nx != nil && ny != nil)
            self.flushPendingMouseMoveOnQueue(applyToSystem: !hasExplicitCoords)

            let btnName = rawButton.lowercased()
            let point = self.resolvePoint(nx: nx, ny: ny)
            let src = self.eventSource()

            let eventType: CGEventType
            let cgBtn: CGMouseButton
            if isDown {
                self.pressedButtons.insert(btnName)
                (eventType, cgBtn) = Self.mouseDownDescriptor(for: btnName)
            } else {
                self.pressedButtons.remove(btnName)
                (eventType, cgBtn) = Self.mouseUpDescriptor(for: btnName)
            }

            if let ev = CGEvent(mouseEventSource: src, mouseType: eventType, mouseCursorPosition: point, mouseButton: cgBtn) {
                ev.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clicks)))
                // 无条件显式写入 flags（空时明确为 []），根治 Ctrl+左键 误触发右键菜单
                ev.flags = self.activeModifierFlags
                ev.post(tap: .cghidEventTap)
            }
        }
    }

    public func handleMouseClick(button rawButton: String, clicks: Int = 1, nx: Double? = nil, ny: Double? = nil) {
        queue.async {
            let hasExplicitCoords = (nx != nil && ny != nil)
            self.flushPendingMouseMoveOnQueue(applyToSystem: !hasExplicitCoords)

            let btnName = rawButton.lowercased()
            let point = self.resolvePoint(nx: nx, ny: ny)
            let src = self.eventSource()
            let (downType, cgBtn) = Self.mouseDownDescriptor(for: btnName)
            let (upType, _) = Self.mouseUpDescriptor(for: btnName)
            let count = max(1, min(clicks, 3))

            for clickIdx in 1...count {
                if let down = CGEvent(mouseEventSource: src, mouseType: downType, mouseCursorPosition: point, mouseButton: cgBtn),
                   let up = CGEvent(mouseEventSource: src, mouseType: upType, mouseCursorPosition: point, mouseButton: cgBtn) {
                    down.setIntegerValueField(.mouseEventClickState, value: Int64(clickIdx))
                    up.setIntegerValueField(.mouseEventClickState, value: Int64(clickIdx))
                    // 无条件显式写入 flags（空时明确为 []），根治点击继承残留 Ctrl 变右键
                    down.flags = self.activeModifierFlags
                    up.flags = self.activeModifierFlags
                    down.post(tap: .cghidEventTap)
                    usleep(12_000)
                    up.post(tap: .cghidEventTap)
                    if clickIdx < count {
                        usleep(30_000)
                    }
                }
            }
        }
    }

    /// 平滑滚轮注入（默认像素级，原子累加合并连续 dx/dy，彻底消除高频滚动队列积压延迟）
    public func handleScroll(dx: Double, dy: Double, smooth: Bool = true) {
        guard dx != 0.0 || dy != 0.0 else { return }

        var shouldScheduleDrain = false
        coalesceLock.lock()
        var next = pendingScroll ?? PendingScroll(dx: 0.0, dy: 0.0, smooth: smooth)
        next.dx += dx
        next.dy += dy
        next.smooth = smooth
        pendingScroll = next
        if !scrollDrainScheduled {
            scrollDrainScheduled = true
            shouldScheduleDrain = true
        }
        coalesceLock.unlock()

        if shouldScheduleDrain {
            queue.async { [weak self] in
                self?.drainPendingScrollOnQueue()
            }
        }
    }

    private func drainPendingScrollOnQueue() {
        coalesceLock.lock()
        let pending = pendingScroll
        pendingScroll = nil
        scrollDrainScheduled = false
        coalesceLock.unlock()

        guard let pending else { return }
        let wheelY = Int32(pending.dy.rounded())
        let wheelX = Int32(pending.dx.rounded())
        guard wheelY != 0 || wheelX != 0 else { return }

        let src = self.eventSource()
        let units: CGScrollEventUnit = pending.smooth ? .pixel : .line
        if let ev = CGEvent(scrollWheelEvent2Source: src, units: units, wheelCount: 2, wheel1: wheelY, wheel2: wheelX, wheel3: 0) {
            if pending.smooth {
                // 补齐 macOS 连续触控板像素滚动字段（不写未配对 scrollPhase，确保 100% 兼容浏览器/Electron/原生 App）
                ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(wheelY))
                ev.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: pending.dy)
                ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(wheelX))
                ev.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: pending.dx)
            }
            ev.flags = self.activeModifierFlags
            ev.post(tap: .cghidEventTap)
        }
    }

    // MARK: - 文本输入（逐标量零污染 Unicode 注入，全程 0 触碰 NSPasteboard）

    /// 将文本按逐个 UnicodeScalar 安全注入（\r 忽略、\n 转为真实 Return 键、其余单标量 UTF-16 含完整代理对注入），
    /// 显式清空事件 flags 以兼容 Electron / Chromium / ChatGPT 与系统中文输入法激活态，全程绝不触碰剪贴板（PROTECT-2）。
    public func injectUnicodeText(_ text: String, completion: (() -> Void)? = nil) {
        queue.async {
            let src = self.eventSource()
            for scalar in text.unicodeScalars {
                if scalar == "\r" {
                    continue
                }
                if scalar == "\n" {
                    if let down = CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: true),
                       let up = CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: false) {
                        down.flags = []
                        up.flags = []
                        down.post(tap: .cghidEventTap)
                        up.post(tap: .cghidEventTap)
                    }
                    usleep(2_000)
                    continue
                }
                let units = Array(scalar.utf16)
                guard !units.isEmpty else { continue }
                if let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                   let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
                    down.flags = []
                    up.flags = []
                    down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                    down.post(tap: .cghidEventTap)
                    up.post(tap: .cghidEventTap)
                }
                usleep(2_000)
            }
            completion?()
        }
    }

    /// 显式手动「安全粘贴」模式：委托给主进程经 IPC 执行（由主进程走 noteInternalPasteboardWrite）
    public func requestSafePaste(_ text: String) -> Bool {
        guard !text.isEmpty else { return true }
        return onSafePasteRequest?(text) ?? false
    }

    /// 精确批量退格（支持语音一键撤回本句）：安全钳位 1...500，逐次发送干净 kVK_Delete (0x33)，
    /// 显式清零事件 flags、零剪贴板触碰、绝不残留修饰键。
    public func injectBackspaceRepeat(count: Int) {
        let clamped = max(1, min(500, count))
        queue.async { [weak self] in
            guard let self else { return }
            let src = self.eventSource()
            for _ in 0..<clamped {
                if let down = CGEvent(keyboardEventSource: src, virtualKey: 0x33, keyDown: true),
                   let up = CGEvent(keyboardEventSource: src, virtualKey: 0x33, keyDown: false) {
                    down.flags = []
                    up.flags = []
                    down.post(tap: .cghidEventTap)
                    up.post(tap: .cghidEventTap)
                }
                usleep(2_500)
            }
        }
    }

    /// 实时语音增量编辑注入（单次串行队列原子执行：先发 deleteCount 次干净退格 0x33，再逐标量注入 appendText Unicode），
    /// 全程零剪贴板触碰（PROTECT-2），确保改同音字时不乱序、不被其他键鼠事件插队。
    public func injectIncrementalEdit(deleteCount: Int, appendText: String) {
        let clampedDelete = max(0, min(500, deleteCount))
        guard clampedDelete > 0 || !appendText.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let src = self.eventSource()
            if clampedDelete > 0 {
                for _ in 0..<clampedDelete {
                    if let down = CGEvent(keyboardEventSource: src, virtualKey: 0x33, keyDown: true),
                       let up = CGEvent(keyboardEventSource: src, virtualKey: 0x33, keyDown: false) {
                        down.flags = []
                        up.flags = []
                        down.post(tap: .cghidEventTap)
                        up.post(tap: .cghidEventTap)
                    }
                    usleep(2_500)
                }
            }
            for scalar in appendText.unicodeScalars {
                if scalar == "\r" {
                    continue
                }
                if scalar == "\n" {
                    if let down = CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: true),
                       let up = CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: false) {
                        down.flags = []
                        up.flags = []
                        down.post(tap: .cghidEventTap)
                        up.post(tap: .cghidEventTap)
                    }
                    usleep(2_000)
                    continue
                }
                let units = Array(scalar.utf16)
                guard !units.isEmpty else { continue }
                if let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                   let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
                    down.flags = []
                    up.flags = []
                    down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                    down.post(tap: .cghidEventTap)
                    up.post(tap: .cghidEventTap)
                }
                usleep(2_000)
            }
        }
    }

    /// 异步等待当前已入队的全部键鼠/语音退格与字符注入在串行队列上执行完毕（零阻塞死锁）
    public func drainPendingEventsAsync() async {
        await withCheckedContinuation { cont in
            queue.async {
                cont.resume()
            }
        }
    }

    // MARK: - 键盘事件与快捷键注入

    /// 处理按下/抬起/单击键盘事件；高危系统电源/锁屏键直接拦截，命中 ⇧⌘V 优先委托主进程 IPC 内部直调。
    @discardableResult
    public func handleKeyEvent(code: String, modifiers: [String] = [], isDown: Bool? = nil) -> Bool {
        if W3CKeyMap.isBlockedSystemShortcut(code: code, modifiers: modifiers) {
            return false
        }

        // 命中截图助手自身 ⇧⌘V 热键时优先走主进程 IPC 内部直调（GREEN_LOCK-2）
        if (isDown == nil || isDown == true),
           W3CKeyMap.isScreenClipClipboardHotkey(code: code, modifiers: modifiers),
           let handler = onInvokeHostAction,
           handler("screenclip_clipboard", "screenclip_clipboard") {
            return true
        }

        guard let keyCode = W3CKeyMap.keyCode(for: code) else {
            return false
        }
        let extraFlags = W3CKeyMap.eventFlags(from: modifiers)

        queue.async {
            let src = self.eventSource()
            if let isDown {
                self.updateModifierTracking(code: code, isDown: isDown)
                let combinedFlags = self.activeModifierFlags.union(extraFlags)
                if let ev = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: isDown) {
                    ev.flags = combinedFlags
                    ev.post(tap: .cghidEventTap)
                }
                if isDown {
                    self.pressedKeyCodes.insert(keyCode)
                } else {
                    self.pressedKeyCodes.remove(keyCode)
                }
            } else {
                // 单次完整按键（Down + 20ms + Up）
                let combinedFlags = self.activeModifierFlags.union(extraFlags)
                if let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
                   let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) {
                    down.flags = combinedFlags
                    up.flags = combinedFlags
                    down.post(tap: .cghidEventTap)
                    usleep(20_000)
                    up.post(tap: .cghidEventTap)
                }
            }
        }
        return true
    }

    // MARK: - 左右切桌面（方案 A：统一走第一阶段实测最稳的 .privateState 原生 ⌃← / ⌃→，彻底杜绝全屏/焦点错乱与跳回桌面 1）

    @discardableResult
    public func switchDesktopSpace(_ direction: DesktopSpaceDirection) -> Bool {
        guard AXIsProcessTrusted() || CGPreflightPostEventAccess() else {
            return false
        }

        queue.async { [weak self] in
            self?.postControlArrowSpaceSwitch(direction)
        }
        return true
    }

    private func postControlArrowSpaceSwitch(_ direction: DesktopSpaceDirection) {
        let kc: CGKeyCode = (direction == .left) ? 0x7B : 0x7C
        // 使用独立 .privateState 事件源，确保切桌面的 .maskControl 绝不污染全局 .hidSystemState 修饰键状态
        let privateSrc = CGEventSource(stateID: .privateState)
        privateSrc?.localEventsSuppressionInterval = 0.0
        if let down = CGEvent(keyboardEventSource: privateSrc, virtualKey: kc, keyDown: true),
           let up = CGEvent(keyboardEventSource: privateSrc, virtualKey: kc, keyDown: false) {
            let flags: CGEventFlags = [.maskControl, .maskSecondaryFn]
            down.flags = flags
            up.flags = flags
            down.post(tap: .cghidEventTap)
            usleep(12_000)
            up.post(tap: .cghidEventTap)
            // 抬起后留 12ms 间隔，保证连续快速点击时 Dock 每一拍都稳定响应
            usleep(12_000)
        }
    }

    // MARK: - 统一执行自定义动作（切桌面 / 截图助手自身热键 / keys 组合键）

    @discardableResult
    public func performAction(
        name: String,
        code: String? = nil,
        modifiers: [String]? = nil,
        keys: [String]? = nil,
        hotkeyId: String? = nil
    ) -> Bool {
        let primaryAction = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effectiveId = (hotkeyId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // 拦截至关重要的高危系统动作名
        if ["lock_screen", "power", "shutdown", "sleep", "log_out", "logout", "restart"].contains(primaryAction)
            || ["lock_screen", "power", "shutdown", "sleep", "log_out", "logout", "restart"].contains(effectiveId) {
            return false
        }

        if primaryAction == "space_left" || primaryAction == "spaceleft" || effectiveId == "space_left" {
            return switchDesktopSpace(.left)
        }
        if primaryAction == "space_right" || primaryAction == "spaceright" || effectiveId == "space_right" {
            return switchDesktopSpace(.right)
        }
        if W3CKeyMap.isHostIPCAction(primaryAction) || W3CKeyMap.isHostIPCAction(effectiveId) {
            let targetAction = W3CKeyMap.isHostIPCAction(primaryAction) ? primaryAction : effectiveId
            if let handler = onInvokeHostAction, handler(targetAction, hotkeyId ?? targetAction) {
                return true
            }
            // 纯局域网无主进程测试模式回退
            if targetAction == "screenclip_clipboard" || targetAction == "clipboard" {
                return handleKeyEvent(code: "KeyV", modifiers: ["shift", "cmd"], isDown: nil)
            }
            return false
        }

        // 支持 PWA shortcut_action 的 action == "key_combo" + keys: ["MetaLeft", "Tab"] 数组格式
        if let keys, !keys.isEmpty, let combo = W3CKeyMap.splitKeyCombo(keys) {
            return handleKeyEvent(code: combo.code, modifiers: combo.modifiers, isDown: nil)
        }

        if let code, !code.isEmpty {
            return handleKeyEvent(code: code, modifiers: modifiers ?? [], isDown: nil)
        }
        return false
    }

    // MARK: - 私有辅助

    private func eventSource() -> CGEventSource? {
        if let sharedEventSource {
            return sharedEventSource
        }
        let fallback = CGEventSource(stateID: .hidSystemState)
        fallback?.localEventsSuppressionInterval = 0.0
        return fallback
    }

    private func resolvePoint(nx: Double?, ny: Double?) -> CGPoint {
        if let nx, let ny {
            let bounds = CGDisplayBounds(targetDisplayID)
            if bounds.width > 0 && bounds.height > 0 {
                return CGPoint(
                    x: bounds.origin.x + min(max(nx, 0.0), 1.0) * (bounds.width - 1.0),
                    y: bounds.origin.y + min(max(ny, 0.0), 1.0) * (bounds.height - 1.0)
                )
            }
        }
        return Self.currentCursorLocation()
    }

    private static func currentCursorLocation() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    private static func mouseDownDescriptor(for button: String) -> (CGEventType, CGMouseButton) {
        switch button {
        case "right", "2":
            return (.rightMouseDown, .right)
        case "middle", "1":
            return (.otherMouseDown, .center)
        default:
            return (.leftMouseDown, .left)
        }
    }

    private static func mouseUpDescriptor(for button: String) -> (CGEventType, CGMouseButton) {
        switch button {
        case "right", "2":
            return (.rightMouseUp, .right)
        case "middle", "1":
            return (.otherMouseUp, .center)
        default:
            return (.leftMouseUp, .left)
        }
    }

    private func updateModifierTracking(code: String, isDown: Bool) {
        let flag: CGEventFlags?
        switch code {
        case "ShiftLeft", "ShiftRight": flag = .maskShift
        case "ControlLeft", "ControlRight": flag = .maskControl
        case "AltLeft", "AltRight", "OptionLeft", "OptionRight": flag = .maskAlternate
        case "MetaLeft", "MetaRight", "CommandLeft", "CommandRight", "OSLeft", "OSRight": flag = .maskCommand
        case "Fn", "Function": flag = .maskSecondaryFn
        default: flag = nil
        }
        guard let flag else { return }
        if isDown {
            activeModifierFlags.insert(flag)
        } else {
            activeModifierFlags.remove(flag)
        }
    }
}
