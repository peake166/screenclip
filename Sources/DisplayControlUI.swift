import AppKit

// MARK: - 1. 苹果控制中心风格圆润滑块（DisplayPillSlider）

@MainActor
final class DisplayPillSlider: NSControl {
    var value: Int = 50 {
        didSet {
            let clamped = max(0, min(100, value))
            if value != clamped {
                value = clamped
                return
            }
            needsDisplay = true
        }
    }

    var isDimmedVisual: Bool = false {
        didSet { needsDisplay = true }
    }

    var onValueChanged: ((Int) -> Void)?

    private var isDragging = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 22)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let trackHeight: CGFloat = 18
        let trackRect = NSRect(
            x: 1,
            y: ((bounds.height - trackHeight) / 2).rounded(),
            width: max(24, bounds.width - 2),
            height: trackHeight
        )
        let radius = trackHeight / 2
        let trackPath = NSBezierPath(roundedRect: trackRect, xRadius: radius, yRadius: radius)

        // 控制中心柔润轨道底色
        let trackFill = dark
            ? NSColor.white.withAlphaComponent(0.14)
            : NSColor.black.withAlphaComponent(0.085)
        trackFill.setFill()
        trackPath.fill()

        // 填充比例（保持最小圆头宽度使低亮度下仍优雅可握）
        let fraction = CGFloat(value) / 100.0
        let usableSpan = trackRect.width - trackHeight
        let knobX = trackRect.minX + usableSpan * fraction
        let fillWidth = trackHeight + usableSpan * fraction
        let fillRect = NSRect(x: trackRect.minX, y: trackRect.minY, width: fillWidth, height: trackHeight)

        NSGraphicsContext.saveGraphicsState()
        trackPath.addClip()
        let fillColor: NSColor
        if isDimmedVisual {
            fillColor = dark ? NSColor.white.withAlphaComponent(0.28) : NSColor.black.withAlphaComponent(0.22)
        } else {
            fillColor = dark
                ? NSColor.white.withAlphaComponent(0.92)
                : NSColor(calibratedWhite: 1.0, alpha: 0.96)
        }
        fillColor.setFill()
        NSBezierPath(roundedRect: fillRect, xRadius: radius, yRadius: radius).fill()
        NSGraphicsContext.restoreGraphicsState()

        // 轨道细边线（浅色模式下使纯白滑块与底色层次清晰）
        let borderColor = dark
            ? NSColor.white.withAlphaComponent(0.18)
            : NSColor.black.withAlphaComponent(0.12)
        borderColor.setStroke()
        trackPath.lineWidth = 0.8
        trackPath.stroke()

        // 控制中心圆润指柄微高光
        let knobInset: CGFloat = 1.5
        let knobDiameter = trackHeight - knobInset * 2
        let knobRect = NSRect(
            x: knobX + knobInset,
            y: trackRect.minY + knobInset,
            width: knobDiameter,
            height: knobDiameter
        )
        let knobPath = NSBezierPath(ovalIn: knobRect)
        let knobFill = isDimmedVisual
            ? (dark ? NSColor(calibratedWhite: 0.65, alpha: 0.85) : NSColor(calibratedWhite: 0.88, alpha: 0.95))
            : NSColor.white
        knobFill.setFill()
        knobPath.fill()
        let knobStroke = dark
            ? NSColor.black.withAlphaComponent(0.22)
            : NSColor.black.withAlphaComponent(0.14)
        knobStroke.setStroke()
        knobPath.lineWidth = 0.6
        knobPath.stroke()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isDragging = true
        updateValue(from: event)
        // 在 NSMenu 自定义视图中跟踪拖动直至鼠标松开，确保流畅拖拽不丢失事件
        guard let win = window else { return }
        while isDragging {
            guard let next = win.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) else { break }
            updateValue(from: next)
            if next.type == .leftMouseUp {
                isDragging = false
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled else { return }
        updateValue(from: event)
    }

    override func mouseUp(with event: NSEvent) {
        isDragging = false
    }

    private func updateValue(from event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let trackHeight: CGFloat = 18
        let minX = 1 + trackHeight / 2
        let maxX = max(minX + 1, bounds.width - 1 - trackHeight / 2)
        let ratio = max(0, min(1, (local.x - minX) / (maxX - minX)))
        let next = Int((ratio * 100.0).rounded())
        if next != value {
            value = next
            onValueChanged?(next)
        }
    }
}

// MARK: - 2. 菜单栏内嵌「亮度 + 音量」双滑块卡片视图（DisplayControlMenuView）

@MainActor
final class DisplayControlMenuView: NSView {
    static let cardWidth: CGFloat = 272

    private let card = InsetCardView(radius: 10)
    private let titleLabel = NSTextField(labelWithString: "外接显示器")
    private let badgePill = TagPillView(text: "DDC", tone: .blue)

    private let brightnessSlider = DisplayPillSlider()
    private let brightnessPercentLabel = NSTextField(labelWithString: "50%")

    private let volumeRow = NSStackView()
    private let muteButton = NSButton()
    private let volumeSlider = DisplayPillSlider()
    private let volumePercentLabel = NSTextField(labelWithString: "50%")

    private let coexistenceHintLabel = NSTextField(wrappingLabelWithString: "MonitorControl 运行中 · 退出后自动接管键盘按键")

    var onBrightnessChanged: ((Int) -> Void)?
    var onVolumeChanged: ((Int) -> Void)?
    var onToggleMute: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.cardWidth, height: 112))
        setupUI()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setupUI() {
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)

        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            card.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            card.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            card.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4)
        ])

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 8
        root.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(root)

        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 11),
            root.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -11),
            root.topAnchor.constraint(equalTo: card.topAnchor, constant: 9),
            root.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -9)
        ])

        // 标题行：外接屏真实名称 + 状态徽章
        let displayIcon = NSImageView()
        displayIcon.image = NSImage(systemSymbolName: "display", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
        displayIcon.contentTintColor = .screenClipSecondaryLabel

        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1

        let headerRow = NSStackView(views: [displayIcon, titleLabel, NSView(), badgePill])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 6
        root.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // 亮度行
        let sunIcon = NSImageView()
        sunIcon.image = NSImage(systemSymbolName: "sun.max.fill", accessibilityDescription: "亮度")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium))
        sunIcon.contentTintColor = ScreenClipTone.amber.foreground
        sunIcon.widthAnchor.constraint(equalToConstant: 18).isActive = true

        brightnessSlider.onValueChanged = { [weak self] val in
            self?.brightnessPercentLabel.stringValue = "\(val)%"
            self?.onBrightnessChanged?(val)
        }
        brightnessSlider.setAccessibilityLabel("外接显示器亮度")

        brightnessPercentLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        brightnessPercentLabel.textColor = .screenClipSecondaryLabel
        brightnessPercentLabel.alignment = .right
        brightnessPercentLabel.widthAnchor.constraint(equalToConstant: 36).isActive = true

        let brightnessRow = NSStackView(views: [sunIcon, brightnessSlider, brightnessPercentLabel])
        brightnessRow.orientation = .horizontal
        brightnessRow.alignment = .centerY
        brightnessRow.spacing = 8
        root.addArrangedSubview(brightnessRow)
        brightnessRow.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // 音量行（仅外接屏支持 0x62 时显示）
        muteButton.isBordered = false
        muteButton.bezelStyle = .regularSquare
        muteButton.imagePosition = .imageOnly
        muteButton.target = self
        muteButton.action = #selector(muteButtonClicked)
        muteButton.toolTip = "点击切换外接屏静音"
        muteButton.setAccessibilityLabel("切换外接显示器静音")
        muteButton.widthAnchor.constraint(equalToConstant: 18).isActive = true
        muteButton.heightAnchor.constraint(equalToConstant: 18).isActive = true

        volumeSlider.onValueChanged = { [weak self] val in
            self?.volumePercentLabel.stringValue = "\(val)%"
            self?.onVolumeChanged?(val)
        }
        volumeSlider.setAccessibilityLabel("外接显示器音量")

        volumePercentLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        volumePercentLabel.textColor = .screenClipSecondaryLabel
        volumePercentLabel.alignment = .right
        volumePercentLabel.widthAnchor.constraint(equalToConstant: 36).isActive = true

        volumeRow.orientation = .horizontal
        volumeRow.alignment = .centerY
        volumeRow.spacing = 8
        volumeRow.addArrangedSubview(muteButton)
        volumeRow.addArrangedSubview(volumeSlider)
        volumeRow.addArrangedSubview(volumePercentLabel)
        root.addArrangedSubview(volumeRow)
        volumeRow.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // MonitorControl 共存提示行
        coexistenceHintLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
        coexistenceHintLabel.textColor = ScreenClipTone.amber.foreground
        coexistenceHintLabel.maximumNumberOfLines = 2
        coexistenceHintLabel.isHidden = true
        root.addArrangedSubview(coexistenceHintLabel)
        coexistenceHintLabel.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
    }

    func apply(_ snapshot: DisplayControlSnapshot) {
        titleLabel.stringValue = snapshot.displayName

        if snapshot.monitorControlRunning {
            badgePill.text = "让键中"
            badgePill.tone = .amber
        } else if snapshot.isActivelyInterceptingKeys {
            badgePill.text = "键盘已接管"
            badgePill.tone = .green
        } else {
            badgePill.text = "DDC"
            badgePill.tone = .blue
        }

        brightnessSlider.value = snapshot.brightness
        brightnessPercentLabel.stringValue = "\(snapshot.brightness)%"

        volumeRow.isHidden = !snapshot.volumeSupported
        if snapshot.volumeSupported {
            volumeSlider.value = snapshot.volume
            volumeSlider.isDimmedVisual = snapshot.muted
            volumePercentLabel.stringValue = snapshot.muted ? "静音" : "\(snapshot.volume)%"
            let symbolName = snapshot.muted ? "speaker.slash.fill" : (snapshot.volume == 0 ? "speaker.fill" : "speaker.wave.2.fill")
            muteButton.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "静音")?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))
            muteButton.contentTintColor = snapshot.muted ? ScreenClipTone.red.foreground : ScreenClipTone.blue.foreground
        }

        coexistenceHintLabel.isHidden = !snapshot.monitorControlRunning

        // 根据可见行精确更新菜单视图高度，避免菜单内留白或裁剪
        var height: CGFloat = 68 // 标题 + 亮度行 + 内外边距
        if snapshot.volumeSupported {
            height += 30
        }
        if snapshot.monitorControlRunning {
            height += 26
        }
        frame = NSRect(x: 0, y: 0, width: Self.cardWidth, height: height)
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    @objc private func muteButtonClicked() {
        onToggleMute?()
    }
}

// MARK: - 3. 苹果原生风格半透明 HUD 提示窗（DisplayControlHUDPanel）

@MainActor
private final class DisplayHUDLevelBarView: NSView {
    private let segments = 16
    var level: Int = 50 { didSet { needsDisplay = true } }
    var isMuted: Bool = false { didSet { needsDisplay = true } }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let spacing: CGFloat = 2.5
        let totalSpacing = spacing * CGFloat(segments - 1)
        let segWidth = max(4, (bounds.width - totalSpacing) / CGFloat(segments))
        let segHeight = min(7, bounds.height)
        let y = ((bounds.height - segHeight) / 2).rounded()

        let activeFill = isMuted
            ? (dark ? NSColor.white.withAlphaComponent(0.28) : NSColor.black.withAlphaComponent(0.24))
            : (dark ? NSColor.white.withAlphaComponent(0.95) : NSColor.labelColor.withAlphaComponent(0.88))
        let inactiveFill = dark
            ? NSColor.white.withAlphaComponent(0.16)
            : NSColor.black.withAlphaComponent(0.12)

        let exactFilled = (CGFloat(max(0, min(100, level))) / 100.0) * CGFloat(segments)
        for idx in 0..<segments {
            let x = CGFloat(idx) * (segWidth + spacing)
            let rect = NSRect(x: x, y: y, width: segWidth, height: segHeight)
            let path = NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2)
            let fillAmount = max(0, min(1, exactFilled - CGFloat(idx)))
            inactiveFill.setFill()
            path.fill()
            if !isMuted && fillAmount > 0.05 {
                let partialRect = NSRect(x: x, y: y, width: segWidth * fillAmount, height: segHeight)
                NSGraphicsContext.saveGraphicsState()
                path.addClip()
                activeFill.setFill()
                NSBezierPath(rect: partialRect).fill()
                NSGraphicsContext.restoreGraphicsState()
            }
        }
    }
}

@MainActor
final class DisplayControlHUDPanel {
    private var panel: NSPanel?
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let valueLabel = NSTextField(labelWithString: "")
    private let levelBar = DisplayHUDLevelBarView()
    private var dismissWork: DispatchWorkItem?

    func show(feedback: MediaKeyHUDFeedback, displayName: String, on screen: NSScreen? = nil) {
        let targetPanel = ensurePanel()
        dismissWork?.cancel()

        switch feedback {
        case .brightness(let value):
            iconView.image = NSImage(systemSymbolName: "sun.max.fill", accessibilityDescription: "亮度")?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 48, weight: .regular))
            iconView.contentTintColor = .labelColor
            titleLabel.stringValue = displayName
            valueLabel.stringValue = "\(value)%"
            levelBar.isMuted = false
            levelBar.level = value

        case .volume(let value, let muted):
            let symbolName: String
            if muted {
                symbolName = "speaker.slash.fill"
            } else if value == 0 {
                symbolName = "speaker.fill"
            } else if value < 34 {
                symbolName = "speaker.wave.1.fill"
            } else if value < 67 {
                symbolName = "speaker.wave.2.fill"
            } else {
                symbolName = "speaker.wave.3.fill"
            }
            iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "音量")?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 46, weight: .regular))
            iconView.contentTintColor = muted ? ScreenClipTone.red.foreground : .labelColor
            titleLabel.stringValue = displayName
            valueLabel.stringValue = muted ? "静音" : "\(value)%"
            levelBar.isMuted = muted
            levelBar.level = muted ? 0 : value
        }

        if let hostScreen = screen ?? DisplayControlManager.externalTargetScreen() {
            let size = targetPanel.frame.size
            let origin = CGPoint(
                x: (hostScreen.visibleFrame.midX - size.width / 2).rounded(),
                y: (hostScreen.visibleFrame.minY + 128).rounded()
            )
            targetPanel.setFrameOrigin(origin)
        }

        targetPanel.alphaValue = 1.0
        targetPanel.orderFrontRegardless()

        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.fadeOutAndHide()
            }
        }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1, execute: work)
    }

    func hideImmediately() {
        dismissWork?.cancel()
        dismissWork = nil
        panel?.orderOut(nil)
    }

    private func fadeOutAndHide() {
        guard let targetPanel = panel, targetPanel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            targetPanel.animator().alphaValue = 0.0
        }, completionHandler: { [weak targetPanel] in
            Task { @MainActor in
                guard let targetPanel, targetPanel.alphaValue < 0.05 else { return }
                targetPanel.orderOut(nil)
            }
        })
    }

    private func ensurePanel() -> NSPanel {
        if let existing = panel {
            return existing
        }
        let size = NSSize(width: 200, height: 186)
        let p = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isReleasedWhenClosed = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.ignoresMouseEvents = true
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let surface = FrostedSurface(frame: NSRect(origin: .zero, size: size), radius: 18)
        p.contentView = surface

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageAlignment = .alignCenter
        iconView.imageScaling = .scaleProportionallyDown

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        titleLabel.textColor = .screenClipSecondaryLabel
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1

        valueLabel.translatesAutoresizingMaskIntoConstraints = false
        valueLabel.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
        valueLabel.textColor = .labelColor
        valueLabel.alignment = .center

        levelBar.translatesAutoresizingMaskIntoConstraints = false

        surface.addSubview(iconView)
        surface.addSubview(titleLabel)
        surface.addSubview(valueLabel)
        surface.addSubview(levelBar)

        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: surface.centerXAnchor),
            iconView.topAnchor.constraint(equalTo: surface.topAnchor, constant: 26),
            iconView.widthAnchor.constraint(equalToConstant: 64),
            iconView.heightAnchor.constraint(equalToConstant: 64),

            titleLabel.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 16),
            titleLabel.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -16),
            titleLabel.topAnchor.constraint(equalTo: iconView.bottomAnchor, constant: 8),

            valueLabel.centerXAnchor.constraint(equalTo: surface.centerXAnchor),
            valueLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 3),

            levelBar.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 20),
            levelBar.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -20),
            levelBar.bottomAnchor.constraint(equalTo: surface.bottomAnchor, constant: -20),
            levelBar.heightAnchor.constraint(equalToConstant: 8)
        ])

        panel = p
        return p
    }
}

// MARK: - 4. 状态栏菜单区装配器与 NSMenuDelegate（展开自动回读真实 DDC 值）

@MainActor
final class DisplayControlMenuSection: NSObject, NSMenuDelegate {
    private let manager: DisplayControlManager
    private let hud = DisplayControlHUDPanel()
    private let sliderView = DisplayControlMenuView()

    private let sliderItem = NSMenuItem()
    private let accessibilityHintItem = NSMenuItem(title: "开启辅助功能权限后支持键盘亮度/音量键", action: nil, keyEquivalent: "")
    private let mediaKeysToggleItem = NSMenuItem(title: "接管键盘亮度与音量键", action: nil, keyEquivalent: "")
    private let bottomSeparatorItem = NSMenuItem.separator()

    init(manager: DisplayControlManager) {
        self.manager = manager
        super.init()

        sliderItem.view = sliderView
        sliderView.onBrightnessChanged = { [weak manager] val in
            manager?.setBrightnessFromUI(val)
        }
        sliderView.onVolumeChanged = { [weak manager] val in
            manager?.setVolumeFromUI(val)
        }
        sliderView.onToggleMute = { [weak manager] in
            manager?.toggleMuteFromUI()
        }

        accessibilityHintItem.target = self
        accessibilityHintItem.action = #selector(openAccessibilityClicked)

        mediaKeysToggleItem.target = self
        mediaKeysToggleItem.action = #selector(toggleMediaKeysClicked)

        manager.onSnapshotChanged = { [weak self] snap in
            self?.apply(snap)
        }
        manager.onShowHUD = { [weak self] feedback, name in
            self?.hud.show(feedback: feedback, displayName: name)
        }

        apply(manager.snapshot)
    }

    /// 挂载到状态栏菜单顶部（紧邻「截图并复制」上方）
    func attachToTop(of menu: NSMenu) {
        menu.addItem(sliderItem)
        menu.addItem(accessibilityHintItem)
        menu.addItem(mediaKeysToggleItem)
        menu.addItem(bottomSeparatorItem)
        menu.delegate = self
    }

    func menuWillOpen(_ menu: NSMenu) {
        apply(manager.snapshot)
        manager.refreshFromHardwareAsync(invalidateCache: false)
    }

    func hideHUD() {
        hud.hideImmediately()
    }

    private func apply(_ snapshot: DisplayControlSnapshot) {
        let visible = snapshot.shouldShowMenuControls
        sliderItem.isHidden = !visible
        mediaKeysToggleItem.isHidden = !visible
        bottomSeparatorItem.isHidden = !visible

        let needAXHint = visible && snapshot.mediaKeysEnabled && !snapshot.monitorControlRunning && !snapshot.accessibilityGranted
        accessibilityHintItem.isHidden = !needAXHint

        mediaKeysToggleItem.state = snapshot.mediaKeysEnabled ? .on : .off
        if visible {
            sliderView.apply(snapshot)
        }
    }

    @objc private func toggleMediaKeysClicked() {
        manager.setMediaKeysEnabled(!manager.snapshot.mediaKeysEnabled)
    }

    @objc private func openAccessibilityClicked() {
        manager.openAccessibilitySettings()
    }
}
