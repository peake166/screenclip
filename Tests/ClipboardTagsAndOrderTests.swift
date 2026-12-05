import AppKit

@main struct ClipboardTagsAndOrderTests {
    @MainActor static func main() async throws {
        _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("screenclip-tags-order-" + UUID().uuidString)
        let board = NSPasteboard.withUniqueName()
        let suite = "com.local.screenclip.tags-order." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: folder)
            defaults.removePersistentDomain(forName: suite)
        }
        var failures = 0
        func check(_ value: Bool, _ label: String) {
            print("\(value ? "PASS" : "FAIL") \(label)")
            if !value { failures += 1 }
        }
        func snapshot(_ text: String) -> ClipboardSnapshot {
            ClipboardSnapshot(items: [[.init(type: "public.utf8-plain-text", data: Data(text.utf8))]])
        }
        let key = Data(repeating: 0x5A, count: 32)
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        // 1. Legacy v1.10.0 encrypted manifest compatibility (without note/tags/pinOrder/tagColors).
        let legacyDir = folder.appendingPathComponent("legacy-v110")
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        let legacyID = UUID()
        let legacySnap = snapshot("请使用【并行子 Agent (Sub-agents)】模式进行头脑风暴")
        let enc = try ClipboardHistoryEncryption(keyData: key)
        let payloadData = try PropertyListEncoder().encode(legacySnap)
        try enc.seal(payloadData, context: legacyID.uuidString)
            .write(to: legacyDir.appendingPathComponent(legacyID.uuidString + ".clip"))
        struct LegacyEntry: Codable {
            let id: UUID, fingerprint: String, text: String, hasImage: Bool, byteCount: Int
            let applicationName: String, applicationID: String, copiedAt: Date, pinned: Bool
        }
        struct LegacyManifest: Codable { let version: Int; let entries: [LegacyEntry] }
        let legacyManifest = LegacyManifest(version: 2, entries: [
            LegacyEntry(id: legacyID, fingerprint: legacySnap.fingerprint, text: legacySnap.text,
                        hasImage: false, byteCount: legacySnap.byteCount, applicationName: "Google Chrome",
                        applicationID: "com.google.Chrome", copiedAt: now, pinned: true)
        ])
        try enc.seal(JSONEncoder().encode(legacyManifest), context: "manifest-v2")
            .write(to: legacyDir.appendingPathComponent("history.enc"))
        let upgraded = try ClipboardHistoryStore(directory: legacyDir, encryptionKey: key)
        check(upgraded.entries.count == 1 && upgraded.entries[0].id == legacyID && upgraded.entries[0].pinned
              && upgraded.entries[0].tags.isEmpty && upgraded.entries[0].note == nil && upgraded.entries[0].pinOrder == nil,
              "v1.10.0 encrypted manifest upgrades losslessly without tags/note/pinOrder")

        // 2. Store-level tags, auto-pin, custom note, and pinned priority ordering.
        let storeDir = folder.appendingPathComponent("store")
        let store = try ClipboardHistoryStore(directory: storeDir, encryptionKey: key)
        let idA = try store.insert(snapshot("请使用【并行子 Agent (Sub-agents)】模式：方案头脑风暴"), applicationName: "Google Chrome", applicationID: "com.google.Chrome", now: now)!
        let idB = try store.insert(snapshot("请使用【并行子 Agent (Sub-agents)】模式：代码安全评审"), applicationName: "Google Chrome", applicationID: "com.google.Chrome", now: now.addingTimeInterval(10))!
        let idC = try store.insert(snapshot("git status && git diff --stat"), applicationName: "Terminal", applicationID: "com.apple.Terminal", now: now.addingTimeInterval(20))!

        try store.addTag("Prompt", color: .indigo, to: idA)
        try store.addTag("prompt", color: .blue, to: idB) // case-insensitive canonical reuse
        try store.addTag("头脑风暴", color: .teal, to: idA)
        try store.addTag("开发", color: .green, to: idC)
        check(store.entries.allSatisfy(\.pinned), "adding a tag automatically pins ordinary entries")
        check(store.entries.first(where: { $0.id == idB })?.tags == ["Prompt"], "duplicate tag casing reuses canonical tag name")
        check(store.entries.first(where: { $0.id == idA })?.tags == ["Prompt", "头脑风暴"], "an entry supports multiple ordered tags")

        try store.setNote("并行头脑风暴模板", for: idA)
        try store.setNote("代码评审 Prompt", for: idB)
        check(store.entries.first(where: { $0.id == idA })?.title == "并行头脑风暴模板", "custom note overrides display title")
        check(try store.read(idA).text == "请使用【并行子 Agent (Sub-agents)】模式：方案头脑风暴",
              "custom note never alters the stored original clipboard payload")
        check(store.matching("头脑风暴模板").map(\.id) == [idA], "search matches custom note")
        check(Set(store.matching("Prompt").map(\.id)) == Set([idA, idB]), "search matches tag names")

        // Verify expiry keeps tagged/auto-pinned items permanently.
        store.retentionDays = 7
        try store.prune(now: now.addingTimeInterval(60 * 86400))
        check(store.entries.count == 3, "tagged entries survive expiry pruning because they are auto-pinned")

        // Pinned priority ordering.
        // Currently C was pinned last (top), then B, then A -> order is [C, B, A].
        check(store.matching("").map(\.id) == [idC, idB, idA], "newly pinned items start at the top of pinned list")
        try store.movePinnedToTop(idA)
        check(store.matching("").map(\.id) == [idA, idC, idB], "movePinnedToTop moves pinned entry to highest priority")
        try store.movePinned(idB, delta: -1)
        check(store.matching("").map(\.id) == [idA, idB, idC], "movePinned up shifts pinned priority by one slot")
        try store.reorderPinned(idC, before: idA)
        check(store.matching("").map(\.id) == [idC, idA, idB], "reorderPinned before places dragged entry at target slot")
        try store.reorderPinned(idC, after: idB)
        check(store.matching("").map(\.id) == [idA, idB, idC], "reorderPinned after places dragged entry at bottom of pinned group")

        // Re-copying an existing pinned item must preserve note, tags, AND manual pinOrder.
        _ = try store.insert(snapshot("git status && git diff --stat"), applicationName: "Terminal", applicationID: "com.apple.Terminal", now: now.addingTimeInterval(300))
        check(store.matching("").map(\.id) == [idA, idB, idC], "re-copying a pinned entry preserves custom priority order")
        check(store.entries.first(where: { $0.id == idA })?.note == "并行头脑风暴模板", "re-copying preserves notes and tags")

        // Tag rename, color change, and deletion.
        try store.setTagColor(.amber, for: "Prompt")
        try store.renameTag(from: "Prompt", to: "AI 提示词")
        check(store.entries.first(where: { $0.id == idA })?.tags == ["AI 提示词", "头脑风暴"], "renaming tag updates every entry")
        check(store.tagColors["AI 提示词"] == .amber, "renaming tag preserves its custom color")

        let reloaded = try ClipboardHistoryStore(directory: storeDir, encryptionKey: key)
        check(reloaded.matching("").map(\.id) == [idA, idB, idC]
              && reloaded.entries.first(where: { $0.id == idA })?.note == "并行头脑风暴模板"
              && reloaded.tagColors["AI 提示词"] == .amber,
              "tags, colors, custom notes, and pin priority persist across restart")

        try reloaded.deleteTag("头脑风暴")
        check(reloaded.entries.count == 3 && reloaded.entries.first(where: { $0.id == idA })?.tags == ["AI 提示词"],
              "deleting a tag unbinds it without deleting any clipboard entries")

        // Verify 4 KB search index cap preserves complete original payload and prevents manifest bloat.
        let longPayload = String(repeating: "A", count: 9_000) + "TAIL_MARKER"
        let longID = try reloaded.insert(snapshot(longPayload), applicationName: "Editor", applicationID: "test.editor", now: now.addingTimeInterval(400))!
        let fullLongText = try reloaded.read(longID).text
        check((reloaded.entries.first(where: { $0.id == longID })?.text.utf8.count ?? 99_999) <= ClipboardHistoryStore.maxSearchIndexBytes
              && fullLongText == longPayload,
              "search index is capped at 4 KB while full payload remains lossless")
        try reloaded.remove(longID)
        try reloaded.touch(longID)
        check(!reloaded.entries.contains(where: { $0.id == longID }), "touch on a deleted entry never resurrects a zombie record")

        // 3. UI workflow, tag filtering, keyboard reorder, and light/dark visual rendering.
        let uiDir = folder.appendingPathComponent("ui")
        let history = ClipboardHistory(board: board, defaults: defaults, directory: uiDir,
            encryptionKey: key, source: { ("Google Chrome", "com.google.Chrome") })
        await history.flush()
        history.setRecording(true); await history.flush()

        board.clearContents(); board.setString("请使用【并行子 Agent (Sub-agents)】模式，对当前讨论的问题进行深度头脑风暴，寻找更优解决方案。", forType: .string)
        history.poll(); await history.flush()
        let p1 = history.entries[0].id

        board.clearContents(); board.setString("请使用【并行子 Agent (Sub-agents)】模式，从安全性、性能与边界条件逐项评审这份 PR 变更。", forType: .string)
        history.poll(); await history.flush()
        let p2 = history.entries.first(where: { $0.id != p1 })!.id

        let sampleImg = NSImage(size: NSSize(width: 240, height: 140))
        sampleImg.lockFocus()
        NSColor(srgbRed: 0.14, green: 0.44, blue: 0.92, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: 240, height: 140).fill()
        NSColor.white.setFill()
        NSRect(x: 36, y: 36, width: 168, height: 68).fill()
        sampleImg.unlockFocus()
        let png = NSBitmapImageRep(data: sampleImg.tiffRepresentation!)!.representation(using: .png, properties: [:])!
        board.clearContents(); board.setData(png, forType: .png)
        history.poll(); await history.flush()
        let imgID = history.entries.first(where: { $0.hasImage })!.id

        board.clearContents(); board.setString("普通最近复制的临时链接 https://github.com/peake166/screenclip", forType: .string)
        history.poll(); await history.flush()

        history.addTag("Prompt", color: .indigo, to: p1)
        history.addTag("头脑风暴", color: .teal, to: p1)
        history.setNote("并行头脑风暴模板", for: p1)
        history.addTag("Prompt", color: .indigo, to: p2)
        history.setNote("代码安全评审模板", for: p2)
        history.addTag("参考图", color: .amber, to: imgID)
        history.setNote("产线进度参考图", for: imgID)
        await history.flush()
        history.movePinnedToTop(p1); await history.flush()

        let window = ClipboardHistoryWindow(history: history)
        defer { window.close() }
        window.refresh()
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let table = all(window.contentView!).compactMap { $0 as? NSTableView }.first!
        let search = all(window.contentView!).compactMap { $0 as? NSSearchField }.first!
        func entryRows() -> [Int] { (0..<table.numberOfRows).filter { window.tableView(table, shouldSelectRow: $0) } }
        func rowTitle(_ row: Int) -> String? {
            guard let cell = window.tableView(table, viewFor: table.tableColumns[0], row: row) else { return nil }
            return all(cell).compactMap { $0 as? NSTextField }.first?.stringValue
        }

        // Tag filtering.
        window.toggleTagFilter("Prompt")
        check(entryRows().count == 2, "tag filter shows only entries with the selected tag")
        window.toggleTagFilter("Prompt")
        check(entryRows().count == 4, "clicking the active tag again clears tag filter")

        // Keyboard reorder (Option+Command+Down on top pinned item p1).
        table.selectRowIndexes(IndexSet(integer: entryRows()[0]), byExtendingSelection: false)
        let beforeFirst = rowTitle(entryRows()[0])
        let moveDown = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 125)!
        check(window.performKeyEquivalent(with: moveDown), "Option Command Down handles pinned priority reorder")
        await history.flush(); window.refresh()
        let afterFirst = rowTitle(entryRows()[0])
        check(beforeFirst == "并行头脑风暴模板" && afterFirst != beforeFirst,
              "Option Command Down demotes the top pinned item by one priority slot")

        // Move it back up so p1 is top & selected for preview render check.
        let moveUp = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 126)!
        _ = window.performKeyEquivalent(with: moveUp); await history.flush(); window.refresh()
        check(rowTitle(entryRows()[0]) == "并行头脑风暴模板", "Option Command Up restores pinned item priority")

        // Copying an item with custom note must write the original full text, NOT the note.
        var pasted = false
        window.onAction = { _ in pasted = true }
        let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
        _ = window.performKeyEquivalent(with: enter)
        await history.flush()
        check(pasted && board.string(forType: .string)?.contains("深度头脑风暴") == true && board.string(forType: .string) != "并行头脑风暴模板",
              "copying a noted item outputs the original full content, never the alias note")

        // Search by custom note and tag.
        search.stringValue = "产线进度"; window.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        await window.waitForSearch()
        check(entryRows().count == 1 && rowTitle(entryRows()[0]) == "产线进度参考图",
              "search field finds entries by custom note")
        search.stringValue = ""; window.refresh()
        table.selectRowIndexes(IndexSet(integer: entryRows()[0]), byExtendingSelection: false)
        window.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        await history.flush()

        // Bounds & visual render in both light and dark modes.
        let previews = URL(fileURLWithPath: ".build/previews")
        try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)
        for dark in [false, true] {
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
            window.appearance = appearance; window.contentView!.appearance = appearance
            window.contentView!.layoutSubtreeIfNeeded()
            let bounds = window.contentView!.bounds
            for control in all(window.contentView!).compactMap({ $0 as? NSButton }) where !control.isHiddenOrHasHiddenAncestor {
                let rect = control.convert(control.bounds, to: window.contentView!)
                check(control.bounds.width > 5 && control.bounds.height > 5 && bounds.insetBy(dx: -1, dy: -1).contains(rect),
                      "tagged picker control stays unclipped in \(dark ? "dark" : "light"): \(control.accessibilityLabel() ?? control.title)")
            }
            if let bitmap = window.contentView!.bitmapImageRepForCachingDisplay(in: window.contentView!.bounds) {
                func invalidate(_ view: NSView) { view.needsDisplay = true; view.subviews.forEach(invalidate) }
                for _ in 0..<8 {
                    invalidate(window.contentView!)
                    appearance.performAsCurrentDrawingAppearance { window.contentView!.cacheDisplay(in: window.contentView!.bounds, to: bitmap) }
                }
                try bitmap.representation(using: .png, properties: [:])!
                    .write(to: previews.appendingPathComponent("clipboard-tags-\(dark ? "dark" : "light").png"))
            }
        }

        if failures > 0 { print("\(failures) tag & order checks failed"); exit(1) }
        print("All clipboard tag, note, and pinned priority checks passed")
    }
}
