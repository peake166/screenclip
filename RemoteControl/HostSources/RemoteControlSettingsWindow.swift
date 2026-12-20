import AppKit

// MARK: - 精品极简苹果原生「远程控制面板」（零紫点待命 + IPv4/IPv6 + 默认折叠 PIN 配对）

@MainActor
public final class RemoteControlPanelWindow: NSPanel, NSWindowDelegate {
    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { true }

    public struct ViewState: Equatable {
        public let isRunning: Bool
        public let lanIP: String
        public let publicIPv6: String?
        public let companionPort: UInt16
        public let companionToken: String
        public let sunshineInstalled: Bool
        public let sunshineRunning: Bool
        public let sunshinePermissionMissing: Bool
        public let usingCustomCursorlessSunshine: Bool
        public let accessibilityGranted: Bool
        public let displayPreset: String
        public let ddcDimmed: Bool
        public let standbyModeEnabled: Bool
        public let preventSystemSleepInStandby: Bool
        public let lockAndSleepOnDisconnect: Bool
        public let headlessVirtualActive: Bool
        public let onlineDisplayCount: Int

        public init(
            isRunning: Bool,
            lanIP: String,
            publicIPv6: String? = nil,
            companionPort: UInt16,
            companionToken: String,
            sunshineInstalled: Bool,
            sunshineRunning: Bool,
            sunshinePermissionMissing: Bool = false,
            usingCustomCursorlessSunshine: Bool = false,
            accessibilityGranted: Bool = true,
            displayPreset: String = "original",
            ddcDimmed: Bool = false,
            standbyModeEnabled: Bool = false,
            preventSystemSleepInStandby: Bool = true,
            lockAndSleepOnDisconnect: Bool = true,
            headlessVirtualActive: Bool = false,
            onlineDisplayCount: Int = 1
        ) {
            self.isRunning = isRunning
            self.lanIP = lanIP
            self.publicIPv6 = publicIPv6
            self.companionPort = companionPort
            self.companionToken = companionToken
            self.sunshineInstalled = sunshineInstalled
            self.sunshineRunning = sunshineRunning
            self.sunshinePermissionMissing = sunshinePermissionMissing
            self.usingCustomCursorlessSunshine = usingCustomCursorlessSunshine
            self.accessibilityGranted = accessibilityGranted
            self.displayPreset = displayPreset
            self.ddcDimmed = ddcDimmed
            self.standbyModeEnabled = standbyModeEnabled
            self.preventSystemSleepInStandby = preventSystemSleepInStandby
            self.lockAndSleepOnDisconnect = lockAndSleepOnDisconnect
            self.headlessVirtualActive = headlessVirtualActive
            self.onlineDisplayCount = onlineDisplayCount
        }
    }

    public var onToggleRemote: (() -> Void)?
    public var onStopAndRestore: (() -> Void)?
    public var onToggleStandbyMode: ((Bool) -> Void)?
    public var onTogglePreventSystemSleep: ((Bool) -> Void)?
    public var onToggleLockOnDisconnect: ((Bool) -> Void)?
    public var onStartRemoteNow: (() -> Void)?
    public var onCopyText: ((_ text: String, _ toast: String) -> Void)?
    public var onRegenerateToken: (() -> Void)?
    public var onSubmitSunshinePIN: ((_ pin: String) -> Void)?

    private let statusPill = TagPillView(text: "● 已停止", symbolName: nil, tone: .slate)

    // 卡片 1：待命与安全锁屏（3 个清爽原生开关）
    private let standbyCheckbox = NSButton(checkboxWithTitle: "零紫点远控待命（推荐）", target: nil, action: nil)
    private let preventSleepCheckbox = NSButton(checkboxWithTitle: "待命期间防系统休眠断网", target: nil, action: nil)
    private let lockOnDisconnectCheckbox = NSButton(checkboxWithTitle: "退出远控后自动锁屏（由系统自然息屏）", target: nil, action: nil)

    // 卡片 2：连接地址与配对码（局域网 IP + 外网 IPv6 + 8 位伴随配对码）
    private let lanValueLabel = NSTextField(labelWithString: "")
    private let ipv6ValueLabel = NSTextField(labelWithString: "")
    private let copyIPv6Btn = PillActionButton(title: "复制", symbolName: "doc.on.doc", style: .subtle)
    private let tokenValueLabel = NSTextField(labelWithString: "")

    // 折叠区：首次配对新手机（4 位 Sunshine PIN）
    private let pairDisclosureBtn = PillActionButton(title: "首次配对新手机", symbolName: "chevron.right", style: .subtle)
    private let pairingCard = InsetCardView(radius: 12)
    private let sunshineStatusPill = TagPillView(text: "未运行", symbolName: nil, tone: .slate)
    private let sunshineHintLabel = NSTextField(wrappingLabelWithString: "")
    private let pinField = NSTextField()
    private let submitPinBtn = PillActionButton(title: "提交 PIN", symbolName: "checkmark.shield.fill", style: .tinted(.blue))
    private let pinFeedbackLabel = NSTextField(wrappingLabelWithString: "")

    // 权限轻提醒（仅在缺失时展示一行）
    private let accessibilityHintLabel = NSTextField(wrappingLabelWithString: "请前往「系统设置 → 隐私与安全性 → 辅助功能」勾选本测试版截图助手，以启用远程解锁与切屏。")

    // 底部操作按钮
    private let wakeNowBtn = PillActionButton(title: "立即开启远程", symbolName: "play.fill", style: .tinted(.blue))
    private let primaryActionBtn = PillActionButton(title: "立即开启远程", symbolName: "play.fill", style: .primary(.blue))

    private var isPairingExpanded = false
    private var currentState: ViewState

    public init(state: ViewState) {
        self.currentState = state
        super.init(
            contentRect: CGRect(x: 0, y: 0, width: 472, height: 420),
            styleMask: [.titled, .fullSizeContentView, .closable],
            backing: .buffered,
            defer: false
        )

        title = "远程控制面板"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isReleasedWhenClosed = false
        isFloatingPanel = true
        hidesOnDeactivate = false
        level = .floating
        isMovable = true
        isMovableByWindowBackground = true
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(button)?.isHidden = true
        }
        delegate = self

        let effect = FrostedSurface(radius: 16)
        contentView = effect

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 12
        root.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(root)

        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 18),
            root.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -18),
            root.topAnchor.constraint(equalTo: effect.topAnchor, constant: 16),
            root.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -16)
        ])

        // 顶部标题栏（精致层次 SF Symbol + 状态胶囊 + 圆形关闭按钮）
        let titleIcon = makeHierarchicalIcon("display.and.arrow.down", pointSize: 15, weight: .semibold, color: .screenClipAccent)
        let titleLabel = NSTextField(labelWithString: "远程控制")
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        let titleGroup = NSStackView(views: [titleIcon, titleLabel])
        titleGroup.alignment = .centerY
        titleGroup.spacing = 7

        let topCloseBtn = PillActionButton(title: "", symbolName: "xmark", style: .iconCircle, target: self, action: #selector(closeClicked))
        topCloseBtn.fixedHeight = 24
        topCloseBtn.setAccessibilityLabel("关闭远程控制面板")
        topCloseBtn.toolTip = "关闭窗口（不影响远程待命或连接）"

        let headerRow = NSStackView(views: [titleGroup, NSView(), statusPill, topCloseBtn])
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        root.addArrangedSubview(headerRow)

        // 卡片 1：待命与安全锁屏
        root.addArrangedSubview(buildStandbyCard())

        // 卡片 2：连接地址与配对码
        root.addArrangedSubview(buildConnectionCard())

        // 折叠区：首次配对新手机（默认收起，保持界面清爽）
        configurePairingCard()
        pairingCard.isHidden = true
        root.addArrangedSubview(pairingCard)

        // 缺辅助功能权限时仅展示一行温和提醒
        accessibilityHintLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        accessibilityHintLabel.textColor = ScreenClipTone.amber.foreground
        accessibilityHintLabel.isHidden = true
        root.addArrangedSubview(accessibilityHintLabel)

        root.addArrangedSubview(HairlineDivider(vertical: false))

        // 底部主操作栏（左：首次配对折叠开关，右：次按钮 + 主按钮）
        pairDisclosureBtn.target = self
        pairDisclosureBtn.action = #selector(togglePairingSectionClicked)
        pairDisclosureBtn.fixedHeight = 28
        pairDisclosureBtn.horizontalPadding = 10

        wakeNowBtn.target = self
        wakeNowBtn.action = #selector(wakeNowClicked)
        wakeNowBtn.fixedHeight = 30
        wakeNowBtn.horizontalPadding = 12
        wakeNowBtn.isHidden = true

        primaryActionBtn.target = self
        primaryActionBtn.action = #selector(primaryActionClicked)
        primaryActionBtn.fixedHeight = 30
        primaryActionBtn.horizontalPadding = 14

        let footerRow = NSStackView(views: [pairDisclosureBtn, NSView(), wakeNowBtn, primaryActionBtn])
        footerRow.alignment = .centerY
        footerRow.spacing = 8
        root.addArrangedSubview(footerRow)

        for sub in root.arrangedSubviews {
            sub.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        }

        apply(state: state)
        resizeToFitContent()
        center()
    }

    /// 供单元测试核验折叠区当前展开态
    public var isPairingSectionExpanded: Bool {
        isPairingExpanded
    }

    public func setPairingSectionExpanded(_ expanded: Bool) {
        isPairingExpanded = expanded
        pairingCard.isHidden = !expanded
        pairDisclosureBtn.symbolName = expanded ? "chevron.down" : "chevron.right"
        resizeToFitContent()
    }

    public func apply(state: ViewState) {
        currentState = state

        if state.isRunning {
            if state.sunshinePermissionMissing {
                statusPill.text = "● 缺录屏权限"
                statusPill.tone = .amber
            } else if state.sunshineRunning && state.headlessVirtualActive {
                statusPill.text = "● 虚拟横屏兜底"
                statusPill.tone = .blue
            } else if state.sunshineRunning {
                statusPill.text = "● 远控连接中"
                statusPill.tone = .green
            } else if state.standbyModeEnabled {
                statusPill.text = "● 零紫点待命中"
                statusPill.tone = .teal
            } else {
                statusPill.text = "● 伴随在线"
                statusPill.tone = .teal
            }

            let isStandbyIdle = state.standbyModeEnabled && !state.sunshineRunning
            wakeNowBtn.isHidden = !isStandbyIdle
            primaryActionBtn.title = isStandbyIdle ? "停止待命" : "停止远控并还原"
            primaryActionBtn.symbolName = "stop.circle.fill"
            primaryActionBtn.pillStyle = .primary(.red)
        } else {
            statusPill.text = "● 已停止"
            statusPill.tone = .slate
            wakeNowBtn.isHidden = true
            primaryActionBtn.title = "立即开启远程"
            primaryActionBtn.symbolName = "play.fill"
            primaryActionBtn.pillStyle = .primary(.blue)
        }

        standbyCheckbox.state = state.standbyModeEnabled ? .on : .off
        preventSleepCheckbox.state = state.preventSystemSleepInStandby ? .on : .off
        preventSleepCheckbox.isEnabled = state.standbyModeEnabled
        lockOnDisconnectCheckbox.state = state.lockAndSleepOnDisconnect ? .on : .off

        lanValueLabel.stringValue = state.lanIP
        if let v6 = state.publicIPv6, !v6.isEmpty {
            ipv6ValueLabel.stringValue = v6
            ipv6ValueLabel.textColor = .labelColor
            ipv6ValueLabel.toolTip = v6
            copyIPv6Btn.isHidden = false
        } else {
            ipv6ValueLabel.stringValue = "未检测到公网 IPv6"
            ipv6ValueLabel.textColor = .screenClipSecondaryLabel
            ipv6ValueLabel.toolTip = nil
            copyIPv6Btn.isHidden = true
        }
        tokenValueLabel.stringValue = state.companionToken

        if !state.sunshineInstalled {
            sunshineStatusPill.text = "未安装"
            sunshineStatusPill.tone = .amber
            sunshineHintLabel.stringValue = "未检测到 Sunshine.app，请安装后重新开启远程控制。"
            sunshineHintLabel.textColor = ScreenClipTone.amber.foreground
            pinField.isEnabled = false
            submitPinBtn.isEnabled = false
            if !isPairingExpanded {
                setPairingSectionExpanded(true)
            }
        } else if state.sunshinePermissionMissing {
            sunshineStatusPill.text = "缺录屏权限"
            sunshineStatusPill.tone = .amber
            let appLabel = state.usingCustomCursorlessSunshine ? "ScreenClipSunshine" : "Sunshine"
            sunshineHintLabel.stringValue = "请在「系统设置 → 隐私与安全性 → 录屏与系统录音」勾选 \(appLabel)。"
            sunshineHintLabel.textColor = ScreenClipTone.amber.foreground
            pinField.isEnabled = state.sunshineRunning
            submitPinBtn.isEnabled = state.sunshineRunning
            if !isPairingExpanded {
                setPairingSectionExpanded(true)
            }
        } else if state.sunshineRunning {
            sunshineStatusPill.text = state.usingCustomCursorlessSunshine ? "无光标版在线" : "运行中"
            sunshineStatusPill.tone = .green
            sunshineHintLabel.stringValue = "在手机端触发配对后，把手机显示的 4 位 PIN 填到下方提交即可。"
            sunshineHintLabel.textColor = .screenClipSecondaryLabel
            pinField.isEnabled = true
            submitPinBtn.isEnabled = true
        } else {
            sunshineStatusPill.text = "待机（零紫点）"
            sunshineStatusPill.tone = .slate
            sunshineHintLabel.stringValue = "请先点「立即开启远程」或在手机端点连接后再输入 4 位 PIN 配对。"
            sunshineHintLabel.textColor = .screenClipSecondaryLabel
            pinField.isEnabled = false
            submitPinBtn.isEnabled = false
        }

        accessibilityHintLabel.isHidden = state.accessibilityGranted
        resizeToFitContent()
    }

    public func showPINFeedback(_ text: String, isError: Bool) {
        pinFeedbackLabel.stringValue = text
        pinFeedbackLabel.textColor = isError ? ScreenClipTone.red.foreground : ScreenClipTone.green.foreground
        pinFeedbackLabel.isHidden = false
        if !isError {
            pinField.stringValue = ""
        }
        if !isPairingExpanded {
            setPairingSectionExpanded(true)
        } else {
            resizeToFitContent()
        }
    }

    // MARK: - 卡片构造

    private func buildStandbyCard() -> InsetCardView {
        let card = InsetCardView(radius: 12)
        card.translatesAutoresizingMaskIntoConstraints = false

        let section = makeSectionTitle("待命与安全锁屏", symbol: "moon.stars.fill")

        standbyCheckbox.font = .systemFont(ofSize: 12.5, weight: .medium)
        standbyCheckbox.target = self
        standbyCheckbox.action = #selector(standbyCheckboxToggled)

        preventSleepCheckbox.font = .systemFont(ofSize: 12.5)
        preventSleepCheckbox.target = self
        preventSleepCheckbox.action = #selector(preventSleepCheckboxToggled)

        lockOnDisconnectCheckbox.font = .systemFont(ofSize: 12.5)
        lockOnDisconnectCheckbox.target = self
        lockOnDisconnectCheckbox.action = #selector(lockOnDisconnectCheckboxToggled)

        let stack = makeCardStack(in: card)
        addCardRow(stack, section)
        addCardRow(stack, standbyCheckbox)
        addCardRow(stack, preventSleepCheckbox)
        addCardRow(stack, lockOnDisconnectCheckbox)
        return card
    }

    private func buildConnectionCard() -> InsetCardView {
        let card = InsetCardView(radius: 12)
        card.translatesAutoresizingMaskIntoConstraints = false

        let section = makeSectionTitle("连接地址与配对码", symbol: "network")

        lanValueLabel.font = .monospacedSystemFont(ofSize: 13, weight: .medium)
        lanValueLabel.lineBreakMode = .byTruncatingMiddle
        let copyLanBtn = PillActionButton(title: "复制", symbolName: "doc.on.doc", style: .subtle, target: self, action: #selector(copyLanIPClicked))
        copyLanBtn.fixedHeight = 24

        ipv6ValueLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        ipv6ValueLabel.lineBreakMode = .byTruncatingMiddle
        ipv6ValueLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        copyIPv6Btn.target = self
        copyIPv6Btn.action = #selector(copyIPv6Clicked)
        copyIPv6Btn.fixedHeight = 24

        tokenValueLabel.font = .monospacedSystemFont(ofSize: 15, weight: .bold)
        tokenValueLabel.textColor = ScreenClipTone.blue.foreground

        let copyTokenBtn = PillActionButton(title: "复制", symbolName: "doc.on.doc", style: .tinted(.blue), target: self, action: #selector(copyTokenClicked))
        copyTokenBtn.fixedHeight = 24

        let regenTokenBtn = PillActionButton(title: "刷新", symbolName: "arrow.clockwise", style: .subtle, target: self, action: #selector(regenerateTokenClicked))
        regenTokenBtn.fixedHeight = 24

        let stack = makeCardStack(in: card)
        addCardRow(stack, section)
        addCardRow(stack, makeInfoRow(label: "家里局域网 IP", content: lanValueLabel, trailing: [copyLanBtn]))
        addCardRow(stack, makeInfoRow(label: "外网远程 IPv6", content: ipv6ValueLabel, trailing: [copyIPv6Btn]))
        addCardRow(stack, HairlineDivider(vertical: false))
        addCardRow(stack, makeInfoRow(label: "8 位伴随配对码", content: tokenValueLabel, trailing: [copyTokenBtn, regenTokenBtn]))
        return card
    }

    private func configurePairingCard() {
        pairingCard.translatesAutoresizingMaskIntoConstraints = false

        let titleView = makeSectionTitle("Sunshine 4 位 PIN 配对", symbol: "key.fill")
        let headerRow = NSStackView(views: [titleView, NSView(), sunshineStatusPill])
        headerRow.alignment = .centerY

        sunshineHintLabel.font = .systemFont(ofSize: 11.5)
        sunshineHintLabel.textColor = .screenClipSecondaryLabel

        pinField.placeholderString = "输入手机显示的 4 位数字 PIN"
        pinField.font = .monospacedSystemFont(ofSize: 13, weight: .medium)
        pinField.target = self
        pinField.action = #selector(submitPINClicked)

        submitPinBtn.target = self
        submitPinBtn.action = #selector(submitPINClicked)
        submitPinBtn.fixedHeight = 28

        let pinRow = NSStackView(views: [pinField, submitPinBtn])
        pinRow.alignment = .centerY
        pinRow.spacing = 8

        pinFeedbackLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        pinFeedbackLabel.isHidden = true

        let stack = makeCardStack(in: pairingCard)
        addCardRow(stack, headerRow)
        addCardRow(stack, sunshineHintLabel)
        addCardRow(stack, pinRow)
        addCardRow(stack, pinFeedbackLabel)
    }

    private func makeHierarchicalIcon(_ symbol: String, pointSize: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSImageView {
        let imgView = NSImageView()
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
            .applying(NSImage.SymbolConfiguration(hierarchicalColor: color))
        imgView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        imgView.setContentHuggingPriority(.required, for: .horizontal)
        return imgView
    }

    private func makeSectionTitle(_ text: String, symbol: String) -> NSView {
        let imgView = makeHierarchicalIcon(symbol, pointSize: 13, weight: .semibold, color: .screenClipAccent)
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 12.5, weight: .semibold)
        let row = NSStackView(views: [imgView, label])
        row.alignment = .centerY
        row.spacing = 6
        return row
    }

    private func makeInfoRow(label: String, content: NSView, trailing: [NSView]) -> NSStackView {
        let nameLabel = NSTextField(labelWithString: label)
        nameLabel.font = .systemFont(ofSize: 12, weight: .medium)
        nameLabel.textColor = .screenClipSecondaryLabel
        nameLabel.widthAnchor.constraint(equalToConstant: 96).isActive = true

        var views: [NSView] = [nameLabel, content]
        if trailing.isEmpty {
            views.append(NSView())
        } else {
            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            views.append(spacer)
            views.append(contentsOf: trailing)
        }
        let row = NSStackView(views: views)
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    private func makeCardStack(in card: InsetCardView) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12)
        ])
        return stack
    }

    private func addCardRow(_ stack: NSStackView, _ view: NSView) {
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func resizeToFitContent() {
        guard let content = contentView else { return }
        content.layoutSubtreeIfNeeded()
        let fitting = content.fittingSize
        guard fitting.height > 100 else { return }
        let targetWidth: CGFloat = 472
        let targetHeight = ceil(fitting.height)
        var frame = self.frame
        let topY = frame.maxY
        frame.size = NSSize(width: targetWidth, height: targetHeight)
        frame.origin.y = topY - targetHeight
        setFrame(frame, display: true)
    }

    // MARK: - 交互响应

    @objc private func copyLanIPClicked() {
        onCopyText?(currentState.lanIP, "已复制局域网 IP：\(currentState.lanIP)")
    }

    @objc private func copyIPv6Clicked() {
        guard let v6 = currentState.publicIPv6, !v6.isEmpty else { return }
        onCopyText?(v6, "已复制外网远程 IPv6")
    }

    @objc private func copyTokenClicked() {
        onCopyText?(currentState.companionToken, "已复制 8 位伴随配对码")
    }

    @objc private func regenerateTokenClicked() {
        onRegenerateToken?()
    }

    @objc private func submitPINClicked() {
        let pin = pinField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pin.count == 4, pin.allSatisfy({ $0 >= "0" && $0 <= "9" }) else {
            showPINFeedback("请输入 4 位数字 PIN 码（例如 1234）", isError: true)
            return
        }
        onSubmitSunshinePIN?(pin)
    }

    @objc private func togglePairingSectionClicked() {
        setPairingSectionExpanded(!isPairingExpanded)
    }

    @objc private func standbyCheckboxToggled() {
        onToggleStandbyMode?(standbyCheckbox.state == .on)
    }

    @objc private func preventSleepCheckboxToggled() {
        onTogglePreventSystemSleep?(preventSleepCheckbox.state == .on)
    }

    @objc private func lockOnDisconnectCheckboxToggled() {
        onToggleLockOnDisconnect?(lockOnDisconnectCheckbox.state == .on)
    }

    @objc private func wakeNowClicked() {
        onStartRemoteNow?()
    }

    @objc private func primaryActionClicked() {
        if currentState.isRunning {
            onStopAndRestore?()
        } else {
            onToggleRemote?()
        }
    }

    public override func cancelOperation(_ sender: Any?) {
        orderOut(nil)
    }

    @objc private func closeClicked() {
        orderOut(nil)
    }
}
