import AppKit
import Carbon
import OSLog

private final class StickyListLabel: NSTextField {
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: super.intrinsicContentSize.height)
    }
}

private final class StickyNoteRowView: NSTableRowView {
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override func drawSelection(in dirtyRect: NSRect) {
        guard isSelected else { return }
        let pill = NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 2), xRadius: 9, yRadius: 9)
        ScreenClipTone.amber.softBackground.setFill()
        pill.fill()
        ScreenClipTone.amber.foreground.withAlphaComponent(0.32).setStroke()
        pill.lineWidth = 0.8
        pill.stroke()
    }
}

@MainActor
private final class StickySwatchView: NSView {
    var swatchColor: NSColor = StickyNoteColor.butter.palette.swatch { didSet { needsDisplay = true } }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        swatchColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.width / 2, yRadius: bounds.width / 2).fill()
    }
}

@MainActor
private final class StickyBrandBadge: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 22).isActive = true
        heightAnchor.constraint(equalToConstant: 22).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        ScreenClipTone.amber.softBackground.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        ScreenClipDrawing.drawSymbol("note.text", pointSize: 11.5, weight: .semibold, color: ScreenClipTone.amber.foreground, centeredIn: bounds)
    }
}

@MainActor
private final class StickyNoteCell: NSTableCellView {
    let swatch = StickySwatchView()
    let titleLabel = StickyListLabel(labelWithString: "")
    let metaLabel = StickyListLabel(labelWithString: "")
    let pinButton = PillActionButton(symbolName: "pin", style: .iconCircle)
    var noteID: UUID?
    var onTogglePin: ((UUID) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1; titleLabel.usesSingleLineMode = true

        metaLabel.font = .systemFont(ofSize: 11)
        metaLabel.textColor = .screenClipSecondaryLabel
        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.maximumNumberOfLines = 1; metaLabel.usesSingleLineMode = true

        pinButton.fixedHeight = 24
        pinButton.target = self; pinButton.action = #selector(togglePinPressed)

        let stack = NSStackView(views: [titleLabel, metaLabel])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 3

        for view in [swatch, stack, pinButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            swatch.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 13),
            swatch.centerYAnchor.constraint(equalTo: centerYAnchor),
            swatch.widthAnchor.constraint(equalToConstant: 4),
            swatch.heightAnchor.constraint(equalToConstant: 30),
            stack.leadingAnchor.constraint(equalTo: swatch.trailingAnchor, constant: 10),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.trailingAnchor.constraint(equalTo: pinButton.leadingAnchor, constant: -8),
            titleLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            metaLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            pinButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            pinButton.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func togglePinPressed() {
        if let noteID { onTogglePin?(noteID) }
    }
}

/// Library & quick-jot hub for managing multiple sticky notes and choosing which ones stick on the desktop.
@MainActor
final class StickyNotesWindow: NSPanel, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSTextFieldDelegate, NSWindowDelegate {
    private let store: StickyNotesStore
    private let search = NSSearchField()
    private let filters = PillSegmentedControl(titles: ["全部", "已贴屏", "已隐藏"])
    private let colorFilter = StickyColorDotsView()
    private let countBadge = TagPillView(text: "", tone: .slate)
    private let toggleAllButton = PillActionButton(title: "隐藏桌面便签", symbolName: "eye.slash", style: .tinted(.amber))
    private let createButton = PillActionButton(title: "新建便签", symbolName: "plus", style: .primary(.blue))
    private let table = NSTableView()
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")

    private let editorTitle = NSTextField()
    private let editorColorDots = StickyColorDotsView()
    private let modeButton = PillActionButton(title: "桌面底层", symbolName: "desktopcomputer", style: .subtle)
    private let stickButton = PillActionButton(title: "贴到桌面", symbolName: "pin", style: .tinted(.amber))
    private let copyButton = PillActionButton(symbolName: "doc.on.doc", style: .iconCircle)
    private let deleteButton = PillActionButton(symbolName: "trash", style: .iconCircle)
    private let editorText = StickyNoteTextView()
    private let editorScroll = NSScrollView()
    private let todoButton = PillActionButton(title: "待办", symbolName: "checklist", style: .subtle)
    private let editorMeta = NSTextField(labelWithString: "")
    private let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter(); f.unitsStyle = .short; return f
    }()

    private var visibleNotes: [StickyNote] = []
    private var selectedNoteID: UUID?
    private var filterColor: StickyNoteColor?
    private var saveTimer: DispatchWorkItem?
    private var applyingRows = false

    var currentExternalAppProvider: (() -> StickyNoteAppTarget?)?
    var onTogglePinDesktop: ((UUID, Bool) -> Void)?
    var onChangeDisplayMode: ((UUID, StickyNoteDisplayMode, String?, String?) -> Void)?
    var onToggleAllDesktopHidden: (() -> Void)?
    var onDeleteNote: ((UUID) -> Void)?
    var onNoteEdited: ((UUID) -> Void)?
    var onCopyText: ((String) -> Void)?

    init(store: StickyNotesStore) {
        self.store = store
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 676, height: 452),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        title = "桌面便签"; titleVisibility = .hidden; titlebarAppearsTransparent = true
        isReleasedWhenClosed = false; isMovableByWindowBackground = true
        delegate = self; hidesOnDeactivate = false; level = .floating
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        minSize = NSSize(width: 620, height: 400); maxSize = NSSize(width: 780, height: 580)
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(button)?.isHidden = true
        }

        let root = FrostedSurface(radius: 18)
        contentView = root

        let brandBadge = StickyBrandBadge()
        let brand = NSTextField(labelWithString: "桌面便签")
        brand.font = .systemFont(ofSize: 13.5, weight: .semibold); brand.textColor = .labelColor

        toggleAllButton.fixedHeight = 26; toggleAllButton.horizontalPadding = 10; toggleAllButton.font = .systemFont(ofSize: 11.5, weight: .medium)
        toggleAllButton.target = self; toggleAllButton.action = #selector(toggleAllPressed)
        toggleAllButton.setAccessibilityLabel("隐藏或恢复桌面全部便签")

        createButton.fixedHeight = 26; createButton.horizontalPadding = 10; createButton.font = .systemFont(ofSize: 11.5, weight: .semibold)
        createButton.target = self; createButton.action = #selector(createPressed)
        createButton.setAccessibilityLabel("新建便签")

        let closeBtn = PillActionButton(symbolName: "xmark", style: .iconCircle, target: self, action: #selector(closeHub))
        closeBtn.fixedHeight = 24; closeBtn.toolTip = "关闭便签库（便签内容保留）  Esc"
        closeBtn.setAccessibilityLabel("关闭便签库")

        let titlebar = NSStackView(views: [brandBadge, brand, countBadge, NSView(), toggleAllButton, createButton, closeBtn])
        titlebar.spacing = 8; titlebar.alignment = .centerY

        let searchCard = InsetCardView(radius: 11)
        searchCard.translatesAutoresizingMaskIntoConstraints = false
        search.placeholderString = "搜索便签标题或想法内容…"; search.delegate = self
        search.sendsSearchStringImmediately = true; search.font = .systemFont(ofSize: 13.5)
        search.isBordered = false; search.drawsBackground = false; search.focusRingType = .none
        search.translatesAutoresizingMaskIntoConstraints = false
        search.setAccessibilityLabel("搜索便签")
        searchCard.addSubview(search)
        NSLayoutConstraint.activate([
            search.leadingAnchor.constraint(equalTo: searchCard.leadingAnchor, constant: 10),
            search.trailingAnchor.constraint(equalTo: searchCard.trailingAnchor, constant: -10),
            search.centerYAnchor.constraint(equalTo: searchCard.centerYAnchor)
        ])

        filters.selectedSegment = 0
        filters.target = self; filters.action = #selector(filterChanged)
        filters.setAccessibilityLabel("便签显示状态筛选")

        colorFilter.allowDeselect = true
        colorFilter.dotDiameter = 13; colorFilter.dotSpacing = 6
        colorFilter.onSelect = { [weak self] color in
            self?.filterColor = color
            self?.refresh()
        }
        let filterDivider = HairlineDivider(vertical: true)
        filterDivider.heightAnchor.constraint(equalToConstant: 14).isActive = true
        let filterRow = NSStackView(views: [filters, filterDivider, colorFilter, NSView()])
        filterRow.spacing = 10; filterRow.alignment = .centerY

        // Left notes list (opaque ReadableSurface).
        let listScroll = NSScrollView(); listScroll.hasVerticalScroller = true; listScroll.autohidesScrollers = true
        listScroll.drawsBackground = true; listScroll.backgroundColor = .textBackgroundColor
        listScroll.wantsLayer = true; listScroll.layer?.cornerRadius = 12; listScroll.layer?.masksToBounds = true
        listScroll.layer?.borderWidth = 0.7; listScroll.layer?.borderColor = NSColor.screenClipCardBorder.cgColor
        table.addTableColumn(NSTableColumn(identifier: .init("note")))
        table.headerView = nil; table.intercellSpacing = NSSize(width: 0, height: 2)
        table.style = .plain; table.backgroundColor = .textBackgroundColor; table.selectionHighlightStyle = .regular
        table.dataSource = self; table.delegate = self; table.rowHeight = 58
        table.setAccessibilityLabel("便签列表")
        listScroll.documentView = table
        listScroll.contentView.drawsBackground = true; listScroll.contentView.backgroundColor = .textBackgroundColor

        emptyLabel.font = .systemFont(ofSize: 12.5); emptyLabel.textColor = .screenClipSecondaryLabel
        emptyLabel.alignment = .center; emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        // Right live editor (opaque ReadableSurface).
        let detail = ReadableSurface(); detail.usesOpaqueBackground = true
        editorTitle.isBordered = false; editorTitle.drawsBackground = false; editorTitle.focusRingType = .none
        editorTitle.font = .systemFont(ofSize: 15, weight: .semibold); editorTitle.textColor = .labelColor
        editorTitle.placeholderString = "输入项目或主题标题…"
        editorTitle.lineBreakMode = .byTruncatingTail; editorTitle.maximumNumberOfLines = 1; editorTitle.usesSingleLineMode = true
        editorTitle.delegate = self; editorTitle.setAccessibilityLabel("便签标题")
        editorTitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        stickButton.fixedHeight = 24; stickButton.horizontalPadding = 9; stickButton.font = .systemFont(ofSize: 11.5, weight: .medium)
        stickButton.target = self; stickButton.action = #selector(toggleSelectedStick)
        stickButton.setAccessibilityLabel("贴到桌面或收起")

        copyButton.fixedHeight = 24; copyButton.target = self; copyButton.action = #selector(copySelected)
        copyButton.toolTip = "复制便签全文"; copyButton.setAccessibilityLabel("复制便签全文")

        deleteButton.fixedHeight = 24; deleteButton.target = self; deleteButton.action = #selector(deleteSelected)
        deleteButton.toolTip = "删除便签"; deleteButton.setAccessibilityLabel("删除便签")

        let editorHeader = NSStackView(views: [editorTitle, stickButton, copyButton, deleteButton])
        editorHeader.spacing = 6; editorHeader.alignment = .centerY

        editorColorDots.allowDeselect = false; editorColorDots.dotDiameter = 13; editorColorDots.dotSpacing = 6
        editorColorDots.onSelect = { [weak self] color in
            guard let self, let id = self.selectedNoteID, let color else { return }
            self.store.updateContent(id: id, color: color)
            self.onNoteEdited?(id)
        }
        let colorHint = NSTextField(labelWithString: "颜色")
        colorHint.font = .systemFont(ofSize: 11); colorHint.textColor = .screenClipSecondaryLabel
        modeButton.fixedHeight = 22; modeButton.horizontalPadding = 8; modeButton.font = .systemFont(ofSize: 11, weight: .medium)
        modeButton.target = self; modeButton.action = #selector(openModeMenu)
        modeButton.toolTip = "选择这张便签贴出后的显示方式"
        modeButton.setAccessibilityLabel("选择便签显示模式")
        let colorBar = NSStackView(views: [colorHint, editorColorDots, NSView(), modeButton])
        colorBar.spacing = 8; colorBar.alignment = .centerY

        let topDiv = HairlineDivider(vertical: false)
        let botDiv = HairlineDivider(vertical: false)

        editorScroll.hasVerticalScroller = true; editorScroll.autohidesScrollers = true
        editorScroll.drawsBackground = false; editorScroll.borderType = .noBorder
        editorScroll.documentView = editorText
        editorText.setAccessibilityLabel("便签正文编辑区")
        editorText.onTextEdited = { [weak self] _ in self?.scheduleEditorSave() }

        todoButton.fixedHeight = 24; todoButton.horizontalPadding = 8; todoButton.font = .systemFont(ofSize: 11, weight: .medium)
        todoButton.target = self; todoButton.action = #selector(toggleTodoPressed)
        todoButton.toolTip = "当前行切换为待办勾选  ⇧⌘L"
        todoButton.setAccessibilityLabel("切换待办项")

        let todoHint = KeycapHintView(key: "⌘↵", label: "勾选完成")
        editorMeta.font = .systemFont(ofSize: 11); editorMeta.textColor = .screenClipSecondaryLabel
        let editorFooter = NSStackView(views: [todoButton, todoHint, NSView(), editorMeta])
        editorFooter.spacing = 8; editorFooter.alignment = .centerY

        for view in [editorHeader, colorBar, topDiv, editorScroll, botDiv, editorFooter] {
            view.translatesAutoresizingMaskIntoConstraints = false
            detail.addSubview(view)
            let pad: CGFloat = (view === topDiv || view === botDiv) ? 0 : 14
            view.leadingAnchor.constraint(equalTo: detail.leadingAnchor, constant: pad).isActive = true
            view.trailingAnchor.constraint(equalTo: detail.trailingAnchor, constant: -pad).isActive = true
        }
        NSLayoutConstraint.activate([
            editorHeader.topAnchor.constraint(equalTo: detail.topAnchor, constant: 12), editorHeader.heightAnchor.constraint(equalToConstant: 26),
            colorBar.topAnchor.constraint(equalTo: editorHeader.bottomAnchor, constant: 6), colorBar.heightAnchor.constraint(equalToConstant: 20),
            topDiv.topAnchor.constraint(equalTo: colorBar.bottomAnchor, constant: 8),
            editorScroll.topAnchor.constraint(equalTo: topDiv.bottomAnchor, constant: 4),
            editorScroll.bottomAnchor.constraint(equalTo: botDiv.topAnchor, constant: -4),
            botDiv.bottomAnchor.constraint(equalTo: editorFooter.topAnchor, constant: -8),
            editorFooter.bottomAnchor.constraint(equalTo: detail.bottomAnchor, constant: -10), editorFooter.heightAnchor.constraint(equalToConstant: 24)
        ])

        let split = NSStackView(views: [listScroll, detail])
        split.spacing = 10; split.distribution = .fill
        listScroll.heightAnchor.constraint(equalTo: split.heightAnchor).isActive = true
        detail.heightAnchor.constraint(equalTo: split.heightAnchor).isActive = true
        listScroll.widthAnchor.constraint(equalTo: split.widthAnchor, multiplier: 0.42).isActive = true
        detail.widthAnchor.constraint(equalTo: split.widthAnchor, multiplier: 0.58, constant: -10).isActive = true

        for view in [titlebar, searchCard, filterRow, split] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
            view.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16).isActive = true
            view.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16).isActive = true
        }
        root.addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            titlebar.topAnchor.constraint(equalTo: root.topAnchor, constant: 12), titlebar.heightAnchor.constraint(equalToConstant: 28),
            searchCard.topAnchor.constraint(equalTo: titlebar.bottomAnchor, constant: 9), searchCard.heightAnchor.constraint(equalToConstant: 34),
            filterRow.topAnchor.constraint(equalTo: searchCard.bottomAnchor, constant: 9), filterRow.heightAnchor.constraint(equalToConstant: 28),
            split.topAnchor.constraint(equalTo: filterRow.bottomAnchor, constant: 10),
            split.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
            emptyLabel.centerXAnchor.constraint(equalTo: listScroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: listScroll.centerYAnchor),
            emptyLabel.widthAnchor.constraint(equalTo: listScroll.widthAnchor, constant: -24)
        ])
        center()
        refresh()
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func present(select id: UUID? = nil, focusBody: Bool = false) {
        if let id { selectedNoteID = id }
        if store.notes.isEmpty {
            let first = store.create(title: "", content: "", color: .butter, pinnedToDesktop: false)
            selectedNoteID = first.id
        }
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        if focusBody {
            makeFirstResponder(editorText)
        } else if store.note(id: selectedNoteID ?? UUID())?.content.isEmpty == true {
            makeFirstResponder(editorTitle)
        }
    }

    func flushPendingEdits() {
        saveTimer?.cancel(); saveTimer = nil
        guard let id = selectedNoteID, let existing = store.note(id: id) else { return }
        let t = StickyNotesStore.normalizeTitle(editorTitle.stringValue)
        let c = StickyNotesStore.normalizeContent(editorText.string)
        if t != existing.title || c != existing.content {
            store.updateContent(id: id, title: t, content: c)
            onNoteEdited?(id)
        }
    }

    func refresh() {
        applyingRows = true; defer { applyingRows = false }
        let total = store.notes.count
        let pinnedCount = store.desktopPinnedNotes.count
        countBadge.text = pinnedCount > 0 ? "\(total) 张 · \(pinnedCount) 张贴屏" : (total > 0 ? "\(total) 张" : "")
        countBadge.isHidden = total == 0

        toggleAllButton.isHidden = pinnedCount == 0
        toggleAllButton.title = store.allDesktopHidden ? "恢复桌面便签 (\(pinnedCount))" : "隐藏桌面便签 (\(pinnedCount))"
        toggleAllButton.symbolName = store.allDesktopHidden ? "eye" : "eye.slash"
        toggleAllButton.pillStyle = store.allDesktopHidden ? .tinted(.green) : .tinted(.amber)

        visibleNotes = store.matching(search.stringValue, filter: filters.selectedSegment, color: filterColor)
        table.reloadData()

        if let current = selectedNoteID, let idx = visibleNotes.firstIndex(where: { $0.id == current }) {
            table.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
        } else if let first = visibleNotes.first {
            selectedNoteID = first.id
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        } else {
            selectedNoteID = nil
        }

        emptyLabel.isHidden = !visibleNotes.isEmpty
        emptyLabel.stringValue = (!search.stringValue.isEmpty || filters.selectedSegment != 0 || filterColor != nil)
            ? "没有匹配的便签" : "还没有便签\n点击右上角「新建便签」随时记下想法"
        updateEditor()
    }

    private func updateEditor() {
        let note = selectedNoteID.flatMap { store.note(id: $0) }
        let hasNote = note != nil
        editorTitle.isEnabled = hasNote
        editorText.isEditable = hasNote
        modeButton.isEnabled = hasNote
        stickButton.isEnabled = hasNote
        copyButton.isEnabled = hasNote
        deleteButton.isEnabled = hasNote
        todoButton.isEnabled = hasNote

        guard let note else {
            editorTitle.stringValue = ""
            editorText.setPlainText("")
            editorColorDots.selectedColor = nil
            editorMeta.stringValue = ""
            modeButton.title = StickyNoteDisplayMode.desktop.shortLabel
            modeButton.symbolName = StickyNoteDisplayMode.desktop.symbolName
            stickButton.title = "贴到桌面"; stickButton.symbolName = "pin"; stickButton.pillStyle = .tinted(.amber)
            return
        }
        if editorTitle.currentEditor() == nil { editorTitle.stringValue = note.title }
        if firstResponder !== editorText || editorText.string != note.content {
            editorText.setPlainText(note.content)
        }
        editorColorDots.selectedColor = note.color
        editorText.noteAccentColor = note.color.palette.accent
        modeButton.title = note.modeBadgeTitle
        modeButton.symbolName = note.displayMode.symbolName

        let onDesktop = note.isPinnedToDesktop && !store.allDesktopHidden
        stickButton.title = note.isPinnedToDesktop ? (onDesktop ? "从桌面收起" : "恢复贴屏") : "贴到桌面"
        stickButton.symbolName = note.isPinnedToDesktop ? "pin.fill" : "pin"
        stickButton.pillStyle = note.isPinnedToDesktop ? .primary(.amber) : .tinted(.amber)

        let stats = StickyNoteTodo.stats(in: note.content)
        let chars = note.content.count
        editorMeta.stringValue = stats.total > 0 ? "待办 \(stats.completed)/\(stats.total) · \(chars) 字" : "\(chars) 字 · 自动保存"
    }

    private func scheduleEditorSave() {
        saveTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.flushPendingEdits() }
        }
        saveTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visibleNotes.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { StickyNoteRowView() }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard visibleNotes.indices.contains(row) else { return nil }
        let note = visibleNotes[row]
        let id = NSUserInterfaceItemIdentifier("sticky-note-cell")
        let cell = (table.makeView(withIdentifier: id, owner: self) as? StickyNoteCell) ?? StickyNoteCell(frame: .zero)
        cell.identifier = id
        cell.noteID = note.id
        cell.swatch.swatchColor = note.color.palette.swatch
        cell.titleLabel.stringValue = note.displayTitle
        let stats = StickyNoteTodo.stats(in: note.content)
        let age = abs(Date().timeIntervalSince(note.updatedAt)) < 60
            ? "刚刚" : relativeFormatter.localizedString(for: note.updatedAt, relativeTo: Date())
        let todoPrefix = stats.total > 0 ? "☑ \(stats.completed)/\(stats.total) · " : ""
        cell.metaLabel.stringValue = "\(todoPrefix)\(age) · \(note.snippet)"
        cell.pinButton.symbolName = note.isPinnedToDesktop ? "pin.fill" : "pin"
        cell.pinButton.pillStyle = note.isPinnedToDesktop ? .tinted(.amber) : .iconCircle
        cell.pinButton.toolTip = note.isPinnedToDesktop ? "从桌面收起（\(note.modeBadgeTitle)）" : "贴出显示（\(note.modeBadgeTitle)）"
        cell.pinButton.setAccessibilityLabel(note.isPinnedToDesktop ? "从桌面收起便签" : "将便签贴到桌面")
        cell.onTogglePin = { [weak self] noteID in
            guard let self, let current = self.store.note(id: noteID) else { return }
            self.flushPendingEdits()
            self.onTogglePinDesktop?(noteID, !current.isPinnedToDesktop)
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !applyingRows else { return }
        flushPendingEdits()
        guard visibleNotes.indices.contains(table.selectedRow) else { selectedNoteID = nil; updateEditor(); return }
        selectedNoteID = visibleNotes[table.selectedRow].id
        updateEditor()
    }

    func controlTextDidChange(_ obj: Notification) {
        if let field = obj.object as? NSSearchField, field === search {
            refresh()
            return
        }
        scheduleEditorSave()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if control === editorTitle && NSStringFromSelector(selector) == "insertNewline:" {
            flushPendingEdits()
            makeFirstResponder(editorText)
            return true
        }
        return false
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let mods = flags.intersection([.command, .shift, .option, .control])
        if mods == [.command] && event.charactersIgnoringModifiers?.lowercased() == "n" {
            createPressed(); return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) { closeHub() }
    func windowWillClose(_ notification: Notification) { flushPendingEdits() }

    @objc private func filterChanged() { refresh() }
    @objc private func closeHub() { flushPendingEdits(); orderOut(nil) }

    @objc private func createPressed() {
        flushPendingEdits()
        let nextColor = filterColor ?? .butter
        let note = store.create(title: "", content: "", color: nextColor, pinnedToDesktop: false)
        search.stringValue = ""
        if filters.selectedSegment == 1 { filters.selectedSegment = 0 }
        selectedNoteID = note.id
        refresh()
        makeFirstResponder(editorTitle)
    }

    @objc private func openModeMenu() {
        guard let id = selectedNoteID, let note = store.note(id: id) else { return }
        let menu = StickyNoteModeMenu.build(
            note: note,
            activeExternalApp: currentExternalAppProvider?(),
            target: self,
            action: #selector(pickDisplayMode(_:))
        )
        menu.popUp(positioning: nil, at: NSPoint(x: modeButton.bounds.minX, y: modeButton.bounds.maxY + 4), in: modeButton)
    }

    @objc private func pickDisplayMode(_ sender: NSMenuItem) {
        guard let id = selectedNoteID, let selection = sender.representedObject as? StickyNoteModeMenu.Selection else { return }
        flushPendingEdits()
        onChangeDisplayMode?(id, selection.mode, selection.bundleID, selection.appName)
    }

    @objc private func toggleSelectedStick() {
        guard let id = selectedNoteID, let note = store.note(id: id) else { return }
        flushPendingEdits()
        if note.isPinnedToDesktop && store.allDesktopHidden {
            onToggleAllDesktopHidden?()
        } else {
            onTogglePinDesktop?(id, !note.isPinnedToDesktop)
        }
    }

    @objc private func toggleAllPressed() {
        flushPendingEdits()
        onToggleAllDesktopHidden?()
    }

    @objc private func toggleTodoPressed() {
        makeFirstResponder(editorText)
        editorText.toggleTodoOnCurrentLine()
    }

    @objc private func copySelected() {
        flushPendingEdits()
        guard let id = selectedNoteID, let note = store.note(id: id) else { return }
        let text = note.title.isEmpty ? note.content : (note.content.isEmpty ? note.title : "\(note.title)\n\n\(note.content)")
        onCopyText?(text)
    }

    @objc private func deleteSelected() {
        flushPendingEdits()
        guard let id = selectedNoteID, let note = store.note(id: id) else { return }
        let alert = NSAlert()
        alert.messageText = "删除便签「\(note.displayTitle)」？"
        alert.informativeText = "删除后无法恢复；如果只是暂时不想看到，点“收起”即可保留内容。"
        alert.addButton(withTitle: "删除"); alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: self) { [weak self] response in
            if response == .alertFirstButtonReturn {
                self?.onDeleteNote?(id)
            }
        }
    }
}

/// Orchestrates the persistent sticky note library, floating desktop cards, and hide/restore state.
@MainActor
final class StickyNotesManager {
    let store: StickyNotesStore
    private(set) var panels: [UUID: StickyNotePanel] = [:]
    private(set) var hubWindow: StickyNotesWindow?
    private(set) var activeExternalApp: StickyNoteAppTarget?
    private var screenObserver: NSObjectProtocol?
    private var appObserver: NSObjectProtocol?
    private var cascadeCursor = 0
    private let logger = Logger(subsystem: "com.local.screenclip", category: "StickyNotes")

    var onChange: (() -> Void)?
    var onNotify: ((String) -> Void)?
    var onCopyText: ((String) -> Void)?

    var desktopPinnedCount: Int { store.desktopPinnedNotes.count }
    var areDesktopNotesHidden: Bool { store.allDesktopHidden }

    init(directory: URL? = nil) {
        self.store = StickyNotesStore(directory: directory)
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           let bundleID = front.bundleIdentifier,
           bundleID != "com.apple.WindowManager" {
            activeExternalApp = StickyNoteAppTarget(bundleID: bundleID, name: front.localizedName ?? bundleID)
        }
        store.onChange = { [weak self] in
            self?.hubWindow?.refresh()
            self?.onChange?()
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reclampPanelsToVisibleScreens() }
        }
        appObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                  let bundleID = app.bundleIdentifier,
                  bundleID != "com.apple.WindowManager" else { return }
            let target = StickyNoteAppTarget(bundleID: bundleID, name: app.localizedName ?? bundleID)
            MainActor.assumeIsolated { self?.setActiveExternalApp(target) }
        }
    }

    deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let appObserver { NSWorkspace.shared.notificationCenter.removeObserver(appObserver) }
    }

    func setActiveExternalApp(_ target: StickyNoteAppTarget?, present: Bool = true) {
        guard activeExternalApp != target else { return }
        activeExternalApp = target
        syncBoundAppVisibility(present: present)
    }

    func shouldDisplayOnScreen(_ note: StickyNote) -> Bool {
        guard note.isPinnedToDesktop, !store.allDesktopHidden else { return false }
        if note.displayMode == .boundApp {
            guard let boundID = note.boundBundleID, !boundID.isEmpty else { return true }
            return activeExternalApp?.bundleID == boundID
        }
        return true
    }

    func restoreDesktopNotes(present: Bool = true) {
        guard !store.allDesktopHidden else { return }
        for note in store.desktopPinnedNotes {
            let showNow = present && shouldDisplayOnScreen(note)
            openDesktopPanel(for: note, present: showNow)
        }
    }

    func syncBoundAppVisibility(present: Bool = true) {
        guard !store.allDesktopHidden else { return }
        for note in store.desktopPinnedNotes where note.displayMode == .boundApp {
            if shouldDisplayOnScreen(note) {
                openDesktopPanel(for: note, present: present)
            } else if let panel = panels[note.id] {
                panel.flushPendingEdits()
                panel.orderOut(nil)
            }
        }
    }

    func toggleHub() {
        if let hub = hubWindow, hub.isVisible && hub.isKeyWindow {
            hub.flushPendingEdits()
            hub.orderOut(nil)
            return
        }
        showHub()
    }

    func showHub(select id: UUID? = nil, focusBody: Bool = false) {
        let hub = ensureHubWindow()
        hub.present(select: id, focusBody: focusBody)
    }

    /// Instantly creates and pops up a sticky card ready for direct typing without opening the library hub.
    @discardableResult
    func quickCreateStickyNote(color: StickyNoteColor = .butter, present: Bool = true) -> StickyNote {
        let targetApp = activeExternalApp.flatMap { $0.bundleID == "com.apple.finder" ? nil : $0 }
        let mode: StickyNoteDisplayMode = targetApp != nil ? .boundApp : .currentSpace
        let note = store.create(
            title: "",
            content: "",
            color: color,
            pinnedToDesktop: true,
            displayMode: mode,
            boundBundleID: targetApp?.bundleID,
            boundAppName: targetApp?.name
        )
        openDesktopPanel(for: note, present: false)
        if present {
            panels[note.id]?.focusBodyForQuickCapture()
        }
        onChange?()
        return note
    }

    @discardableResult
    func createAndStick(
        title: String = "",
        content: String = "",
        color: StickyNoteColor = .butter,
        displayMode: StickyNoteDisplayMode = .desktop,
        boundApp: StickyNoteAppTarget? = nil,
        present: Bool = true
    ) -> StickyNote {
        let note = store.create(
            title: title,
            content: content,
            color: color,
            pinnedToDesktop: true,
            displayMode: displayMode,
            boundBundleID: boundApp?.bundleID,
            boundAppName: boundApp?.name
        )
        if store.allDesktopHidden { store.setAllDesktopHidden(false) }
        openDesktopPanel(for: note, present: present && shouldDisplayOnScreen(note))
        return note
    }

    @discardableResult
    func createFromClipboard(text: String, suggestedTitle: String = "", openInHub: Bool = true) -> StickyNote {
        let note = store.create(title: suggestedTitle, content: text, color: .sky, pinnedToDesktop: false, displayMode: .desktop)
        if openInHub { showHub(select: note.id, focusBody: false) }
        return note
    }

    func updateDisplayMode(id: UUID, mode: StickyNoteDisplayMode, boundBundleID: String?, boundAppName: String?, present: Bool = true) {
        let resolvedBundleID = mode == .boundApp ? (boundBundleID ?? activeExternalApp?.bundleID) : nil
        let resolvedAppName = mode == .boundApp ? (boundAppName ?? activeExternalApp?.name) : nil
        store.updateWindowState(
            id: id,
            displayMode: mode,
            boundBundleID: .some(resolvedBundleID),
            boundAppName: .some(resolvedAppName)
        )
        guard let updated = store.note(id: id) else { return }
        if let panel = panels[id] {
            panel.apply(note: updated)
            if shouldDisplayOnScreen(updated) {
                if present { presentPanel(panel, for: updated) }
            } else {
                panel.orderOut(nil)
            }
        }
        switch mode {
        case .desktop:
            onNotify?("已设为「贴在桌面底层」（不挡软件）")
        case .currentSpace:
            onNotify?("已设为「仅当前桌面」显示")
        case .boundApp:
            if let name = resolvedAppName, !name.isEmpty {
                onNotify?("已设为「仅在 \(name) 显示」")
            } else {
                onNotify?("已设为「仅在指定应用显示」")
            }
        case .floatingAllSpaces:
            onNotify?("已设为「全局置顶」显示")
        }
        onChange?()
    }

    func setPinnedToDesktop(_ id: UUID, _ pinned: Bool, present: Bool = true) {
        let wasHidden = store.allDesktopHidden
        store.setPinnedToDesktop(id, pinned)
        if pinned {
            if wasHidden {
                restoreDesktopNotes(present: present)
            } else if let note = store.note(id: id) {
                openDesktopPanel(for: note, present: present && shouldDisplayOnScreen(note))
            }
        } else {
            closeDesktopPanel(id: id)
        }
        onChange?()
    }

    func toggleAllDesktopHidden(present: Bool = true) {
        guard desktopPinnedCount > 0 else {
            onNotify?("当前没有贴在桌面的便签")
            return
        }
        let nextHidden = !store.allDesktopHidden
        store.setAllDesktopHidden(nextHidden)
        if nextHidden {
            for panel in panels.values {
                panel.flushPendingEdits()
                panel.orderOut(nil)
            }
            onNotify?("已隐藏全部桌面便签")
        } else {
            restoreDesktopNotes(present: present)
            onNotify?("已恢复 \(desktopPinnedCount) 张桌面便签")
        }
        onChange?()
    }

    func deleteNote(_ id: UUID) {
        closeDesktopPanel(id: id)
        store.delete(id)
        onChange?()
    }

    func flush() {
        hubWindow?.flushPendingEdits()
        for panel in panels.values { panel.flushPendingEdits() }
    }

    func closeAllPanelsOnly() {
        flush()
        for panel in panels.values {
            panel.orderOut(nil)
            panel.close()
        }
        panels.removeAll()
        hubWindow?.orderOut(nil)
        hubWindow?.close()
    }

    private func ensureHubWindow() -> StickyNotesWindow {
        if let hubWindow { return hubWindow }
        let hub = StickyNotesWindow(store: store)
        hub.currentExternalAppProvider = { [weak self] in self?.activeExternalApp }
        hub.onTogglePinDesktop = { [weak self] id, pinned in
            self?.setPinnedToDesktop(id, pinned)
        }
        hub.onChangeDisplayMode = { [weak self] id, mode, bundleID, appName in
            self?.updateDisplayMode(id: id, mode: mode, boundBundleID: bundleID, boundAppName: appName)
        }
        hub.onToggleAllDesktopHidden = { [weak self] in
            self?.toggleAllDesktopHidden()
        }
        hub.onDeleteNote = { [weak self] id in
            self?.deleteNote(id)
        }
        hub.onNoteEdited = { [weak self] id in
            guard let self, let updated = self.store.note(id: id) else { return }
            self.panels[id]?.apply(note: updated)
        }
        hub.onCopyText = { [weak self] text in
            self?.copyText(text)
        }
        hubWindow = hub
        return hub
    }

    private func presentPanel(_ panel: StickyNotePanel, for note: StickyNote) {
        switch note.displayMode {
        case .desktop, .currentSpace:
            panel.orderFront(nil)
        case .boundApp, .floatingAllSpaces:
            panel.orderFrontRegardless()
        }
    }

    private func openDesktopPanel(for note: StickyNote, present: Bool) {
        if let existing = panels[note.id] {
            existing.apply(note: note)
            if present { presentPanel(existing, for: note) }
            return
        }
        let frame = initialFrame(for: note)
        let panel = StickyNotePanel(note: note, initialFrame: frame)
        panel.currentExternalAppProvider = { [weak self] in self?.activeExternalApp }
        panel.onEditContent = { [weak self] id, title, content in
            self?.store.updateContent(id: id, title: title, content: content)
        }
        panel.onChangeColor = { [weak self] id, color in
            self?.store.updateContent(id: id, color: color)
        }
        panel.onDisplayModeChanged = { [weak self] id, mode, bundleID, appName in
            self?.updateDisplayMode(id: id, mode: mode, boundBundleID: bundleID, boundAppName: appName)
        }
        panel.onWindowStateChanged = { [weak self] id, rect, opacity in
            self?.store.updateWindowState(id: id, frame: rect, opacity: opacity)
        }
        panel.onHideRequested = { [weak self] id in
            self?.setPinnedToDesktop(id, false)
        }
        panel.onHideAllRequested = { [weak self] in
            self?.toggleAllDesktopHidden()
        }
        panel.onOpenLibraryRequested = { [weak self] in
            self?.showHub(select: note.id)
        }
        panel.onDeleteRequested = { [weak self] id in
            guard let self, let target = self.store.note(id: id) else { return }
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "删除便签「\(target.displayTitle)」？"
            alert.informativeText = "删除后无法恢复；如仅需隐藏，请选择“收起到便签库”。"
            alert.addButton(withTitle: "删除"); alert.addButton(withTitle: "取消")
            if alert.runModal() == .alertFirstButtonReturn {
                self.deleteNote(id)
            }
        }
        panel.onCopyFullText = { [weak self] text in
            self?.copyText(text)
        }
        panels[note.id] = panel
        store.updateWindowState(id: note.id, frame: frame)
        if present { presentPanel(panel, for: note) }
        logger.notice("Sticky note pinned; mode: \(note.displayMode.rawValue, privacy: .public); active count: \(self.panels.count)")
    }

    private func closeDesktopPanel(id: UUID) {
        guard let panel = panels.removeValue(forKey: id) else { return }
        panel.flushPendingEdits()
        panel.orderOut(nil)
        panel.close()
    }

    private func initialFrame(for note: StickyNote) -> CGRect {
        let screens = NSScreen.screens.map(\.visibleFrame)
        let primary = NSScreen.main?.visibleFrame ?? screens.first ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        if let saved = note.frame?.cgRect, saved.width >= 200, saved.height >= 140 {
            return PinnedImageLayout.clampPartiallyVisible(saved, in: screens.isEmpty ? [primary] : screens)
        }
        let size = CGSize(width: 268, height: 256)
        let step = CGFloat(cascadeCursor % 6) * 26
        cascadeCursor += 1
        let x = primary.maxX - size.width - 32 - step
        let y = primary.maxY - size.height - 44 - step
        let candidate = CGRect(x: x, y: y, width: size.width, height: size.height)
        return PinnedImageLayout.clampPartiallyVisible(candidate, in: screens.isEmpty ? [primary] : screens)
    }

    private func reclampPanelsToVisibleScreens() {
        let frames = NSScreen.screens.map(\.visibleFrame)
        guard !frames.isEmpty else { return }
        for (id, panel) in panels {
            let clamped = PinnedImageLayout.clampPartiallyVisible(panel.frame, in: frames)
            if clamped.origin != panel.frame.origin {
                panel.setFrameOrigin(clamped.origin)
                store.updateWindowState(id: id, frame: clamped)
            }
        }
    }

    private func copyText(_ text: String) {
        let board = NSPasteboard.general
        board.clearContents()
        if board.setString(text, forType: .string) {
            onCopyText?(text)
            onNotify?("已复制便签内容")
        }
    }
}
