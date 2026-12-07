import CoreGraphics
import Foundation

enum StickyNoteColor: String, Codable, Equatable, CaseIterable {
    case butter, sky, mint, lavender, blush, graphite

    var displayName: String {
        switch self {
        case .butter: return "暖黄"
        case .sky: return "晴蓝"
        case .mint: return "薄荷"
        case .lavender: return "淡紫"
        case .blush: return "柔粉"
        case .graphite: return "雅灰"
        }
    }
}

struct StickyNoteFrame: Codable, Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    init(_ rect: CGRect) {
        self.x = Double(rect.origin.x)
        self.y = Double(rect.origin.y)
        self.width = Double(rect.size.width)
        self.height = Double(rect.size.height)
    }

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

enum StickyNoteDisplayMode: String, Codable, Equatable, CaseIterable {
    case desktop
    case currentSpace
    case boundApp
    case floatingAllSpaces

    var shortLabel: String {
        switch self {
        case .desktop: return "桌面底层"
        case .currentSpace: return "仅当前桌面"
        case .boundApp: return "仅指定应用"
        case .floatingAllSpaces: return "全局置顶"
        }
    }

    var menuTitle: String {
        switch self {
        case .desktop: return "贴在桌面底层（不挡软件 · 当前桌面）"
        case .currentSpace: return "仅当前桌面（普通窗口）"
        case .boundApp: return "仅在当前应用显示（支持全屏）"
        case .floatingAllSpaces: return "全局置顶（跨所有桌面）"
        }
    }

    var symbolName: String {
        switch self {
        case .desktop: return "desktopcomputer"
        case .currentSpace: return "macwindow"
        case .boundApp: return "app.badge"
        case .floatingAllSpaces: return "pin.fill"
        }
    }
}

struct StickyNoteAppTarget: Equatable {
    let bundleID: String
    let name: String
}

struct StickyNote: Codable, Equatable, Identifiable {
    let id: UUID
    var title: String
    var content: String
    var color: StickyNoteColor
    var isPinnedToDesktop: Bool
    var displayMode: StickyNoteDisplayMode
    var boundBundleID: String?
    var boundAppName: String?
    var opacity: Double
    var frame: StickyNoteFrame?
    let createdAt: Date
    var updatedAt: Date

    private enum CodingKeys: String, CodingKey {
        case id, title, content, color, isPinnedToDesktop
        case displayMode, boundBundleID, boundAppName
        case floatsOnTop, sticksToAllSpaces
        case opacity, frame, createdAt, updatedAt
    }

    init(
        id: UUID = UUID(),
        title: String = "",
        content: String = "",
        color: StickyNoteColor = .butter,
        isPinnedToDesktop: Bool = false,
        displayMode: StickyNoteDisplayMode = .desktop,
        boundBundleID: String? = nil,
        boundAppName: String? = nil,
        opacity: Double = 1.0,
        frame: StickyNoteFrame? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = StickyNotesStore.normalizeTitle(title)
        self.content = StickyNotesStore.normalizeContent(content)
        self.color = color
        self.isPinnedToDesktop = isPinnedToDesktop
        self.displayMode = displayMode
        self.boundBundleID = boundBundleID
        self.boundAppName = boundAppName
        self.opacity = StickyNotesStore.clampedOpacity(opacity)
        self.frame = frame
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = StickyNotesStore.normalizeTitle(try c.decodeIfPresent(String.self, forKey: .title) ?? "")
        content = StickyNotesStore.normalizeContent(try c.decodeIfPresent(String.self, forKey: .content) ?? "")
        color = try c.decodeIfPresent(StickyNoteColor.self, forKey: .color) ?? .butter
        isPinnedToDesktop = try c.decodeIfPresent(Bool.self, forKey: .isPinnedToDesktop) ?? false
        if let decodedMode = try c.decodeIfPresent(StickyNoteDisplayMode.self, forKey: .displayMode) {
            displayMode = decodedMode
        } else {
            let legacyFloat = try c.decodeIfPresent(Bool.self, forKey: .floatsOnTop) ?? false
            let legacyAllSpaces = try c.decodeIfPresent(Bool.self, forKey: .sticksToAllSpaces) ?? false
            if legacyFloat && legacyAllSpaces {
                displayMode = .floatingAllSpaces
            } else if !legacyFloat {
                displayMode = .currentSpace
            } else {
                displayMode = .desktop
            }
        }
        boundBundleID = try c.decodeIfPresent(String.self, forKey: .boundBundleID)
        boundAppName = try c.decodeIfPresent(String.self, forKey: .boundAppName)
        opacity = StickyNotesStore.clampedOpacity(try c.decodeIfPresent(Double.self, forKey: .opacity) ?? 1.0)
        frame = try c.decodeIfPresent(StickyNoteFrame.self, forKey: .frame)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(content, forKey: .content)
        try c.encode(color, forKey: .color)
        try c.encode(isPinnedToDesktop, forKey: .isPinnedToDesktop)
        try c.encode(displayMode, forKey: .displayMode)
        try c.encodeIfPresent(boundBundleID, forKey: .boundBundleID)
        try c.encodeIfPresent(boundAppName, forKey: .boundAppName)
        try c.encode(opacity, forKey: .opacity)
        try c.encodeIfPresent(frame, forKey: .frame)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
    }

    var modeBadgeTitle: String {
        if displayMode == .boundApp, let name = boundAppName, !name.isEmpty {
            return "仅 \(name)"
        }
        return displayMode.shortLabel
    }

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        for line in content.split(separator: "\n", omittingEmptySubsequences: true) {
            let clean = StickyNoteTodo.strippingPrefix(String(line)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { return String(clean.prefix(40)) }
        }
        return "未命名便签"
    }

    var snippet: String {
        let lines = content.split(separator: "\n", omittingEmptySubsequences: true)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if lines.isEmpty { return "空白便签，点击开始记录…" }
        let titleClean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if titleClean.isEmpty, lines.count > 1 {
            return String(lines[1].prefix(80))
        }
        return String(lines[0].prefix(80))
    }

    func matches(_ query: String) -> Bool {
        if query.isEmpty { return true }
        return title.localizedStandardContains(query) || content.localizedStandardContains(query)
    }
}

/// Pure helpers for lightweight plain-text todo lines (`- [ ] ` / `- [x] `).
enum StickyNoteTodo {
    static let uncheckedPrefix = "- [ ] "
    static let checkedPrefix = "- [x] "

    enum LineKind: Equatable {
        case plain
        case unchecked(prefixLength: Int)
        case checked(prefixLength: Int)
    }

    static func classify(_ line: String) -> LineKind {
        var indent = 0
        for ch in line {
            if ch == " " || ch == "\t" { indent += ch.utf16.count }
            else { break }
        }
        let body = String(line.utf16.dropFirst(indent)) ?? ""
        if body.hasPrefix("- [ ] ") || body.hasPrefix("* [ ] ") {
            return .unchecked(prefixLength: indent + 6)
        }
        if body.hasPrefix("- [x] ") || body.hasPrefix("- [X] ") || body.hasPrefix("* [x] ") || body.hasPrefix("* [X] ") {
            return .checked(prefixLength: indent + 6)
        }
        if body == "- [ ]" || body == "* [ ]" {
            return .unchecked(prefixLength: indent + 5)
        }
        if body == "- [x]" || body == "- [X]" || body == "* [x]" || body == "* [X]" {
            return .checked(prefixLength: indent + 5)
        }
        return .plain
    }

    static func strippingPrefix(_ line: String) -> String {
        switch classify(line) {
        case .plain: return line
        case .unchecked(let len), .checked(let len):
            let ns = line as NSString
            guard len <= ns.length else { return "" }
            return ns.substring(from: len)
        }
    }

    static func stats(in text: String) -> (completed: Int, total: Int) {
        var completed = 0
        var total = 0
        text.enumerateLines { line, _ in
            switch classify(line) {
            case .plain: break
            case .unchecked: total += 1
            case .checked: total += 1; completed += 1
            }
        }
        return (completed, total)
    }

    /// Toggles plain text <-> `- [ ] ` checklist item on the line containing `cursor`.
    static func toggleTodoFormat(in text: String, cursor: Int) -> (text: String, cursor: Int) {
        let ns = text as NSString
        let safeCursor = max(0, min(cursor, ns.length))
        let lineRange = ns.lineRange(for: NSRange(location: safeCursor, length: 0))
        let rawLine = ns.substring(with: lineRange)
        let hasNewline = rawLine.hasSuffix("\n")
        let lineContent = hasNewline ? String(rawLine.dropLast()) : rawLine

        var indentLen = 0
        for ch in lineContent {
            if ch == " " || ch == "\t" { indentLen += ch.utf16.count } else { break }
        }
        let indent = (lineContent as NSString).substring(to: indentLen)
        let updatedLine: String
        let delta: Int
        switch classify(lineContent) {
        case .plain:
            let rest = (lineContent as NSString).substring(from: indentLen)
            updatedLine = indent + uncheckedPrefix + rest
            delta = uncheckedPrefix.utf16.count
        case .unchecked(let prefixLen), .checked(let prefixLen):
            let rest = (lineContent as NSString).substring(from: min(prefixLen, (lineContent as NSString).length))
            updatedLine = indent + rest
            delta = -(prefixLen - indentLen)
        }
        let replacement = updatedLine + (hasNewline ? "\n" : "")
        let newText = ns.replacingCharacters(in: lineRange, with: replacement)
        let newCursor = max(lineRange.location, min((newText as NSString).length, safeCursor + delta))
        return (newText, newCursor)
    }

    /// Toggles `- [ ] ` <-> `- [x] ` on the line containing `cursor`. If the line is plain text, turns it into `- [ ] `.
    static func toggleChecked(in text: String, cursor: Int) -> (text: String, cursor: Int) {
        let ns = text as NSString
        let safeCursor = max(0, min(cursor, ns.length))
        let lineRange = ns.lineRange(for: NSRange(location: safeCursor, length: 0))
        let rawLine = ns.substring(with: lineRange)
        let hasNewline = rawLine.hasSuffix("\n")
        let lineContent = hasNewline ? String(rawLine.dropLast()) : rawLine

        var indentLen = 0
        for ch in lineContent {
            if ch == " " || ch == "\t" { indentLen += ch.utf16.count } else { break }
        }
        let indent = (lineContent as NSString).substring(to: indentLen)
        let lineNS = lineContent as NSString
        switch classify(lineContent) {
        case .plain:
            return toggleTodoFormat(in: text, cursor: cursor)
        case .unchecked(let prefixLen):
            let rest = lineNS.substring(from: min(prefixLen, lineNS.length))
            let replacement = indent + checkedPrefix + rest + (hasNewline ? "\n" : "")
            let newText = ns.replacingCharacters(in: lineRange, with: replacement)
            return (newText, max(lineRange.location, min((newText as NSString).length, safeCursor)))
        case .checked(let prefixLen):
            let rest = lineNS.substring(from: min(prefixLen, lineNS.length))
            let replacement = indent + uncheckedPrefix + rest + (hasNewline ? "\n" : "")
            let newText = ns.replacingCharacters(in: lineRange, with: replacement)
            return (newText, max(lineRange.location, min((newText as NSString).length, safeCursor)))
        }
    }

    /// Auto-continues `- [ ] ` on Enter inside a checklist line; exits checklist if the current item is empty.
    static func handleReturn(in text: String, cursor: Int) -> (text: String, cursor: Int)? {
        let ns = text as NSString
        guard cursor >= 0, cursor <= ns.length else { return nil }
        let lineRange = ns.lineRange(for: NSRange(location: cursor, length: 0))
        let rawLine = ns.substring(with: lineRange)
        let hasNewline = rawLine.hasSuffix("\n")
        let lineContent = hasNewline ? String(rawLine.dropLast()) : rawLine

        let prefixLen: Int
        switch classify(lineContent) {
        case .plain: return nil
        case .unchecked(let len), .checked(let len): prefixLen = len
        }
        var indentLen = 0
        for ch in lineContent {
            if ch == " " || ch == "\t" { indentLen += ch.utf16.count } else { break }
        }
        let indent = (lineContent as NSString).substring(to: indentLen)
        let body = (lineContent as NSString).substring(from: min(prefixLen, (lineContent as NSString).length))
        // Pressing Enter on an empty checklist line exits checklist mode cleanly.
        if body.trimmingCharacters(in: .whitespaces).isEmpty {
            let replacement = indent + (hasNewline ? "\n" : "")
            let newText = ns.replacingCharacters(in: lineRange, with: replacement)
            return (newText, lineRange.location + indentLen)
        }
        let insertion = "\n" + indent + uncheckedPrefix
        let newText = ns.replacingCharacters(in: NSRange(location: cursor, length: 0), with: insertion)
        return (newText, cursor + (insertion as NSString).length)
    }
}

/// Private, atomic local persistence for Sticky Notes, completely isolated from ClipboardHistory.
@MainActor
final class StickyNotesStore {
    nonisolated static let maxTitleLength = 80
    nonisolated static let maxContentLength = 200_000
    nonisolated static let maxNotes = 500
    nonisolated static let minimumOpacity = 0.35

    private struct Manifest: Codable {
        let version: Int
        let notes: [StickyNote]
        let allDesktopHidden: Bool
    }

    let directory: URL
    private var fileURL: URL { directory.appendingPathComponent("notes.json") }
    private(set) var notes: [StickyNote] = []
    private(set) var allDesktopHidden: Bool = false
    private(set) var errorMessage: String?
    var onChange: (() -> Void)?

    nonisolated static func normalizeTitle(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(cleaned.prefix(maxTitleLength))
    }

    nonisolated static func normalizeContent(_ raw: String) -> String {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        return normalized.count > maxContentLength ? String(normalized.prefix(maxContentLength)) : normalized
    }

    nonisolated static func clampedOpacity(_ value: Double) -> Double {
        min(1.0, max(minimumOpacity, value))
    }

    init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.local.screenclip/StickyNotes", isDirectory: true)
        load()
    }

    private func load() {
        let files = FileManager.default
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            var resources = URLResourceValues(); resources.isExcludedFromBackup = true
            var folder = directory; try? folder.setResourceValues(resources)
            guard files.fileExists(atPath: fileURL.path) else { return }
            let data = try readBounded(fileURL, limit: 64 * 1024 * 1024)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let manifest = try decoder.decode(Manifest.self, from: data)
            guard manifest.version == 1 else { return }
            notes = Self.sorted(manifest.notes)
            allDesktopHidden = manifest.allDesktopHidden
            errorMessage = nil
        } catch {
            errorMessage = "便签未能读取：\(error.localizedDescription)"
        }
    }

    private static func sorted(_ values: [StickyNote]) -> [StickyNote] {
        values.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.createdAt > rhs.createdAt
        }
    }

    var desktopPinnedNotes: [StickyNote] {
        notes.filter(\.isPinnedToDesktop)
    }

    func note(id: UUID) -> StickyNote? {
        notes.first { $0.id == id }
    }

    func matching(_ query: String, filter: Int = 0, color: StickyNoteColor? = nil) -> [StickyNote] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return notes.filter { note in
            if let color, note.color != color { return false }
            switch filter {
            case 1: if !note.isPinnedToDesktop { return false }
            case 2: if note.isPinnedToDesktop { return false }
            default: break
            }
            return note.matches(trimmed)
        }
    }

    @discardableResult
    func create(
        title: String = "",
        content: String = "",
        color: StickyNoteColor = .butter,
        pinnedToDesktop: Bool = false,
        displayMode: StickyNoteDisplayMode = .desktop,
        boundBundleID: String? = nil,
        boundAppName: String? = nil,
        now: Date = Date()
    ) -> StickyNote {
        let note = StickyNote(
            title: title,
            content: content,
            color: color,
            isPinnedToDesktop: pinnedToDesktop,
            displayMode: displayMode,
            boundBundleID: boundBundleID,
            boundAppName: boundAppName,
            createdAt: now,
            updatedAt: now
        )
        notes.insert(note, at: 0)
        if pinnedToDesktop && allDesktopHidden {
            allDesktopHidden = false
        }
        persist()
        return note
    }

    func updateContent(id: UUID, title: String? = nil, content: String? = nil, color: StickyNoteColor? = nil, now: Date = Date()) {
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        var changed = false
        if let title {
            let norm = Self.normalizeTitle(title)
            if notes[idx].title != norm { notes[idx].title = norm; changed = true }
        }
        if let content {
            let norm = Self.normalizeContent(content)
            if notes[idx].content != norm { notes[idx].content = norm; changed = true }
        }
        if let color, notes[idx].color != color {
            notes[idx].color = color; changed = true
        }
        guard changed else { return }
        notes[idx].updatedAt = now
        notes = Self.sorted(notes)
        persist()
    }

    func appendText(_ snippet: String, to id: UUID, now: Date = Date()) {
        let clean = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        let existing = notes[idx].content
        let joined = existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? clean
            : (existing.hasSuffix("\n") ? existing + clean : existing + "\n" + clean)
        notes[idx].content = Self.normalizeContent(joined)
        notes[idx].updatedAt = now
        notes = Self.sorted(notes)
        persist()
    }

    func setPinnedToDesktop(_ id: UUID, _ pinned: Bool) {
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        let changedPin = notes[idx].isPinnedToDesktop != pinned
        notes[idx].isPinnedToDesktop = pinned
        var changedHidden = false
        if pinned && allDesktopHidden {
            allDesktopHidden = false
            changedHidden = true
        }
        if !notes.contains(where: \.isPinnedToDesktop) && allDesktopHidden {
            allDesktopHidden = false
            changedHidden = true
        }
        guard changedPin || changedHidden else { return }
        persist()
    }

    func updateWindowState(
        id: UUID,
        frame: CGRect? = nil,
        displayMode: StickyNoteDisplayMode? = nil,
        boundBundleID: String?? = nil,
        boundAppName: String?? = nil,
        opacity: Double? = nil
    ) {
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        var changed = false
        if let frame {
            let next = StickyNoteFrame(frame)
            if notes[idx].frame != next { notes[idx].frame = next; changed = true }
        }
        if let displayMode, notes[idx].displayMode != displayMode {
            notes[idx].displayMode = displayMode; changed = true
        }
        if let boundBundleID, notes[idx].boundBundleID != boundBundleID {
            notes[idx].boundBundleID = boundBundleID; changed = true
        }
        if let boundAppName, notes[idx].boundAppName != boundAppName {
            notes[idx].boundAppName = boundAppName; changed = true
        }
        if let opacity {
            let clamped = Self.clampedOpacity(opacity)
            if abs(notes[idx].opacity - clamped) > 0.001 { notes[idx].opacity = clamped; changed = true }
        }
        guard changed else { return }
        persist()
    }

    func setAllDesktopHidden(_ hidden: Bool) {
        guard allDesktopHidden != hidden else { return }
        allDesktopHidden = hidden
        persist()
    }

    func delete(_ id: UUID) {
        let before = notes.count
        notes.removeAll { $0.id == id }
        guard notes.count != before else { return }
        if !notes.contains(where: \.isPinnedToDesktop) {
            allDesktopHidden = false
        }
        persist()
    }

    func persist() {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let manifest = Manifest(version: 1, notes: notes, allDesktopHidden: allDesktopHidden)
            let data = try encoder.encode(manifest)
            try writePrivate(data, to: fileURL)
            errorMessage = nil
        } catch {
            errorMessage = "便签保存失败，请检查磁盘空间与权限。"
        }
        onChange?()
    }

    private func readBounded(_ url: URL, limit: Int) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }
        let fileSize = Int(info.st_size)
        guard fileSize >= 0 && fileSize <= limit else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EFBIG))
        }
        if fileSize == 0 { return Data() }
        var buffer = Data(count: fileSize)
        var total = 0
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while total < fileSize {
                let n = Darwin.read(fd, base.advanced(by: total), fileSize - total)
                if n < 0 { if errno == EINTR { continue }; return false }
                if n == 0 { break }
                total += n
            }
            return true
        }
        guard ok else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
        if total < fileSize { buffer.removeSubrange(total..<fileSize) }
        return buffer
    }

    private func writePrivate(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tempURL = directory.appendingPathComponent(".notes.\(UUID().uuidString).tmp")
        let fd = Darwin.open(tempURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var closed = false
        defer { if !closed { Darwin.close(fd) } }
        let wroteAll = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return data.isEmpty }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n < 0 { if errno == EINTR { continue }; return false }
                written += n
            }
            return true
        }
        guard wroteAll else {
            Darwin.close(fd); closed = true
            try? FileManager.default.removeItem(at: tempURL)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        if fcntl(fd, F_FULLFSYNC) != 0 { _ = fsync(fd) }
        Darwin.close(fd); closed = true
        guard Darwin.rename(tempURL.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: tempURL)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
}
