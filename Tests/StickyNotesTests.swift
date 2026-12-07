import AppKit
import Foundation

@main
struct StickyNotesTests {
    @MainActor static func main() {
        var failures = 0
        func check(_ condition: @autoclosure () -> Bool, _ name: String) {
            if condition() { print("PASS \(name)") } else { failures += 1; print("FAIL \(name)") }
        }

        // 1. Todo checklist parser & editor helpers
        let toggled = StickyNoteTodo.toggleTodoFormat(in: "梳理架构方案", cursor: 3)
        check(toggled.text == "- [ ] 梳理架构方案", "toggleTodoFormat turns plain text into unchecked checklist item")
        let toggledOff = StickyNoteTodo.toggleTodoFormat(in: toggled.text, cursor: toggled.cursor)
        check(toggledOff.text == "梳理架构方案", "toggleTodoFormat removes prefix on second toggle")

        let checked = StickyNoteTodo.toggleChecked(in: "- [ ] 完成构建", cursor: 8)
        check(checked.text == "- [x] 完成构建", "toggleChecked marks unchecked todo as completed")
        let unchecked = StickyNoteTodo.toggleChecked(in: checked.text, cursor: checked.cursor)
        check(unchecked.text == "- [ ] 完成构建", "toggleChecked toggles completed todo back to unchecked")

        let continued = StickyNoteTodo.handleReturn(in: "- [ ] 第一项", cursor: ("- [ ] 第一项" as NSString).length)
        check(continued?.text == "- [ ] 第一项\n- [ ] ", "handleReturn auto-continues checklist on non-empty todo")

        let exited = StickyNoteTodo.handleReturn(in: "- [ ] 第一项\n- [ ] ", cursor: ("- [ ] 第一项\n- [ ] " as NSString).length)
        check(exited?.text == "- [ ] 第一项\n", "handleReturn exits checklist mode on empty todo line")

        let stats = StickyNoteTodo.stats(in: "备注\n- [x] 已完成\n- [ ] 待处理\n- [X] 另一项")
        check(stats.completed == 2 && stats.total == 3, "todo stats count completed and total items accurately")

        // 2. Store persistence, permissions, filtering & isolation
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("screenclip-sticky-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let notesDir = tempRoot.appendingPathComponent("StickyNotes", isDirectory: true)
        let store = StickyNotesStore(directory: notesDir)

        let n1 = store.create(title: "AI 搜索项目灵感", content: "- [x] 整理竞品列表\n- [ ] 验证首页转化率\n核心卖点要一句话说清", color: .butter, pinnedToDesktop: true)
        let n2 = store.create(title: "本周发布清单", content: "- [ ] 本地构建验证\n- [ ] 更新 README\n别忘了检查签名", color: .sky, pinnedToDesktop: true)
        let n3 = store.create(title: "读书摘录", content: "工具应当安静地待在手边，需要时立刻出现。", color: .mint, pinnedToDesktop: false)
        check(store.notes.count == 3 && store.desktopPinnedNotes.count == 2, "store creates notes and tracks desktop pinned subset")

        store.appendText("补充：支持一键隐藏全部桌面便签", to: n1.id)
        check(store.note(id: n1.id)?.content.contains("补充：支持一键隐藏全部桌面便签") == true, "appendText appends cleanly onto existing project note")

        let dirPerms = (try? FileManager.default.attributesOfItem(atPath: notesDir.path)[.posixPermissions] as? NSNumber)?.intValue
        let filePerms = (try? FileManager.default.attributesOfItem(atPath: notesDir.appendingPathComponent("notes.json").path)[.posixPermissions] as? NSNumber)?.intValue
        check(dirPerms == 0o700 && filePerms == 0o600, "sticky notes directory and file enforce private 0700/0600 permissions")

        check(store.matching("转化率", filter: 0, color: nil).map(\.id) == [n1.id], "search finds notes by body text")
        check(store.matching("", filter: 1, color: nil).count == 2, "filter=1 returns only desktop-pinned notes")
        check(store.matching("", filter: 2, color: nil).map(\.id) == [n3.id], "filter=2 returns only library-hidden notes")
        check(store.matching("", filter: 0, color: .sky).map(\.id) == [n2.id], "color filter isolates matching domain color")

        // Reload from disk
        let reloaded = StickyNotesStore(directory: notesDir)
        check(reloaded.notes.count == 3 && reloaded.note(id: n1.id)?.title == "AI 搜索项目灵感", "sticky notes persist cleanly across reloads")

        // Isolation from ClipboardHistoryStore
        let clipDir = tempRoot.appendingPathComponent("ClipboardHistory", isDirectory: true)
        let clipKey = Data(repeating: 7, count: 32)
        if let clipStore = try? ClipboardHistoryStore(directory: clipDir, encryptionKey: clipKey) {
            try? clipStore.clear(includingPinned: true)
            let afterClipClear = StickyNotesStore(directory: notesDir)
            check(afterClipClear.notes.count == 3, "clearing clipboard history never touches sticky notes")
        } else {
            check(false, "clipboard store initialization for isolation check")
        }

        // 3. Manager lifecycle: multi-pin, hide single keeps content, hide/restore all, launch restore, clipboard handoff
        _ = NSApplication.shared
        let manager = StickyNotesManager(directory: notesDir)
        manager.restoreDesktopNotes(present: false)
        check(manager.panels.count == 2 && manager.desktopPinnedCount == 2, "restoreDesktopNotes opens panels for all pinned notes")

        if let panel = manager.panels[n1.id] {
            check(panel.canBecomeKey && !panel.canBecomeMain, "StickyNotePanel accepts key input without stealing main app window")
            let textViews = descendants(panel.contentView!).compactMap { $0 as? StickyNoteTextView }
            check(textViews.first?.needsPanelToBecomeKey == true, "StickyNoteTextView enables direct typing inside nonactivating panel")
        } else {
            check(false, "desktop panel created for first pinned note")
        }

        // Save custom frame on n2 before hiding all
        let customFrame = CGRect(x: 320, y: 240, width: 300, height: 280)
        manager.store.updateWindowState(id: n2.id, frame: customFrame, displayMode: .currentSpace, opacity: 0.85)
        if let p1 = manager.panels[n1.id] {
            let expectedDesktopLevel = Int(CGWindowLevelForKey(.desktopIconWindow)) + 1
            check(p1.level.rawValue == expectedDesktopLevel && !p1.isFloatingPanel && p1.collectionBehavior == [.stationary, .ignoresCycle],
                  "desktop mode stays behind normal windows and anchored to its Space")
        }

        // App-bound mode & quickCreateStickyNote
        let antigravity = StickyNoteAppTarget(bundleID: "com.google.antigravity", name: "Antigravity")
        let chatgpt = StickyNoteAppTarget(bundleID: "com.openai.chat", name: "ChatGPT")
        manager.setActiveExternalApp(antigravity, present: false)
        let quickAppNote = manager.quickCreateStickyNote(present: false)
        check(quickAppNote.displayMode == .boundApp && quickAppNote.boundBundleID == antigravity.bundleID && quickAppNote.modeBadgeTitle == "仅 Antigravity",
              "quickCreateStickyNote inside an app binds the new card to that app only")
        check(manager.shouldDisplayOnScreen(quickAppNote), "bound note is visible while bound app is active")
        manager.setActiveExternalApp(chatgpt, present: false)
        check(!manager.shouldDisplayOnScreen(quickAppNote), "bound note auto-hides when switching to another app")
        manager.setActiveExternalApp(antigravity, present: false)
        check(manager.shouldDisplayOnScreen(quickAppNote), "bound note reappears when returning to bound app")

        let finder = StickyNoteAppTarget(bundleID: "com.apple.finder", name: "访达")
        manager.setActiveExternalApp(finder, present: false)
        let quickDesktopNote = manager.quickCreateStickyNote(present: false)
        check(quickDesktopNote.displayMode == .currentSpace && quickDesktopNote.boundBundleID == nil,
              "quickCreateStickyNote on Finder/Desktop uses currentSpace mode")

        // Clean up quick notes so the rest of hide/restore assertions keep exact counts
        manager.deleteNote(quickAppNote.id)
        manager.deleteNote(quickDesktopNote.id)

        // Hide n1 back to library: panel closes, content stays intact
        manager.setPinnedToDesktop(n1.id, false, present: false)
        check(manager.panels[n1.id] == nil && manager.store.note(id: n1.id)?.content.contains("验证首页转化率") == true,
              "hiding a desktop card returns it to the library without losing content")

        // Global hide all remembers n2, then restores n2 with its saved frame
        manager.toggleAllDesktopHidden(present: false)
        check(manager.areDesktopNotesHidden && manager.desktopPinnedCount == 1, "toggleAllDesktopHidden hides desktop notes while remembering pinned state")

        let hiddenLaunch = StickyNotesManager(directory: notesDir)
        hiddenLaunch.restoreDesktopNotes(present: false)
        check(hiddenLaunch.panels.isEmpty, "app launch respects persisted allDesktopHidden=true")

        manager.toggleAllDesktopHidden(present: false)
        check(!manager.areDesktopNotesHidden && manager.panels[n2.id] != nil && manager.panels[n1.id] == nil,
              "toggling hide-all off restores only previously pinned notes")
        check(manager.store.note(id: n2.id)?.frame?.cgRect.size == customFrame.size,
              "restored note preserves saved custom frame size")

        // Clipboard -> Sticky Note handoff
        let clipped = manager.createFromClipboard(text: "https://example.com/roadmap\n- [ ] 回顾季度目标", suggestedTitle: "季度链接", openInHub: false)
        check(manager.store.note(id: clipped.id)?.title == "季度链接" && manager.store.note(id: clipped.id)?.content.contains("回顾季度目标") == true,
              "createFromClipboard saves full clipboard text into sticky note library")

        // Explicit deletion removes panel and store record
        manager.deleteNote(n2.id)
        check(manager.panels[n2.id] == nil && manager.store.note(id: n2.id) == nil, "deleteNote permanently removes panel and record")

        // Toggling hide-all when 0 notes are pinned notifies without opening hubWindow
        var lastNotice: String?
        manager.onNotify = { lastNotice = $0 }
        manager.toggleAllDesktopHidden(present: false)
        check(lastNotice == "当前没有贴在桌面的便签" && manager.hubWindow == nil,
              "toggleAllDesktopHidden with no pinned notes notifies instead of opening library hub")

        // 4. Visual preview & layout sanity check (Light & Dark)
        let previewDir = URL(fileURLWithPath: ".build/previews", isDirectory: true)
        try? FileManager.default.createDirectory(at: previewDir, withIntermediateDirectories: true)

        let previewStoreDir = tempRoot.appendingPathComponent("PreviewNotes", isDirectory: true)
        let previewStore = StickyNotesStore(directory: previewStoreDir)
        let sample1 = previewStore.create(
            title: "ScreenClip 迭代想法",
            content: "- [x] 便签独立存储与 6 色卡片\n- [x] 支持轻量待办复选框\n- [ ] 实测一键全部隐藏与恢复\n\n随手记：桌面便签关掉只收起，绝不误删。",
            color: .butter,
            pinnedToDesktop: true
        )
        _ = previewStore.create(
            title: "本周发布检查",
            content: "- [ ] 跑完 38 套自动化测试\n- [ ] 检查浅色/深色对比度\n- [ ] 本地体验后再推 GitHub",
            color: .sky,
            pinnedToDesktop: true
        )
        _ = previewStore.create(
            title: "文章结构草稿",
            content: "1. 为什么菜单栏小工具要保持克制\n2. 灵感记录最怕切出当前窗口\n3. 随时贴在桌边，不用就一键收起",
            color: .mint,
            pinnedToDesktop: false
        )

        let hub = StickyNotesWindow(store: previewStore)
        let card = StickyNotePanel(note: sample1, initialFrame: CGRect(x: 0, y: 0, width: 276, height: 264))
        for (suffix, appearanceName) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            let appearance = NSAppearance(named: appearanceName)
            hub.appearance = appearance
            hub.refresh()
            hub.contentView?.layoutSubtreeIfNeeded()
            check(unclippedVisibleControls(in: hub.contentView!), "StickyNotesWindow controls fit inside bounds (\(suffix))")
            saveSnapshot(hub.contentView!, to: previewDir.appendingPathComponent("sticky-hub-\(suffix).png"))

            card.appearance = appearance
            card.apply(note: sample1)
            card.contentView?.layoutSubtreeIfNeeded()
            check(unclippedVisibleControls(in: card.contentView!), "StickyNotePanel controls fit inside bounds (\(suffix))")
            saveSnapshot(card.contentView!, to: previewDir.appendingPathComponent("sticky-card-\(suffix).png"))
        }
        hub.close()
        card.close()
        manager.closeAllPanelsOnly()

        if failures > 0 {
            print("\(failures) sticky notes checks failed")
            exit(1)
        }
        print("All sticky notes checks passed")
    }

    @MainActor private static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    @MainActor private static func unclippedVisibleControls(in root: NSView) -> Bool {
        for view in descendants(root) where !view.isHidden && (view is NSButton || view is NSTextField) {
            if view.bounds.width <= 0 || view.bounds.height <= 0 { continue }
            let rect = view.convert(view.bounds, to: root)
            if rect.minX < -1 || rect.minY < -1 || rect.maxX > root.bounds.maxX + 1 || rect.maxY > root.bounds.maxY + 1 {
                print("CLIPPED \(type(of: view)) rect=\(rect) root=\(root.bounds)")
                return false
            }
        }
        return true
    }

    @MainActor private static func saveSnapshot(_ view: NSView, to url: URL) {
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: url)
    }
}
