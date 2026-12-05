import AppKit

extension ClipboardTagColor {
    var tone: ScreenClipTone {
        switch self {
        case .blue: return .blue
        case .indigo: return .indigo
        case .teal: return .teal
        case .amber: return .amber
        case .green: return .green
        case .slate: return .slate
        }
    }
}

/// Compact horizontal tag pills rendered directly (never leaks clipped NSButton rects).
@MainActor
final class ClipboardInlineTagsView: NSView {
    struct Item: Equatable {
        let name: String
        let color: ClipboardTagColor
    }

    var items: [Item] = [] {
        didSet {
            guard items != oldValue else { return }
            hoveredIndex = nil
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }
    var compact: Bool = true { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    var isInteractive: Bool = false
    var onSelectTag: ((String) -> Void)?

    private var hoveredIndex: Int?
    private var tracking: NSTrackingArea?
    private var pillRects: [(rect: CGRect, name: String?)] = []

    override var intrinsicContentSize: NSSize {
        guard !items.isEmpty else { return NSSize(width: 0, height: compact ? 16 : 22) }
        let height: CGFloat = compact ? 16 : 20
        let font = NSFont.systemFont(ofSize: compact ? 9.5 : 11, weight: .medium)
        let padX: CGFloat = compact ? 6 : 8
        let dot: CGFloat = compact ? 4 : 5
        let gap: CGFloat = compact ? 4 : 5
        var total: CGFloat = 0
        for (idx, item) in items.prefix(compact ? 3 : items.count).enumerated() {
            if idx > 0 { total += gap }
            let textW = ceil((item.name as NSString).size(withAttributes: [.font: font]).width)
            total += padX + dot + 4 + min(textW, compact ? 64 : 110) + padX
        }
        return NSSize(width: total, height: height)
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        if isInteractive {
            let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
            addTrackingArea(area); tracking = area
        }
        super.updateTrackingAreas()
    }

    override func mouseMoved(with event: NSEvent) {
        guard isInteractive else { return }
        let point = convert(event.locationInWindow, from: nil)
        let idx = pillRects.firstIndex { $0.name != nil && $0.rect.contains(point) }
        if idx != hoveredIndex {
            hoveredIndex = idx
            toolTip = idx.flatMap { pillRects[$0].name }.map { "点击按「\($0)」筛选" }
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredIndex != nil { hoveredIndex = nil; toolTip = nil; needsDisplay = true }
    }

    override func mouseDown(with event: NSEvent) {
        guard isInteractive else { super.mouseDown(with: event); return }
        let point = convert(event.locationInWindow, from: nil)
        if let hit = pillRects.first(where: { $0.name != nil && $0.rect.contains(point) }), let name = hit.name {
            onSelectTag?(name)
        }
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        pillRects = []
        guard !items.isEmpty, bounds.width > 12 else { return }
        let height: CGFloat = min(bounds.height, compact ? 16 : 20)
        let y = ((bounds.height - height) / 2).rounded()
        let font = NSFont.systemFont(ofSize: compact ? 9.5 : 11, weight: .medium)
        let padX: CGFloat = compact ? 5.5 : 7.5
        let dotSize: CGFloat = compact ? 4 : 5
        let dotGap: CGFloat = compact ? 3.5 : 4.5
        let spacing: CGFloat = compact ? 4 : 5
        let maxTextW: CGFloat = compact ? 64 : 116
        let overflowReserve: CGFloat = 26

        var x: CGFloat = 0
        var renderedCount = 0
        for (idx, item) in items.enumerated() {
            let rawSize = (item.name as NSString).size(withAttributes: [.font: font])
            let textW = min(ceil(rawSize.width), maxTextW)
            let pillW = padX + dotSize + dotGap + textW + padX
            let remaining = items.count - idx - 1
            let neededRight = remaining > 0 ? overflowReserve : 0
            let effectivePillW: CGFloat
            if renderedCount == 0 {
                let avail = max(0, bounds.width - neededRight)
                guard avail >= padX * 2 + dotSize + dotGap + 8 else { break }
                effectivePillW = min(pillW, avail)
            } else {
                if x + pillW + neededRight > bounds.width { break }
                effectivePillW = pillW
            }
            let drawTextW = max(6, effectivePillW - (padX * 2 + dotSize + dotGap))
            let rect = CGRect(x: x, y: y, width: effectivePillW, height: height)
            let tone = item.color.tone
            let hovered = isInteractive && hoveredIndex == renderedCount
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: height / 2, yRadius: height / 2)
            (hovered ? tone.hoverBackground : tone.softBackground).setFill()
            path.fill()
            tone.foreground.withAlphaComponent(hovered ? 0.42 : 0.20).setStroke()
            path.lineWidth = 0.7
            path.stroke()

            let dotRect = CGRect(x: rect.minX + padX, y: (rect.midY - dotSize / 2).rounded(), width: dotSize, height: dotSize)
            tone.foreground.setFill()
            NSBezierPath(ovalIn: dotRect).fill()

            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: tone.foreground,
                .paragraphStyle: style
            ]
            let textRect = CGRect(
                x: dotRect.maxX + dotGap,
                y: (rect.midY - rawSize.height / 2).rounded(),
                width: drawTextW,
                height: ceil(rawSize.height)
            )
            (item.name as NSString).draw(in: textRect, withAttributes: attrs)
            pillRects.append((rect, item.name))
            renderedCount += 1
            x = rect.maxX + spacing
        }

        let hiddenCount = items.count - renderedCount
        if hiddenCount > 0 && x + 20 <= bounds.width {
            let label = "+\(hiddenCount)"
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.screenClipSecondaryLabel]
            let sz = (label as NSString).size(withAttributes: attrs)
            let pillW = ceil(sz.width) + 10
            let rect = CGRect(x: x, y: y, width: min(pillW, bounds.width - x), height: height)
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: height / 2, yRadius: height / 2)
            ScreenClipTone.slate.softBackground.setFill(); path.fill()
            (label as NSString).draw(at: CGPoint(x: (rect.midX - sz.width / 2).rounded(), y: (rect.midY - sz.height / 2).rounded()), withAttributes: attrs)
            pillRects.append((rect, nil))
        }
    }
}

/// Horizontally scrollable tag filter strip positioned inline beside the type segmented control.
@MainActor
final class ClipboardTagFilterBar: NSView {
    var tags: [ClipboardTagSummary] = [] {
        didSet {
            guard tags != oldValue else { return }
            scrollOffset = max(0, min(scrollOffset, maxScrollOffset()))
            hoveredIndex = nil
            needsDisplay = true
        }
    }
    var selectedTag: String? {
        didSet {
            guard selectedTag != oldValue else { return }
            ensureSelectedTagVisible()
            needsDisplay = true
        }
    }
    var onToggleTag: ((String) -> Void)?
    var onChangeColor: ((String, ClipboardTagColor) -> Void)?
    var onRenameTag: ((String) -> Void)?
    var onDeleteTag: ((String) -> Void)?

    private var scrollOffset: CGFloat = 0
    private var hoveredIndex: Int?
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("标签筛选")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func pillMetrics() -> [(tag: ClipboardTagSummary, rect: CGRect)] {
        let font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let height: CGFloat = 24
        let y = ((bounds.height - height) / 2).rounded()
        var x: CGFloat = -scrollOffset
        var result: [(ClipboardTagSummary, CGRect)] = []
        for tag in tags {
            let textW = ceil((tag.name as NSString).size(withAttributes: [.font: font]).width)
            let w = min(132, 9 + 5 + 5 + textW + 9)
            result.append((tag, CGRect(x: x.rounded(), y: y, width: w, height: height)))
            x += w + 6
        }
        return result
    }

    private func contentWidth() -> CGFloat {
        let font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        var total: CGFloat = 0
        for (idx, tag) in tags.enumerated() {
            if idx > 0 { total += 6 }
            let textW = ceil((tag.name as NSString).size(withAttributes: [.font: font]).width)
            total += min(132, 9 + 5 + 5 + textW + 9)
        }
        return total
    }

    private func maxScrollOffset() -> CGFloat {
        max(0, contentWidth() - bounds.width)
    }

    private func ensureSelectedTagVisible() {
        guard let selectedTag, bounds.width > 0 else { return }
        let items = pillMetrics()
        guard let hit = items.first(where: { $0.tag.name.caseInsensitiveCompare(selectedTag) == .orderedSame }) else { return }
        if hit.rect.minX < 0 {
            scrollOffset = max(0, scrollOffset + hit.rect.minX - 4)
        } else if hit.rect.maxX > bounds.width {
            scrollOffset = min(maxScrollOffset(), scrollOffset + (hit.rect.maxX - bounds.width) + 4)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        scrollOffset = max(0, min(scrollOffset, maxScrollOffset()))
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area); tracking = area
        super.updateTrackingAreas()
    }

    override func scrollWheel(with event: NSEvent) {
        let maxOffset = maxScrollOffset()
        guard maxOffset > 0 else { super.scrollWheel(with: event); return }
        let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? -event.scrollingDeltaX : -event.scrollingDeltaY
        let next = max(0, min(maxOffset, scrollOffset + delta))
        if abs(next - scrollOffset) > 0.25 {
            scrollOffset = next
            needsDisplay = true
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let idx = pillMetrics().firstIndex { $0.rect.contains(p) }
        if idx != hoveredIndex {
            hoveredIndex = idx
            toolTip = idx.map { tags[$0] }.map { "\($0.name)（\($0.count) 条）· 右键管理标签" }
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredIndex != nil { hoveredIndex = nil; toolTip = nil; needsDisplay = true }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard let hit = pillMetrics().first(where: { $0.rect.contains(p) }) else { return }
        onToggleTag?(hit.tag.name)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let p = convert(event.locationInWindow, from: nil)
        guard let hit = pillMetrics().first(where: { $0.rect.contains(p) }) else { return nil }
        return buildTagContextMenu(for: hit.tag)
    }

    private func buildTagContextMenu(for tag: ClipboardTagSummary) -> NSMenu {
        let menu = NSMenu(); menu.font = .systemFont(ofSize: 13)
        let colorMenu = NSMenu()
        for color in ClipboardTagColor.allCases {
            let item = NSMenuItem(title: color.displayName, action: #selector(selectColor(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = TagColorSelection(tagName: tag.name, color: color)
            item.state = color == tag.color ? .on : .off
            colorMenu.addItem(item)
        }
        let colorRoot = NSMenuItem(title: "标签颜色", action: nil, keyEquivalent: "")
        colorRoot.submenu = colorMenu
        menu.addItem(colorRoot)

        let rename = NSMenuItem(title: "重命名标签…", action: #selector(triggerRename(_:)), keyEquivalent: "")
        rename.target = self; rename.representedObject = tag.name
        menu.addItem(rename)

        menu.addItem(.separator())
        let remove = NSMenuItem(title: "删除标签「\(tag.name)」", action: #selector(triggerDelete(_:)), keyEquivalent: "")
        remove.target = self; remove.representedObject = tag.name
        menu.addItem(remove)
        return menu
    }

    @objc private func selectColor(_ sender: NSMenuItem) {
        guard let selection = sender.representedObject as? TagColorSelection else { return }
        onChangeColor?(selection.tagName, selection.color)
    }

    @objc private func triggerRename(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        onRenameTag?(name)
    }

    @objc private func triggerDelete(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        onDeleteTag?(name)
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        guard !tags.isEmpty else { return }
        let items = pillMetrics()
        let font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let selectedFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        for (idx, item) in items.enumerated() {
            let rect = item.rect
            guard rect.maxX > 0 && rect.minX < bounds.width else { continue }
            let active = selectedTag?.caseInsensitiveCompare(item.tag.name) == .orderedSame
            let hovered = hoveredIndex == idx
            let tone = item.tag.color.tone
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: rect.height / 2, yRadius: rect.height / 2)
            if active {
                tone.solidFill.setFill(); path.fill()
            } else {
                (hovered ? tone.hoverBackground : tone.softBackground).setFill(); path.fill()
                tone.foreground.withAlphaComponent(hovered ? 0.42 : 0.20).setStroke()
                path.lineWidth = 0.75; path.stroke()
            }

            let dotRect = CGRect(x: rect.minX + 9, y: (rect.midY - 2.5).rounded(), width: 5, height: 5)
            (active ? NSColor.white : tone.foreground).setFill()
            NSBezierPath(ovalIn: dotRect).fill()

            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            let attrs: [NSAttributedString.Key: Any] = [
                .font: active ? selectedFont : font,
                .foregroundColor: active ? NSColor.white : tone.foreground,
                .paragraphStyle: style
            ]
            let textH = ceil((item.tag.name as NSString).size(withAttributes: attrs).height)
            let textRect = CGRect(
                x: dotRect.maxX + 5,
                y: (rect.midY - textH / 2).rounded(),
                width: max(8, rect.maxX - dotRect.maxX - 14),
                height: textH
            )
            (item.tag.name as NSString).draw(in: textRect, withAttributes: attrs)
        }
    }
}

private final class TagColorSelection: NSObject {
    let tagName: String
    let color: ClipboardTagColor
    init(tagName: String, color: ClipboardTagColor) { self.tagName = tagName; self.color = color }
}

/// Interactive color dot selector for creating or recoloring clipboard tags.
@MainActor
private final class TagColorPickerView: NSView {
    var selectedColor: ClipboardTagColor = .blue { didSet { needsDisplay = true } }
    var onSelect: ((ClipboardTagColor) -> Void)?

    private let colors = ClipboardTagColor.allCases

    override var intrinsicContentSize: NSSize { NSSize(width: CGFloat(colors.count) * 24 - 6, height: 22) }

    private func dotRects() -> [(color: ClipboardTagColor, rect: CGRect)] {
        colors.enumerated().map { idx, color in
            (color, CGRect(x: CGFloat(idx) * 24 + 2, y: (bounds.height - 16) / 2, width: 16, height: 16))
        }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let hit = dotRects().first(where: { $0.rect.insetBy(dx: -3, dy: -3).contains(p) }) {
            selectedColor = hit.color
            onSelect?(hit.color)
        }
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        for (color, rect) in dotRects() {
            let tone = color.tone
            if color == selectedColor {
                let outer = NSBezierPath(ovalIn: rect.insetBy(dx: -1.5, dy: -1.5))
                tone.foreground.setStroke(); outer.lineWidth = 1.6; outer.stroke()
            }
            tone.solidFill.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 2, dy: 2)).fill()
        }
    }
}

/// Clickable row inside the tag editor popover representing one existing tag.
@MainActor
private final class TagChecklistRowView: NSView {
    private let tagInfo: ClipboardTagSummary
    private let isSelected: Bool
    private var hovered = false
    private var tracking: NSTrackingArea?
    private let moreButton: PillActionButton
    var onToggle: (() -> Void)?
    var onChangeColor: ((ClipboardTagColor) -> Void)?
    var onRename: (() -> Void)?
    var onDelete: (() -> Void)?

    init(tag: ClipboardTagSummary, selected: Bool) {
        self.tagInfo = tag
        self.isSelected = selected
        self.moreButton = PillActionButton(symbolName: "ellipsis", style: .iconCircle)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 28).isActive = true
        moreButton.fixedHeight = 20
        moreButton.target = self
        moreButton.action = #selector(openMenu)
        moreButton.toolTip = "管理标签「\(tag.name)」"
        addSubview(moreButton)
        NSLayoutConstraint.activate([
            moreButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            moreButton.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area); tracking = area
        super.updateTrackingAreas()
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard !moreButton.frame.contains(p) else { return }
        onToggle?()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    @objc private func openMenu() {
        let menu = NSMenu(); menu.font = .systemFont(ofSize: 12.5)
        let colorMenu = NSMenu()
        for color in ClipboardTagColor.allCases {
            let item = NSMenuItem(title: color.displayName, action: #selector(pickColor(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = color.rawValue
            item.state = color == tagInfo.color ? .on : .off
            colorMenu.addItem(item)
        }
        let colorRoot = NSMenuItem(title: "更换颜色", action: nil, keyEquivalent: "")
        colorRoot.submenu = colorMenu
        menu.addItem(colorRoot)
        let rename = NSMenuItem(title: "重命名标签…", action: #selector(triggerRename), keyEquivalent: "")
        rename.target = self; menu.addItem(rename)
        menu.addItem(.separator())
        let remove = NSMenuItem(title: "删除标签", action: #selector(triggerDelete), keyEquivalent: "")
        remove.target = self; menu.addItem(remove)
        menu.popUp(positioning: nil, at: NSPoint(x: moreButton.bounds.minX, y: moreButton.bounds.maxY + 4), in: moreButton)
    }

    @objc private func pickColor(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let color = ClipboardTagColor(rawValue: raw) else { return }
        onChangeColor?(color)
    }
    @objc private func triggerRename() { onRename?() }
    @objc private func triggerDelete() { onDelete?() }

    override func draw(_ dirtyRect: NSRect) {
        let tone = tagInfo.color.tone
        if hovered || isSelected {
            let bg = isSelected ? tone.softBackground : NSColor.screenClipCardHoverFill
            bg.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7).fill()
        }
        let checkRect = CGRect(x: 8, y: (bounds.height - 14) / 2, width: 14, height: 14)
        if isSelected {
            ScreenClipDrawing.drawSymbol("checkmark.circle.fill", pointSize: 13, weight: .semibold, color: tone.foreground, centeredIn: checkRect)
        } else {
            ScreenClipDrawing.drawSymbol("circle", pointSize: 13, weight: .regular, color: NSColor.screenClipSecondaryLabel.withAlphaComponent(0.55), centeredIn: checkRect)
        }
        let dotRect = CGRect(x: checkRect.maxX + 7, y: (bounds.height - 7) / 2, width: 7, height: 7)
        tone.solidFill.setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        let countStr = "\(tagInfo.count)"
        let countAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.screenClipSecondaryLabel
        ]
        let countSize = (countStr as NSString).size(withAttributes: countAttrs)
        let countX = moreButton.frame.minX - 6 - ceil(countSize.width)
        (countStr as NSString).draw(at: CGPoint(x: countX, y: (bounds.midY - countSize.height / 2).rounded()), withAttributes: countAttrs)

        let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingTail
        let nameAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: isSelected ? .semibold : .regular),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style
        ]
        let nameH = ceil((tagInfo.name as NSString).size(withAttributes: nameAttrs).height)
        let nameRect = CGRect(
            x: dotRect.maxX + 7,
            y: (bounds.midY - nameH / 2).rounded(),
            width: max(20, countX - dotRect.maxX - 13),
            height: nameH
        )
        (tagInfo.name as NSString).draw(in: nameRect, withAttributes: nameAttrs)
    }
}

/// Lightweight inline popover for editing a clipboard entry's custom note and tags.
@MainActor
final class ClipboardTagEditorPopover: NSObject, NSPopoverDelegate, NSTextFieldDelegate {
    private let popover = NSPopover()
    private let controller = NSViewController()
    private let noteField = NSTextField()
    private let clearNoteButton = PillActionButton(title: "清空", style: .subtle)
    private let tagField = NSTextField()
    private let addTagButton = PillActionButton(title: "添加", style: .tinted(.blue))
    private let colorPicker = TagColorPickerView()
    private let listStack = NSStackView()
    private let listScroll = NSScrollView()
    private let emptyHint = NSTextField(labelWithString: "输入标签名（如 Prompt、工作）后按回车创建")
    private let footerHint = NSTextField(labelWithString: "")
    private var entry: ClipboardHistoryEntry?
    private var allTags: [ClipboardTagSummary] = []
    private var userPickedColor = false
    private var discardOnClose = false
    private var didCommitSession = false
    private var closedInternally = false
    private var limitFeedback: String?

    var isShown: Bool { popover.isShown }
    var targetEntryID: UUID? { entry?.id }
    var onSaveNote: ((UUID, String?) -> Void)?
    var onAddTag: ((UUID, String, ClipboardTagColor?) -> Void)?
    var onRemoveTag: ((UUID, String) -> Void)?
    var onChangeTagColor: ((String, ClipboardTagColor) -> Void)?
    var onRenameTag: ((String) -> Void)?
    var onDeleteTag: ((String) -> Void)?
    var onClose: ((Bool) -> Void)?

    override init() {
        super.init()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 288, height: 320))
        content.translatesAutoresizingMaskIntoConstraints = false

        let noteHeader = NSTextField(labelWithString: "备注名称")
        noteHeader.font = .systemFont(ofSize: 12, weight: .semibold)
        let noteSub = NSTextField(labelWithString: "仅列表辨识，粘贴保持原内容")
        noteSub.font = .systemFont(ofSize: 10.5); noteSub.textColor = .screenClipSecondaryLabel
        let noteTop = NSStackView(views: [noteHeader, NSView(), noteSub]); noteTop.alignment = .centerY

        noteField.placeholderString = "例如：头脑风暴 Prompt、参考图…"
        noteField.font = .systemFont(ofSize: 12.5)
        noteField.bezelStyle = .roundedBezel
        noteField.delegate = self
        noteField.setAccessibilityLabel("收藏备注名称")

        clearNoteButton.fixedHeight = 22; clearNoteButton.horizontalPadding = 7; clearNoteButton.font = .systemFont(ofSize: 11, weight: .medium)
        clearNoteButton.target = self; clearNoteButton.action = #selector(clearNote)
        let noteRow = NSStackView(views: [noteField, clearNoteButton]); noteRow.spacing = 6; noteRow.alignment = .centerY

        let divider = HairlineDivider(vertical: false)

        let tagHeader = NSTextField(labelWithString: "分类标签")
        tagHeader.font = .systemFont(ofSize: 12, weight: .semibold)
        let tagSub = NSTextField(labelWithString: "打标签自动置顶")
        tagSub.font = .systemFont(ofSize: 10.5); tagSub.textColor = ScreenClipTone.amber.foreground
        let tagTop = NSStackView(views: [tagHeader, NSView(), tagSub]); tagTop.alignment = .centerY

        tagField.placeholderString = "输入标签名或筛选，回车添加…"
        tagField.font = .systemFont(ofSize: 12.5)
        tagField.bezelStyle = .roundedBezel
        tagField.delegate = self
        tagField.setAccessibilityLabel("新增或筛选标签")

        addTagButton.fixedHeight = 22; addTagButton.horizontalPadding = 9; addTagButton.font = .systemFont(ofSize: 11.5, weight: .medium)
        addTagButton.target = self; addTagButton.action = #selector(submitTagField)
        let tagInputRow = NSStackView(views: [tagField, addTagButton]); tagInputRow.spacing = 6; tagInputRow.alignment = .centerY

        let colorLabel = NSTextField(labelWithString: "颜色")
        colorLabel.font = .systemFont(ofSize: 11); colorLabel.textColor = .screenClipSecondaryLabel
        colorPicker.onSelect = { [weak self] _ in self?.userPickedColor = true }
        let colorRow = NSStackView(views: [colorLabel, colorPicker, NSView()]); colorRow.spacing = 8; colorRow.alignment = .centerY

        listStack.orientation = .vertical; listStack.alignment = .leading; listStack.spacing = 2
        listStack.translatesAutoresizingMaskIntoConstraints = false
        let clipDoc = FlippedStackContainer(stack: listStack)
        listScroll.hasVerticalScroller = true; listScroll.autohidesScrollers = true
        listScroll.drawsBackground = false; listScroll.borderType = .noBorder
        listScroll.documentView = clipDoc
        listScroll.translatesAutoresizingMaskIntoConstraints = false

        emptyHint.font = .systemFont(ofSize: 11.5); emptyHint.textColor = .screenClipSecondaryLabel
        emptyHint.alignment = .center; emptyHint.translatesAutoresizingMaskIntoConstraints = false

        footerHint.font = .systemFont(ofSize: 11); footerHint.textColor = .systemRed
        footerHint.lineBreakMode = .byTruncatingTail
        footerHint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        footerHint.isHidden = true
        let doneButton = PillActionButton(title: "完成", style: .primary(.blue), target: self, action: #selector(finishEditing))
        doneButton.fixedHeight = 24; doneButton.horizontalPadding = 12; doneButton.font = .systemFont(ofSize: 11.5, weight: .medium)
        let footerRow = NSStackView(views: [footerHint, NSView(), doneButton]); footerRow.spacing = 8; footerRow.alignment = .centerY

        let mainStack = NSStackView(views: [noteTop, noteRow, divider, tagTop, tagInputRow, colorRow, listScroll, footerRow])
        mainStack.orientation = .vertical; mainStack.alignment = .leading; mainStack.spacing = 8
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(mainStack)
        content.addSubview(emptyHint)

        for child in mainStack.arrangedSubviews {
            child.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: 288),
            mainStack.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            mainStack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            mainStack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            mainStack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            listScroll.heightAnchor.constraint(equalToConstant: 126),
            clipDoc.widthAnchor.constraint(equalTo: listScroll.contentView.widthAnchor),
            emptyHint.centerXAnchor.constraint(equalTo: listScroll.centerXAnchor),
            emptyHint.centerYAnchor.constraint(equalTo: listScroll.centerYAnchor),
            emptyHint.widthAnchor.constraint(lessThanOrEqualTo: listScroll.widthAnchor, constant: -8)
        ])

        controller.view = content
        popover.contentViewController = controller
    }

    func show(relativeTo positioningView: NSView, entry: ClipboardHistoryEntry, allTags: [ClipboardTagSummary], focusNote: Bool) {
        if popover.isShown {
            closedInternally = true
            popover.close()
        }
        self.entry = entry
        self.allTags = allTags
        self.userPickedColor = false
        self.discardOnClose = false
        self.didCommitSession = false
        self.closedInternally = false
        self.limitFeedback = nil
        noteField.stringValue = entry.note ?? ""
        clearNoteButton.isHidden = noteField.stringValue.isEmpty
        tagField.stringValue = ""
        colorPicker.selectedColor = .blue
        rebuildTagList()
        popover.show(relativeTo: positioningView.bounds, of: positioningView, preferredEdge: .maxY)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.popover.isShown else { return }
            let target = focusNote ? self.noteField : self.tagField
            target.window?.makeFirstResponder(target)
            target.currentEditor()?.moveToEndOfLine(nil)
        }
    }

    func update(entry: ClipboardHistoryEntry, allTags: [ClipboardTagSummary]) {
        guard self.entry?.id == entry.id else { return }
        self.entry = entry
        self.allTags = allTags
        if noteField.currentEditor() == nil {
            noteField.stringValue = entry.note ?? ""
        }
        clearNoteButton.isHidden = noteField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        rebuildTagList()
    }

    func close(discard: Bool = false) {
        discardOnClose = discard
        closedInternally = true
        if popover.isShown {
            popover.close()
        } else if !discard {
            commitNoteIfChanged()
        }
    }

    private func commitNoteIfChanged() {
        guard !discardOnClose, !didCommitSession, let entry else { return }
        didCommitSession = true
        let normalized = ClipboardHistoryStore.normalizeNote(noteField.stringValue)
        if normalized != entry.note {
            onSaveNote?(entry.id, normalized)
        }
    }

    private func rebuildTagList() {
        for view in listStack.arrangedSubviews {
            listStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        let filter = tagField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = allTags.filter { filter.isEmpty || $0.name.localizedStandardContains(filter) }
        emptyHint.isHidden = !visible.isEmpty
        emptyHint.textColor = .screenClipSecondaryLabel
        emptyHint.stringValue = allTags.isEmpty ? "输入标签名（如 Prompt、工作）后按回车创建" : "按回车直接创建标签「\(filter)」"
        if let limitFeedback {
            footerHint.stringValue = limitFeedback
            footerHint.isHidden = false
        } else {
            footerHint.stringValue = ""
            footerHint.isHidden = true
        }
        guard let entry else { return }
        for tag in visible {
            let row = TagChecklistRowView(tag: tag, selected: entry.hasTag(tag.name))
            row.onToggle = { [weak self] in
                guard let self, let current = self.entry else { return }
                self.limitFeedback = nil
                if current.hasTag(tag.name) {
                    self.onRemoveTag?(current.id, tag.name)
                } else if current.tags.count >= ClipboardHistoryStore.maxTagsPerEntry {
                    self.limitFeedback = "单条记录最多添加 \(ClipboardHistoryStore.maxTagsPerEntry) 个标签"
                    self.rebuildTagList()
                } else {
                    self.onAddTag?(current.id, tag.name, nil)
                }
            }
            row.onChangeColor = { [weak self] color in self?.onChangeTagColor?(tag.name, color) }
            row.onRename = { [weak self] in self?.onRenameTag?(tag.name) }
            row.onDelete = { [weak self] in self?.onDeleteTag?(tag.name) }
            listStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
        }
        addTagButton.isEnabled = !filter.isEmpty
    }

    @objc private func clearNote() {
        noteField.stringValue = ""
        clearNoteButton.isHidden = true
        if let entry { onSaveNote?(entry.id, nil) }
    }

    @objc private func submitTagField() {
        guard let entry else { return }
        let raw = tagField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { finishEditing(); return }
        if !entry.hasTag(raw) && entry.tags.count >= ClipboardHistoryStore.maxTagsPerEntry {
            limitFeedback = "单条记录最多添加 \(ClipboardHistoryStore.maxTagsPerEntry) 个标签"
            rebuildTagList()
            return
        }
        limitFeedback = nil
        let existing = allTags.first { $0.name.caseInsensitiveCompare(raw) == .orderedSame }
        let chosenColor: ClipboardTagColor? = existing != nil ? nil : colorPicker.selectedColor
        onAddTag?(entry.id, raw, chosenColor)
        tagField.stringValue = ""
        userPickedColor = false
        rebuildTagList()
    }

    @objc private func finishEditing() {
        if let entry {
            let pendingTag = tagField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !pendingTag.isEmpty {
                if !entry.hasTag(pendingTag) && entry.tags.count >= ClipboardHistoryStore.maxTagsPerEntry {
                    limitFeedback = "单条记录最多添加 \(ClipboardHistoryStore.maxTagsPerEntry) 个标签"
                    rebuildTagList()
                    return
                }
                let existing = allTags.first { $0.name.caseInsensitiveCompare(pendingTag) == .orderedSame }
                let chosenColor: ClipboardTagColor? = existing != nil ? nil : colorPicker.selectedColor
                onAddTag?(entry.id, pendingTag, chosenColor)
                tagField.stringValue = ""
                userPickedColor = false
            }
        }
        discardOnClose = false
        closedInternally = true
        popover.close()
    }

    func controlTextDidChange(_ obj: Notification) {
        if let field = obj.object as? NSTextField, field === noteField {
            clearNoteButton.isHidden = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return
        }
        limitFeedback = nil
        let text = tagField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !userPickedColor, !text.isEmpty {
            colorPicker.selectedColor = ClipboardTagColor.suggested(for: text)
        }
        rebuildTagList()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch NSStringFromSelector(selector) {
        case "insertNewline:":
            if control === noteField {
                discardOnClose = false
                closedInternally = true
                popover.close()
            } else {
                submitTagField()
            }
            return true
        case "cancelOperation:":
            discardOnClose = true
            closedInternally = true
            popover.close()
            return true
        default:
            return false
        }
    }

    func popoverWillClose(_ notification: Notification) {
        commitNoteIfChanged()
    }

    func popoverDidClose(_ notification: Notification) {
        let internalClose = closedInternally
        closedInternally = false
        onClose?(internalClose)
    }
}

private final class FlippedStackContainer: NSView {
    override var isFlipped: Bool { true }
    init(stack: NSStackView) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}
