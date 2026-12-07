import AppKit
import Carbon

struct StickyNotePalette {
    let background: NSColor
    let header: NSColor
    let border: NSColor
    let accent: NSColor
    let swatch: NSColor
}

extension StickyNoteColor {
    var palette: StickyNotePalette {
        switch self {
        case .butter:
            return StickyNotePalette(
                background: Self.dynamic(light: (0.996, 0.976, 0.875), dark: (0.215, 0.195, 0.125)),
                header: Self.dynamic(light: (0.985, 0.945, 0.765), dark: (0.265, 0.235, 0.145)),
                border: Self.dynamic(light: (0.870, 0.760, 0.420, 0.55), dark: (0.950, 0.780, 0.320, 0.28)),
                accent: Self.dynamic(light: (0.760, 0.470, 0.040), dark: (0.980, 0.780, 0.280)),
                swatch: Self.dynamic(light: (0.920, 0.670, 0.120), dark: (0.950, 0.750, 0.250))
            )
        case .sky:
            return StickyNotePalette(
                background: Self.dynamic(light: (0.915, 0.960, 0.998), dark: (0.120, 0.175, 0.245)),
                header: Self.dynamic(light: (0.835, 0.918, 0.992), dark: (0.145, 0.215, 0.305)),
                border: Self.dynamic(light: (0.420, 0.660, 0.940, 0.45), dark: (0.420, 0.690, 1.000, 0.28)),
                accent: Self.dynamic(light: (0.110, 0.420, 0.880), dark: (0.440, 0.710, 1.000)),
                swatch: Self.dynamic(light: (0.220, 0.540, 0.960), dark: (0.360, 0.650, 1.000))
            )
        case .mint:
            return StickyNotePalette(
                background: Self.dynamic(light: (0.905, 0.978, 0.945), dark: (0.115, 0.205, 0.175)),
                header: Self.dynamic(light: (0.815, 0.945, 0.888), dark: (0.140, 0.250, 0.210)),
                border: Self.dynamic(light: (0.300, 0.720, 0.560, 0.45), dark: (0.260, 0.820, 0.660, 0.26)),
                accent: Self.dynamic(light: (0.060, 0.530, 0.390), dark: (0.280, 0.840, 0.660)),
                swatch: Self.dynamic(light: (0.140, 0.670, 0.500), dark: (0.240, 0.790, 0.610))
            )
        case .lavender:
            return StickyNotePalette(
                background: Self.dynamic(light: (0.945, 0.930, 0.998), dark: (0.175, 0.155, 0.255)),
                header: Self.dynamic(light: (0.885, 0.858, 0.990), dark: (0.215, 0.190, 0.315)),
                border: Self.dynamic(light: (0.560, 0.490, 0.920, 0.45), dark: (0.660, 0.620, 1.000, 0.28)),
                accent: Self.dynamic(light: (0.360, 0.290, 0.840), dark: (0.710, 0.680, 1.000)),
                swatch: Self.dynamic(light: (0.480, 0.400, 0.920), dark: (0.620, 0.570, 0.980))
            )
        case .blush:
            return StickyNotePalette(
                background: Self.dynamic(light: (0.996, 0.930, 0.945), dark: (0.240, 0.145, 0.175)),
                header: Self.dynamic(light: (0.988, 0.855, 0.885), dark: (0.295, 0.175, 0.215)),
                border: Self.dynamic(light: (0.900, 0.470, 0.560, 0.45), dark: (0.980, 0.520, 0.620, 0.28)),
                accent: Self.dynamic(light: (0.780, 0.220, 0.360), dark: (0.980, 0.560, 0.650)),
                swatch: Self.dynamic(light: (0.900, 0.360, 0.490), dark: (0.950, 0.480, 0.580))
            )
        case .graphite:
            return StickyNotePalette(
                background: Self.dynamic(light: (0.952, 0.958, 0.968), dark: (0.170, 0.180, 0.200)),
                header: Self.dynamic(light: (0.900, 0.912, 0.930), dark: (0.215, 0.228, 0.252)),
                border: Self.dynamic(light: (0.520, 0.560, 0.640, 0.40), dark: (0.680, 0.730, 0.820, 0.22)),
                accent: Self.dynamic(light: (0.300, 0.350, 0.440), dark: (0.760, 0.810, 0.890)),
                swatch: Self.dynamic(light: (0.450, 0.500, 0.590), dark: (0.600, 0.660, 0.750))
            )
        }
    }

    private static func dynamic(light: (CGFloat, CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat, CGFloat)) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let c = isDark ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: c.3)
        }
    }

    private static func dynamic(light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) -> NSColor {
        dynamic(light: (light.0, light.1, light.2, 1.0), dark: (dark.0, dark.1, dark.2, 1.0))
    }
}

/// Interactive plain-text + lightweight checklist editor shared by desktop sticky cards and the notes hub.
@MainActor
final class StickyNoteTextView: NSTextView {
    var noteAccentColor: NSColor = ScreenClipTone.amber.foreground { didSet { restyleAll() } }
    var onTextEdited: ((String) -> Void)?
    private var isStyling = false

    override var needsPanelToBecomeKey: Bool { true }

    init() {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 240, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layoutManager.addTextContainer(container)
        super.init(frame: NSRect(x: 0, y: 0, width: 240, height: 180), textContainer: container)
        isEditable = true
        isSelectable = true
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        usesFindBar = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        drawsBackground = false
        font = .systemFont(ofSize: 13)
        textColor = .labelColor
        textContainerInset = NSSize(width: 10, height: 10)
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setPlainText(_ value: String) {
        guard string != value else { return }
        isStyling = true
        let savedRange = selectedRange()
        string = value
        restyleAll()
        let maxLoc = (string as NSString).length
        let clampedLoc = min(savedRange.location, maxLoc)
        let clampedLen = min(savedRange.length, maxLoc - clampedLoc)
        setSelectedRange(NSRange(location: clampedLoc, length: clampedLen))
        isStyling = false
    }

    func toggleTodoOnCurrentLine() {
        let range = selectedRange()
        let updated = StickyNoteTodo.toggleTodoFormat(in: string, cursor: range.location)
        applyEdit(text: updated.text, cursor: updated.cursor)
    }

    func toggleCheckedOnCurrentLine() {
        let range = selectedRange()
        let updated = StickyNoteTodo.toggleChecked(in: string, cursor: range.location)
        applyEdit(text: updated.text, cursor: updated.cursor)
    }

    private func applyEdit(text: String, cursor: Int) {
        let full = NSRange(location: 0, length: (string as NSString).length)
        if shouldChangeText(in: full, replacementString: text) {
            isStyling = true
            replaceCharacters(in: full, with: text)
            didChangeText()
            restyleAll()
            setSelectedRange(NSRange(location: min(cursor, (string as NSString).length), length: 0))
            isStyling = false
            onTextEdited?(string)
        }
    }

    override func didChangeText() {
        super.didChangeText()
        guard !isStyling else { return }
        restyleAll()
        onTextEdited?(string)
    }

    override func insertNewline(_ sender: Any?) {
        let sel = selectedRange()
        if sel.length == 0, let next = StickyNoteTodo.handleReturn(in: string, cursor: sel.location) {
            applyEdit(text: next.text, cursor: next.cursor)
            return
        }
        super.insertNewline(sender)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let mods = flags.intersection([.command, .shift, .option, .control])
        if window?.firstResponder === self {
            if mods == [.command, .shift] && event.keyCode == UInt16(kVK_ANSI_L) {
                toggleTodoOnCurrentLine()
                return true
            }
            if mods == [.command] && (event.keyCode == 36 || event.keyCode == 76) {
                toggleCheckedOnCurrentLine()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        if event.clickCount == 1, let layoutManager, let textContainer {
            let point = convert(event.locationInWindow, from: nil)
            let containerPoint = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
            var fraction: CGFloat = 0
            let index = layoutManager.characterIndex(for: containerPoint, in: textContainer, fractionOfDistanceBetweenInsertionPoints: &fraction)
            let ns = string as NSString
            if index < ns.length {
                let lineRange = ns.lineRange(for: NSRange(location: index, length: 0))
                let rawLine = ns.substring(with: lineRange)
                let cleanLine = rawLine.hasSuffix("\n") ? String(rawLine.dropLast()) : rawLine
                let offsetInLine = index - lineRange.location
                switch StickyNoteTodo.classify(cleanLine) {
                case .unchecked(let prefixLen), .checked(let prefixLen):
                    if offsetInLine < prefixLen {
                        let updated = StickyNoteTodo.toggleChecked(in: string, cursor: lineRange.location)
                        applyEdit(text: updated.text, cursor: updated.cursor)
                        return
                    }
                case .plain:
                    break
                }
            }
        }
        super.mouseDown(with: event)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        restyleAll()
    }

    func restyleAll() {
        guard let storage = textStorage else { return }
        let fullText = storage.string as NSString
        let fullRange = NSRange(location: 0, length: fullText.length)
        let bodyFont = NSFont.systemFont(ofSize: 13)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3

        let wasStyling = isStyling
        isStyling = true
        storage.beginEditing()
        storage.setAttributes([
            .font: bodyFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph
        ], range: fullRange)

        var pos = 0
        while pos < fullText.length {
            let lineRange = fullText.lineRange(for: NSRange(location: pos, length: 0))
            let raw = fullText.substring(with: lineRange)
            let clean = raw.hasSuffix("\n") ? String(raw.dropLast()) : raw
            let lineLen = (clean as NSString).length
            switch StickyNoteTodo.classify(clean) {
            case .plain:
                break
            case .unchecked(let prefixLen):
                let pRange = NSRange(location: lineRange.location, length: min(prefixLen, lineLen))
                storage.addAttributes([.font: monoFont, .foregroundColor: noteAccentColor], range: pRange)
            case .checked(let prefixLen):
                let pRange = NSRange(location: lineRange.location, length: min(prefixLen, lineLen))
                storage.addAttributes([.font: monoFont, .foregroundColor: NSColor.screenClipSecondaryLabel], range: pRange)
                let bodyLen = max(0, lineLen - prefixLen)
                if bodyLen > 0 {
                    let bRange = NSRange(location: lineRange.location + prefixLen, length: bodyLen)
                    storage.addAttributes([
                        .foregroundColor: NSColor.screenClipSecondaryLabel,
                        .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                        .strikethroughColor: NSColor.screenClipSecondaryLabel
                    ], range: bRange)
                }
            }
            pos = NSMaxRange(lineRange)
        }
        storage.endEditing()
        typingAttributes = [
            .font: bodyFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph
        ]
        isStyling = wasStyling
    }
}

/// Interactive color dot strip for selecting sticky note colors.
@MainActor
final class StickyColorDotsView: NSView {
    var selectedColor: StickyNoteColor? { didSet { needsDisplay = true } }
    var allowDeselect = false
    var dotDiameter: CGFloat = 14
    var dotSpacing: CGFloat = 6
    var onSelect: ((StickyNoteColor?) -> Void)?

    private let colors = StickyNoteColor.allCases
    private var hovered: StickyNoteColor?
    private var tracking: NSTrackingArea?

    override var intrinsicContentSize: NSSize {
        let count = CGFloat(colors.count)
        return NSSize(width: count * dotDiameter + max(0, count - 1) * dotSpacing + 4, height: dotDiameter + 6)
    }

    private func rects() -> [(color: StickyNoteColor, rect: CGRect)] {
        colors.enumerated().map { idx, color in
            let x = 2 + CGFloat(idx) * (dotDiameter + dotSpacing)
            let y = ((bounds.height - dotDiameter) / 2).rounded()
            return (color, CGRect(x: x, y: y, width: dotDiameter, height: dotDiameter))
        }
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area); tracking = area
        super.updateTrackingAreas()
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let hit = rects().first { $0.rect.insetBy(dx: -2, dy: -2).contains(p) }?.color
        if hit != hovered {
            hovered = hit
            toolTip = hit?.displayName
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hovered != nil { hovered = nil; toolTip = nil; needsDisplay = true }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard let hit = rects().first(where: { $0.rect.insetBy(dx: -2, dy: -2).contains(p) })?.color else { return }
        if allowDeselect && selectedColor == hit {
            selectedColor = nil
            onSelect?(nil)
        } else {
            selectedColor = hit
            onSelect?(hit)
        }
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        for (color, rect) in rects() {
            let palette = color.palette
            let isSelected = selectedColor == color
            if isSelected || hovered == color {
                let ring = NSBezierPath(ovalIn: rect.insetBy(dx: -1.5, dy: -1.5))
                palette.accent.withAlphaComponent(isSelected ? 0.95 : 0.45).setStroke()
                ring.lineWidth = isSelected ? 1.6 : 1.0
                ring.stroke()
            }
            palette.swatch.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1.5, dy: 1.5)).fill()
        }
    }
}

/// Draggable header bar on a desktop sticky note card.
@MainActor
private final class StickyCardHeaderView: NSView {
    var fillColor: NSColor = StickyNoteColor.butter.palette.header { didSet { needsDisplay = true } }
    var borderColor: NSColor = StickyNoteColor.butter.palette.border { didSet { needsDisplay = true } }
    var onDragMoved: ((CGPoint) -> Void)?
    var onDragEnded: (() -> Void)?
    var onOpacityDelta: ((CGFloat) -> Void)?

    private var dragStartMouse: CGPoint?
    private var dragStartOrigin: CGPoint?

    override var needsPanelToBecomeKey: Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        dragStartMouse = NSEvent.mouseLocation
        dragStartOrigin = window?.frame.origin
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStartMouse, let origin = dragStartOrigin else { return }
        let current = NSEvent.mouseLocation
        onDragMoved?(CGPoint(x: (origin.x + current.x - start.x).rounded(), y: (origin.y + current.y - start.y).rounded()))
    }

    override func mouseUp(with event: NSEvent) {
        if dragStartMouse != nil {
            dragStartMouse = nil; dragStartOrigin = nil
            onDragEnded?()
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.option) {
            let raw = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.008 : event.scrollingDeltaY * 0.05
            if abs(raw) > 0.0005 { onOpacityDelta?(raw) }
            return
        }
        super.scrollWheel(with: event)
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        fillColor.setFill()
        bounds.fill()
        borderColor.withAlphaComponent(0.45).setFill()
        CGRect(x: 0, y: 0, width: bounds.width, height: 0.75).fill()
    }
}

@MainActor
private final class StickyCardResizeGrip: NSView {
    var tintColor: NSColor = NSColor.screenClipSecondaryLabel { didSet { needsDisplay = true } }
    var onResizeDrag: ((CGSize) -> Void)?
    var onResizeEnd: (() -> Void)?
    private var startMouse: CGPoint?
    private var startSize: CGSize?

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        startMouse = NSEvent.mouseLocation
        startSize = window?.frame.size
    }

    override func mouseDragged(with event: NSEvent) {
        guard let startMouse, let startSize else { return }
        let cur = NSEvent.mouseLocation
        let nextW = max(210, min(560, startSize.width + (cur.x - startMouse.x)))
        let nextH = max(150, min(640, startSize.height - (cur.y - startMouse.y)))
        onResizeDrag?(CGSize(width: nextW.rounded(), height: nextH.rounded()))
    }

    override func mouseUp(with event: NSEvent) {
        if startMouse != nil {
            startMouse = nil; startSize = nil
            onResizeEnd?()
        }
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        tintColor.withAlphaComponent(0.55).setStroke()
        let path = NSBezierPath()
        path.lineWidth = 1.2
        path.lineCapStyle = .round
        path.move(to: CGPoint(x: bounds.maxX - 11, y: bounds.minY + 4))
        path.line(to: CGPoint(x: bounds.maxX - 4, y: bounds.minY + 11))
        path.move(to: CGPoint(x: bounds.maxX - 7, y: bounds.minY + 4))
        path.line(to: CGPoint(x: bounds.maxX - 4, y: bounds.minY + 7))
        path.stroke()
    }
}

@MainActor
private final class StickyCardSurfaceView: NSView {
    var fillColor: NSColor = StickyNoteColor.butter.palette.background { didSet { needsDisplay = true } }
    var borderColor: NSColor = StickyNoteColor.butter.palette.border { didSet { needsDisplay = true } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds, xRadius: 14, yRadius: 14)
        fillColor.setFill(); shape.fill()
        let stroke = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 13.5, yRadius: 13.5)
        borderColor.setStroke(); stroke.lineWidth = 1.0; stroke.stroke()
    }
}

/// Shared helper that builds the 4-mode display switcher menu for both desktop cards and the library hub.
@MainActor
enum StickyNoteModeMenu {
    final class Selection: NSObject {
        let mode: StickyNoteDisplayMode
        let bundleID: String?
        let appName: String?
        init(mode: StickyNoteDisplayMode, bundleID: String? = nil, appName: String? = nil) {
            self.mode = mode; self.bundleID = bundleID; self.appName = appName
        }
    }

    static func build(
        note: StickyNote,
        activeExternalApp: StickyNoteAppTarget?,
        target: AnyObject,
        action: Selector
    ) -> NSMenu {
        let menu = NSMenu(); menu.font = .systemFont(ofSize: 13)
        menu.autoenablesItems = false

        func addMode(_ title: String, mode: StickyNoteDisplayMode, bundleID: String? = nil, appName: String? = nil, checked: Bool, enabled: Bool = true) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = target
            item.representedObject = Selection(mode: mode, bundleID: bundleID, appName: appName)
            item.state = checked ? .on : .off
            item.isEnabled = enabled
            menu.addItem(item)
        }

        addMode(
            StickyNoteDisplayMode.desktop.menuTitle,
            mode: .desktop,
            checked: note.displayMode == .desktop
        )
        addMode(
            StickyNoteDisplayMode.currentSpace.menuTitle,
            mode: .currentSpace,
            checked: note.displayMode == .currentSpace
        )

        let existingBound: StickyNoteAppTarget? = {
            guard let id = note.boundBundleID, !id.isEmpty else { return nil }
            return StickyNoteAppTarget(bundleID: id, name: note.boundAppName ?? id)
        }()
        let liveApp = activeExternalApp.flatMap { $0.bundleID == "com.apple.finder" ? nil : $0 }

        if let existingBound {
            addMode(
                "仅在 \(existingBound.name) 显示（支持全屏）",
                mode: .boundApp,
                bundleID: existingBound.bundleID,
                appName: existingBound.name,
                checked: note.displayMode == .boundApp
            )
            if let liveApp, liveApp.bundleID != existingBound.bundleID {
                addMode(
                    "改为仅在 \(liveApp.name) 显示",
                    mode: .boundApp,
                    bundleID: liveApp.bundleID,
                    appName: liveApp.name,
                    checked: false
                )
            }
        } else if let liveApp {
            addMode(
                "仅在 \(liveApp.name) 显示（支持全屏）",
                mode: .boundApp,
                bundleID: liveApp.bundleID,
                appName: liveApp.name,
                checked: note.displayMode == .boundApp
            )
        } else {
            addMode(
                "仅在当前应用显示（请先切换到目标软件）",
                mode: .boundApp,
                checked: false,
                enabled: false
            )
        }

        addMode(
            StickyNoteDisplayMode.floatingAllSpaces.menuTitle,
            mode: .floatingAllSpaces,
            checked: note.displayMode == .floatingAllSpaces
        )
        return menu
    }
}

/// Floating, editable desktop sticky note panel. Closing hides back to library without deleting.
@MainActor
final class StickyNotePanel: NSPanel, NSTextFieldDelegate, NSWindowDelegate {
    let noteID: UUID
    private(set) var note: StickyNote
    private let surface = StickyCardSurfaceView()
    private let header = StickyCardHeaderView()
    private let colorButton = PillActionButton(symbolName: "circle.fill", style: .iconCircle)
    private let titleField = NSTextField()
    private let todoButton = PillActionButton(symbolName: "checklist", style: .iconCircle)
    private let moreButton = PillActionButton(symbolName: "ellipsis", style: .iconCircle)
    private let hideButton = PillActionButton(symbolName: "xmark", style: .iconCircle)
    private let textView = StickyNoteTextView()
    private let scroll = NSScrollView()
    private let modeButton = PillActionButton(title: "桌面底层", symbolName: "desktopcomputer", style: .subtle)
    private let resizeGrip = StickyCardResizeGrip()
    private var saveTimer: DispatchWorkItem?
    private var isApplyingExternalUpdate = false

    var currentExternalAppProvider: (() -> StickyNoteAppTarget?)?
    var onEditContent: ((UUID, String, String) -> Void)?
    var onChangeColor: ((UUID, StickyNoteColor) -> Void)?
    var onDisplayModeChanged: ((UUID, StickyNoteDisplayMode, String?, String?) -> Void)?
    var onWindowStateChanged: ((UUID, CGRect, Double) -> Void)?
    var onHideRequested: ((UUID) -> Void)?
    var onHideAllRequested: (() -> Void)?
    var onOpenLibraryRequested: (() -> Void)?
    var onDeleteRequested: ((UUID) -> Void)?
    var onCopyFullText: ((String) -> Void)?

    init(note: StickyNote, initialFrame: CGRect) {
        self.noteID = note.id
        self.note = note
        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        title = note.displayTitle
        delegate = self
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        contentView = surface

        header.translatesAutoresizingMaskIntoConstraints = false
        header.onDragMoved = { [weak self] origin in
            guard let self else { return }
            let candidate = CGRect(origin: origin, size: self.frame.size)
            let clamped = PinnedImageLayout.clampPartiallyVisible(candidate, in: NSScreen.screens.map(\.visibleFrame))
            self.setFrameOrigin(clamped.origin)
        }
        header.onDragEnded = { [weak self] in self?.notifyWindowState() }
        header.onOpacityDelta = { [weak self] delta in
            guard let self else { return }
            let next = StickyNotesStore.clampedOpacity(self.note.opacity + Double(delta))
            self.note.opacity = next
            self.alphaValue = next
            self.notifyWindowState()
        }

        colorButton.fixedHeight = 20
        colorButton.target = self; colorButton.action = #selector(openColorMenu)
        colorButton.toolTip = "切换卡片颜色"
        colorButton.setAccessibilityLabel("切换便签颜色")

        titleField.isBordered = false; titleField.drawsBackground = false; titleField.focusRingType = .none
        titleField.font = .systemFont(ofSize: 13, weight: .semibold)
        titleField.textColor = .labelColor
        titleField.placeholderString = "便签标题…"
        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1; titleField.usesSingleLineMode = true
        titleField.delegate = self
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleField.setAccessibilityLabel("桌面便签标题")

        todoButton.fixedHeight = 22
        todoButton.target = self; todoButton.action = #selector(toggleTodoPressed)
        todoButton.toolTip = "切换待办项  ⇧⌘L"
        todoButton.setAccessibilityLabel("切换待办项")

        moreButton.fixedHeight = 22
        moreButton.target = self; moreButton.action = #selector(openMoreMenu)
        moreButton.toolTip = "更多操作"
        moreButton.setAccessibilityLabel("更多便签操作")

        hideButton.fixedHeight = 22
        hideButton.target = self; hideButton.action = #selector(hidePressed)
        hideButton.toolTip = "收起到便签库（内容保留）  ⌘W"
        hideButton.setAccessibilityLabel("收起便签")

        let headerRow = NSStackView(views: [colorButton, titleField, todoButton, moreButton, hideButton])
        headerRow.orientation = .horizontal; headerRow.alignment = .centerY; headerRow.spacing = 4
        headerRow.setCustomSpacing(6, after: colorButton)
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(headerRow)

        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.drawsBackground = false; scroll.borderType = .noBorder
        scroll.documentView = textView
        scroll.translatesAutoresizingMaskIntoConstraints = false
        textView.setAccessibilityLabel("桌面便签正文")
        textView.onTextEdited = { [weak self] _ in self?.scheduleContentSave() }

        modeButton.fixedHeight = 20
        modeButton.horizontalPadding = 7
        modeButton.font = .systemFont(ofSize: 10.5, weight: .medium)
        modeButton.target = self; modeButton.action = #selector(openModeMenu)
        modeButton.toolTip = "切换便签贴法（桌面底层 / 仅当前桌面 / 仅指定应用 / 全局置顶）"
        modeButton.setAccessibilityLabel("切换便签显示模式")

        resizeGrip.translatesAutoresizingMaskIntoConstraints = false
        resizeGrip.onResizeDrag = { [weak self] nextSize in
            guard let self else { return }
            let topY = self.frame.maxY
            let nextFrame = CGRect(x: self.frame.minX, y: topY - nextSize.height, width: nextSize.width, height: nextSize.height)
            self.setFrame(nextFrame, display: true)
        }
        resizeGrip.onResizeEnd = { [weak self] in self?.notifyWindowState() }

        surface.addSubview(header)
        surface.addSubview(scroll)
        surface.addSubview(modeButton)
        surface.addSubview(resizeGrip)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: surface.topAnchor),
            header.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 36),
            headerRow.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 10),
            headerRow.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -8),
            headerRow.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: modeButton.topAnchor, constant: -2),
            modeButton.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 8),
            modeButton.bottomAnchor.constraint(equalTo: surface.bottomAnchor, constant: -6),
            modeButton.trailingAnchor.constraint(lessThanOrEqualTo: resizeGrip.leadingAnchor, constant: -6),
            resizeGrip.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -2),
            resizeGrip.bottomAnchor.constraint(equalTo: surface.bottomAnchor, constant: -2),
            resizeGrip.widthAnchor.constraint(equalToConstant: 18),
            resizeGrip.heightAnchor.constraint(equalToConstant: 18)
        ])

        apply(note: note)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func focusBodyForQuickCapture() {
        orderFrontRegardless()
        makeKey()
        makeFirstResponder(textView)
        let end = (textView.string as NSString).length
        textView.setSelectedRange(NSRange(location: end, length: 0))
    }

    func apply(note: StickyNote) {
        self.note = note
        isApplyingExternalUpdate = true
        defer { isApplyingExternalUpdate = false }
        title = note.displayTitle
        if titleField.currentEditor() == nil {
            titleField.stringValue = note.title
        }
        if firstResponder !== textView || textView.string != note.content {
            if textView.string != note.content {
                textView.setPlainText(note.content)
            }
        }
        applyPalette(note.color)
        modeButton.title = note.modeBadgeTitle
        modeButton.symbolName = note.displayMode.symbolName
        applyWindowBehavior(for: note.displayMode)
        alphaValue = StickyNotesStore.clampedOpacity(note.opacity)
    }

    private func applyWindowBehavior(for mode: StickyNoteDisplayMode) {
        switch mode {
        case .desktop:
            isFloatingPanel = false
            level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
            collectionBehavior = [.stationary, .ignoresCycle]
        case .currentSpace:
            isFloatingPanel = false
            level = .normal
            collectionBehavior = []
        case .boundApp:
            isFloatingPanel = true
            level = .floating
            collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        case .floatingAllSpaces:
            isFloatingPanel = true
            level = .floating
            collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        }
    }

    private func applyPalette(_ color: StickyNoteColor) {
        let palette = color.palette
        surface.fillColor = palette.background
        surface.borderColor = palette.border
        header.fillColor = palette.header
        header.borderColor = palette.border
        resizeGrip.tintColor = palette.accent
        textView.noteAccentColor = palette.accent
        colorButton.pillStyle = .tinted(Self.tone(for: color))
    }

    private static func tone(for color: StickyNoteColor) -> ScreenClipTone {
        switch color {
        case .butter: return .amber
        case .sky: return .blue
        case .mint: return .teal
        case .lavender: return .indigo
        case .blush: return .red
        case .graphite: return .slate
        }
    }

    func flushPendingEdits() {
        saveTimer?.cancel(); saveTimer = nil
        let latestTitle = StickyNotesStore.normalizeTitle(titleField.stringValue)
        let latestContent = StickyNotesStore.normalizeContent(textView.string)
        if latestTitle != note.title || latestContent != note.content {
            note.title = latestTitle
            note.content = latestContent
            onEditContent?(noteID, latestTitle, latestContent)
        }
    }

    private func scheduleContentSave() {
        guard !isApplyingExternalUpdate else { return }
        saveTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.flushPendingEdits() }
        }
        saveTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func notifyWindowState() {
        onWindowStateChanged?(noteID, frame, note.opacity)
    }

    func controlTextDidChange(_ obj: Notification) {
        scheduleContentSave()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if NSStringFromSelector(selector) == "insertNewline:" {
            flushPendingEdits()
            makeFirstResponder(self.textView)
            return true
        }
        return false
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let mods = flags.intersection([.command, .shift, .option, .control])
        if mods == [.command] && event.charactersIgnoringModifiers?.lowercased() == "w" {
            hidePressed(); return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        flushPendingEdits()
        hidePressed()
    }

    func windowDidResignKey(_ notification: Notification) {
        flushPendingEdits()
    }

    @objc private func toggleTodoPressed() {
        makeKey()
        makeFirstResponder(textView)
        textView.toggleTodoOnCurrentLine()
    }

    @objc private func hidePressed() {
        flushPendingEdits()
        onHideRequested?(noteID)
    }

    @objc private func openColorMenu() {
        let menu = NSMenu(); menu.font = .systemFont(ofSize: 13)
        for color in StickyNoteColor.allCases {
            let item = NSMenuItem(title: color.displayName, action: #selector(pickColor(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = color.rawValue
            item.state = color == note.color ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: colorButton.bounds.minX, y: colorButton.bounds.maxY + 4), in: colorButton)
    }

    @objc private func openMoreMenu() {
        let menu = NSMenu(); menu.font = .systemFont(ofSize: 13)
        menu.autoenablesItems = false
        let colorItem = NSMenuItem(title: "卡片颜色", action: nil, keyEquivalent: "")
        let colorMenu = NSMenu()
        for color in StickyNoteColor.allCases {
            let opt = NSMenuItem(title: color.displayName, action: #selector(pickColor(_:)), keyEquivalent: "")
            opt.target = self; opt.representedObject = color.rawValue
            opt.state = color == note.color ? .on : .off
            colorMenu.addItem(opt)
        }
        colorItem.submenu = colorMenu
        menu.addItem(colorItem)

        let opacityItem = NSMenuItem(title: "透明度", action: nil, keyEquivalent: "")
        let opacityMenu = NSMenu()
        let curPct = Int((note.opacity * 100).rounded())
        for pct in [100, 90, 75, 55] {
            let opt = NSMenuItem(title: "\(pct)%", action: #selector(pickOpacity(_:)), keyEquivalent: "")
            opt.target = self; opt.tag = pct
            opt.state = abs(curPct - pct) <= 4 ? .on : .off
            opacityMenu.addItem(opt)
        }
        opacityItem.submenu = opacityMenu
        menu.addItem(opacityItem)

        let modeItem = NSMenuItem(title: "贴法：\(note.modeBadgeTitle)", action: nil, keyEquivalent: "")
        modeItem.submenu = StickyNoteModeMenu.build(
            note: note,
            activeExternalApp: currentExternalAppProvider?(),
            target: self,
            action: #selector(pickDisplayMode(_:))
        )
        menu.addItem(modeItem)

        menu.addItem(.separator())
        let copyItem = NSMenuItem(title: "复制全文", action: #selector(copyFullText), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)

        let openLib = NSMenuItem(title: "打开便签库…", action: #selector(openLibrary), keyEquivalent: "")
        openLib.target = self
        menu.addItem(openLib)

        menu.addItem(.separator())
        let hideOne = NSMenuItem(title: "收起到便签库", action: #selector(hidePressed), keyEquivalent: "w")
        hideOne.target = self
        menu.addItem(hideOne)

        let hideAll = NSMenuItem(title: "隐藏全部桌面便签", action: #selector(hideAllPressed), keyEquivalent: "")
        hideAll.target = self
        menu.addItem(hideAll)

        menu.addItem(.separator())
        let deleteItem = NSMenuItem(title: "删除这条便签…", action: #selector(deletePressed), keyEquivalent: "")
        deleteItem.target = self
        menu.addItem(deleteItem)

        menu.popUp(positioning: nil, at: NSPoint(x: moreButton.bounds.minX, y: moreButton.bounds.maxY + 4), in: moreButton)
    }

    @objc private func pickColor(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let color = StickyNoteColor(rawValue: raw) else { return }
        note.color = color
        applyPalette(color)
        onChangeColor?(noteID, color)
    }

    @objc private func pickOpacity(_ sender: NSMenuItem) {
        let next = StickyNotesStore.clampedOpacity(Double(sender.tag) / 100.0)
        note.opacity = next
        alphaValue = next
        notifyWindowState()
    }

    @objc private func openModeMenu() {
        let menu = StickyNoteModeMenu.build(
            note: note,
            activeExternalApp: currentExternalAppProvider?(),
            target: self,
            action: #selector(pickDisplayMode(_:))
        )
        menu.popUp(positioning: nil, at: NSPoint(x: modeButton.bounds.minX, y: modeButton.bounds.maxY + 4), in: modeButton)
    }

    @objc private func pickDisplayMode(_ sender: NSMenuItem) {
        guard let selection = sender.representedObject as? StickyNoteModeMenu.Selection else { return }
        note.displayMode = selection.mode
        if selection.mode == .boundApp {
            note.boundBundleID = selection.bundleID
            note.boundAppName = selection.appName
        }
        modeButton.title = note.modeBadgeTitle
        modeButton.symbolName = note.displayMode.symbolName
        applyWindowBehavior(for: note.displayMode)
        onDisplayModeChanged?(noteID, selection.mode, note.boundBundleID, note.boundAppName)
    }

    @objc private func copyFullText() {
        flushPendingEdits()
        let text = note.title.isEmpty ? note.content : (note.content.isEmpty ? note.title : "\(note.title)\n\n\(note.content)")
        onCopyFullText?(text)
    }

    @objc private func openLibrary() {
        flushPendingEdits()
        onOpenLibraryRequested?()
    }

    @objc private func hideAllPressed() {
        flushPendingEdits()
        onHideAllRequested?()
    }

    @objc private func deletePressed() {
        flushPendingEdits()
        onDeleteRequested?(noteID)
    }
}
