import Foundation

enum ClipboardTagColor: String, Codable, Equatable, CaseIterable {
    case blue, indigo, teal, amber, green, slate

    var displayName: String {
        switch self {
        case .blue: return "蓝色"
        case .indigo: return "紫色"
        case .teal: return "青色"
        case .amber: return "橙色"
        case .green: return "绿色"
        case .slate: return "灰色"
        }
    }

    static func suggested(for name: String) -> ClipboardTagColor {
        let palette: [ClipboardTagColor] = [.blue, .indigo, .teal, .amber, .green, .slate]
        let hash = name.lowercased().utf8.reduce(UInt64(5381)) { ($0 &* 33) ^ UInt64($1) }
        return palette[Int(hash % UInt64(palette.count))]
    }
}

struct ClipboardTagSummary: Equatable {
    let name: String
    let color: ClipboardTagColor
    let count: Int
}

struct ClipboardHistoryEntry: Codable, Equatable, Identifiable {
    let id: UUID
    let fingerprint: String
    let text: String
    let hasImage: Bool
    let byteCount: Int
    let applicationName: String
    let applicationID: String
    var copiedAt: Date
    var pinned: Bool
    var pinOrder: Int?
    var note: String?
    var tags: [String]

    init(id: UUID, fingerprint: String, text: String, hasImage: Bool, byteCount: Int,
         applicationName: String, applicationID: String, copiedAt: Date, pinned: Bool,
         pinOrder: Int? = nil, note: String? = nil, tags: [String] = []) {
        self.id = id
        self.fingerprint = fingerprint
        self.text = text
        self.hasImage = hasImage
        self.byteCount = byteCount
        self.applicationName = applicationName
        self.applicationID = applicationID
        self.copiedAt = copiedAt
        self.pinned = pinned
        self.pinOrder = pinOrder
        self.note = note
        self.tags = tags
    }

    private enum CodingKeys: String, CodingKey {
        case id, fingerprint, text, hasImage, byteCount, applicationName, applicationID, copiedAt, pinned, pinOrder, note, tags
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        fingerprint = try values.decode(String.self, forKey: .fingerprint)
        text = try values.decode(String.self, forKey: .text)
        hasImage = try values.decode(Bool.self, forKey: .hasImage)
        byteCount = try values.decode(Int.self, forKey: .byteCount)
        applicationName = try values.decode(String.self, forKey: .applicationName)
        applicationID = try values.decode(String.self, forKey: .applicationID)
        copiedAt = try values.decode(Date.self, forKey: .copiedAt)
        pinned = try values.decode(Bool.self, forKey: .pinned)
        pinOrder = pinned ? try values.decodeIfPresent(Int.self, forKey: .pinOrder) : nil
        note = ClipboardHistoryStore.normalizeNote(try values.decodeIfPresent(String.self, forKey: .note))
        tags = ClipboardHistoryStore.normalizeTags(try values.decodeIfPresent([String].self, forKey: .tags) ?? [])
    }

    var hasCustomNote: Bool { !(note?.isEmpty ?? true) }

    var defaultTitle: String {
        let value = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? (hasImage ? "图片" : "文件或富文本") : String(value.prefix(160))
    }

    var title: String {
        if let note, !note.isEmpty { return note }
        return defaultTitle
    }

    func matches(_ query: String) -> Bool {
        if query.isEmpty { return true }
        if text.localizedStandardContains(query) || applicationName.localizedStandardContains(query) { return true }
        if let note, note.localizedStandardContains(query) { return true }
        return tags.contains { $0.localizedStandardContains(query) }
    }

    func hasTag(_ name: String) -> Bool {
        tags.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }
}

enum ClipboardHistoryFailure: LocalizedError, Equatable {
    case unavailable, full, invalid, encryption, needsAuthorization
    var errorDescription: String? {
        switch self {
        case .unavailable: return "历史未能保存，请检查本机存储空间和权限。"
        case .full: return "历史空间已满，请清理内容或取消部分置顶。置顶项目不会自动删除。"
        case .invalid: return "这条历史无法读取，请删除后重新复制。"
        case .encryption: return "历史加密密钥暂不可用，请解锁钥匙串后重新打开助手。已有记录保持不变。"
        case .needsAuthorization: return "剪贴板历史需要钥匙串授权，请在弹出的系统窗口中允许以恢复已有记录。"
        }
    }
}

/// Accessed on ClipboardHistory's serial worker queue; never by preview views directly.
final class ClipboardHistoryStore: @unchecked Sendable {
    static let maxTagLength = 24
    static let maxTagsPerEntry = 8
    static let maxNoteLength = 80
    static let maxSearchIndexBytes = 4_000
    static let maxManifestBytes = 256 * 1024 * 1024

    private let lock = NSRecursiveLock()
    let directory: URL
    private var savedEntries: [ClipboardHistoryEntry] = []
    private var savedTagColors: [String: ClipboardTagColor] = [:]
    private(set) var entries: [ClipboardHistoryEntry] {
        get { lock.withLock { savedEntries } }
        set { lock.withLock { savedEntries = newValue } }
    }
    var tagColors: [String: ClipboardTagColor] {
        lock.withLock { savedTagColors }
    }
    var allTags: [ClipboardTagSummary] {
        lock.withLock { Self.summarizeTags(entries: savedEntries, colors: savedTagColors) }
    }
    private var countLimit = 5000, byteLimit = 1024 * 1024 * 1024, days = 30
    var maximumCount: Int { get { lock.withLock { countLimit } } set { lock.withLock { countLimit = newValue } } }
    var maximumBytes: Int { get { lock.withLock { byteLimit } } set { lock.withLock { byteLimit = newValue } } }
    var retentionDays: Int { get { lock.withLock { days } } set { lock.withLock { days = newValue } } }
    private let encryption: ClipboardHistoryEncryption
    private struct Manifest: Codable {
        let version: Int
        let entries: [ClipboardHistoryEntry]
        let tagColors: [String: ClipboardTagColor]?
    }
    private var manifestURL: URL { directory.appendingPathComponent("history.enc") }
    private var legacyURL: URL { directory.appendingPathComponent("history.json") }

    static func normalizeTag(_ raw: String) -> String? {
        let collapsed = raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        return String(collapsed.prefix(maxTagLength))
    }

    static func normalizeTags(_ values: [String]) -> [String] {
        var result: [String] = []
        for raw in values {
            guard let clean = normalizeTag(raw) else { continue }
            if !result.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) {
                result.append(clean)
                if result.count >= maxTagsPerEntry { break }
            }
        }
        return result
    }

    static func normalizeNote(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        return String(collapsed.prefix(maxNoteLength))
    }

    static func summarizeTags(entries: [ClipboardHistoryEntry], colors: [String: ClipboardTagColor]) -> [ClipboardTagSummary] {
        var counts: [String: Int] = [:]
        var canonicalOrder: [String] = []
        for entry in entries {
            for tag in entry.tags {
                if counts[tag] == nil { canonicalOrder.append(tag) }
                counts[tag, default: 0] += 1
            }
        }
        return canonicalOrder
            .map { name in
                let color = colors[name]
                    ?? colors.first(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame })?.value
                    ?? ClipboardTagColor.suggested(for: name)
                return ClipboardTagSummary(name: name, color: color, count: counts[name, default: 0])
            }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
    }

    init(directory: URL, encryptionKey: Data? = nil, allowKeychainInteraction: Bool = false) throws {
        self.directory = directory
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        var resources = URLResourceValues(); resources.isExcludedFromBackup = true
        var folder = directory; try? folder.setResourceValues(resources)
        let key = try encryptionKey ?? ClipboardHistoryEncryption.keychainKey(
            createIfMissing: !files.fileExists(atPath: directory.appendingPathComponent("history.enc").path),
            allowInteraction: allowKeychainInteraction
        )
        encryption = try ClipboardHistoryEncryption(keyData: key)
        if files.fileExists(atPath: manifestURL.path) {
            let data = try boundedData(manifestURL, limit: 256 * 1024 * 1024)
            let saved = try JSONDecoder().decode(Manifest.self, from: encryption.open(data, context: "manifest-v2"))
            try validate(saved, version: 2)
            entries = saved.entries
            savedTagColors = pruneUnusedTagColors(saved.tagColors ?? [:], for: saved.entries)
            cleanupPayloads()
        } else if files.fileExists(atPath: legacyURL.path) {
            let data = try boundedData(legacyURL, limit: 64 * 1024 * 1024)
            let saved = try JSONDecoder().decode(Manifest.self, from: data)
            try validate(saved, version: 1)
            // Commit encrypted payloads before the manifest. A failed migration leaves every legacy byte intact.
            for entry in saved.entries {
                let old = directory.appendingPathComponent(entry.id.uuidString + ".plist")
                let snapshot = try decodeSnapshot(try boundedData(old, limit: ClipboardCapture.maximumItemBytes + 65536), entry: entry)
                try writePayload(snapshot, id: entry.id)
            }
            try save(saved.entries, tagColors: saved.tagColors ?? [:])
        }
    }
    private func validate(_ value: Manifest, version: Int) throws {
        guard value.version == version, value.entries.count <= 10_000,
              Set(value.entries.map(\.id)).count == value.entries.count,
              value.entries.allSatisfy({ $0.byteCount > 0 && $0.byteCount <= ClipboardCapture.maximumItemBytes })
        else { throw ClipboardHistoryFailure.invalid }
    }
    private func boundedData(_ url: URL, limit: Int) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw ClipboardHistoryFailure.invalid }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw ClipboardHistoryFailure.invalid }
        let fileSize = Int(info.st_size)
        guard fileSize >= 0 && fileSize <= limit else { throw ClipboardHistoryFailure.invalid }
        if fileSize == 0 { return Data() }
        var buffer = Data(count: fileSize)
        var totalRead = 0
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while totalRead < fileSize {
                let n = Darwin.read(fd, base.advanced(by: totalRead), fileSize - totalRead)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { break }
                totalRead += n
            }
            return true
        }
        guard ok else { throw ClipboardHistoryFailure.invalid }
        if totalRead < fileSize { buffer.removeSubrange(totalRead..<fileSize) }
        return buffer
    }
    @discardableResult func insert(_ snapshot: ClipboardSnapshot, applicationName: String, applicationID: String, now: Date = Date()) throws -> UUID? {
        lock.lock(); defer { lock.unlock() }
        guard !snapshot.items.isEmpty, snapshot.byteCount > 0,
              snapshot.byteCount <= ClipboardCapture.maximumItemBytes else { throw ClipboardHistoryFailure.full }
        let fingerprint = snapshot.fingerprint
        if let index = entries.firstIndex(where: { $0.fingerprint == fingerprint }) {
            var proposed = entries; let id = proposed[index].id; proposed[index].copiedAt = now
            if !FileManager.default.fileExists(atPath: payloadURL(id).path) {
                try writePayload(snapshot, id: id)
            }
            try save(trim(proposed, now: now), tagColors: savedTagColors); return id
        }
        var searchText = Data(snapshot.text.utf8.prefix(Self.maxSearchIndexBytes))
        while String(data: searchText, encoding: .utf8) == nil { searchText.removeLast() }
        let entry = ClipboardHistoryEntry(id: UUID(), fingerprint: fingerprint,
            text: String(decoding: searchText, as: UTF8.self), hasImage: snapshot.imageData != nil,
            byteCount: snapshot.byteCount, applicationName: String(applicationName.prefix(120)),
            applicationID: applicationID, copiedAt: now, pinned: false)
        let proposed = trim(entries + [entry], now: now)
        guard proposed.contains(where: { $0.id == entry.id }) else { throw ClipboardHistoryFailure.full }
        try writePayload(snapshot, id: entry.id)
        do { try save(proposed, tagColors: savedTagColors) }
        catch { try? FileManager.default.removeItem(at: payloadURL(entry.id)); throw error }
        return entry.id
    }
    func touch(_ id: UUID, now: Date = Date()) throws {
        lock.lock(); defer { lock.unlock() }
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        var proposed = entries
        proposed[index].copiedAt = now
        try save(trim(proposed, now: now), tagColors: savedTagColors)
    }
    func read(_ id: UUID) throws -> ClipboardSnapshot {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries.first(where: { $0.id == id }) else { throw ClipboardHistoryFailure.invalid }
        let data = try boundedData(payloadURL(id), limit: ClipboardCapture.maximumItemBytes + 65536)
        return try decodeSnapshot(encryption.open(data, context: id.uuidString), entry: entry)
    }
    private func decodeSnapshot(_ data: Data, entry: ClipboardHistoryEntry) throws -> ClipboardSnapshot {
        let snapshot = try PropertyListDecoder().decode(ClipboardSnapshot.self, from: data)
        guard snapshot.byteCount == entry.byteCount, snapshot.fingerprint == entry.fingerprint else { throw ClipboardHistoryFailure.invalid }
        return snapshot
    }
    private func writePayload(_ snapshot: ClipboardSnapshot, id: UUID) throws {
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        let data = try encryption.seal(encoder.encode(snapshot), context: id.uuidString)
        try writePrivate(data, to: payloadURL(id))
    }
    func setPinned(_ id: UUID, _ value: Bool, now: Date = Date()) throws {
        lock.lock(); defer { lock.unlock() }
        var proposed = entries
        guard let index = proposed.firstIndex(where: { $0.id == id }), proposed[index].pinned != value else { return }
        proposed[index].pinned = value
        if value {
            proposed[index].pinOrder = nextTopPinOrder(in: proposed)
        } else {
            proposed[index].pinOrder = nil
            proposed[index].copiedAt = now
        }
        try save(normalizePinOrders(in: proposed), tagColors: savedTagColors)
    }
    func movePinned(_ id: UUID, delta: Int, within visiblePinnedIDs: [UUID]? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        guard delta != 0 else { return }
        let ordered = Self.sortEntries(entries)
        let pinnedIDs = ordered.filter(\.pinned).map(\.id)
        guard pinnedIDs.contains(id) else { return }
        let scope = (visiblePinnedIDs ?? pinnedIDs).filter { pinnedIDs.contains($0) }
        guard let currentPos = scope.firstIndex(of: id) else { return }
        let targetPos = max(0, min(scope.count - 1, currentPos + delta))
        guard targetPos != currentPos else { return }
        let anchorID = scope[targetPos]
        if delta < 0 {
            try reorderPinned(id, before: anchorID)
        } else {
            try reorderPinned(id, after: anchorID)
        }
    }
    func movePinnedToTop(_ id: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        let ordered = Self.sortEntries(entries)
        guard let firstPinned = ordered.first(where: \.pinned)?.id, firstPinned != id,
              ordered.contains(where: { $0.id == id && $0.pinned }) else { return }
        try reorderPinned(id, before: firstPinned)
    }
    func reorderPinned(_ draggedID: UUID, before targetID: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        guard draggedID != targetID else { return }
        var pinned = Self.sortEntries(entries).filter(\.pinned)
        guard let sourceIndex = pinned.firstIndex(where: { $0.id == draggedID }),
              pinned.contains(where: { $0.id == targetID }) else { return }
        let moved = pinned.remove(at: sourceIndex)
        guard let destIndex = pinned.firstIndex(where: { $0.id == targetID }) else { return }
        pinned.insert(moved, at: destIndex)
        try commitPinnedOrder(pinned)
    }
    func reorderPinned(_ draggedID: UUID, after targetID: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        guard draggedID != targetID else { return }
        var pinned = Self.sortEntries(entries).filter(\.pinned)
        guard let sourceIndex = pinned.firstIndex(where: { $0.id == draggedID }),
              pinned.contains(where: { $0.id == targetID }) else { return }
        let moved = pinned.remove(at: sourceIndex)
        guard let destIndex = pinned.firstIndex(where: { $0.id == targetID }) else { return }
        pinned.insert(moved, at: destIndex + 1)
        try commitPinnedOrder(pinned)
    }
    private func commitPinnedOrder(_ orderedPinned: [ClipboardHistoryEntry]) throws {
        let rank = Dictionary(uniqueKeysWithValues: orderedPinned.enumerated().map { ($0.element.id, $0.offset) })
        var proposed = entries
        for idx in proposed.indices {
            if let order = rank[proposed[idx].id] {
                proposed[idx].pinOrder = order
            } else if !proposed[idx].pinned {
                proposed[idx].pinOrder = nil
            }
        }
        try save(Self.sortEntries(proposed), tagColors: savedTagColors)
    }
    func setNote(_ rawNote: String?, for id: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        var proposed = entries
        guard let index = proposed.firstIndex(where: { $0.id == id }) else { return }
        let normalized = Self.normalizeNote(rawNote)
        guard proposed[index].note != normalized else { return }
        proposed[index].note = normalized
        try save(proposed, tagColors: savedTagColors)
    }
    func addTag(_ rawName: String, color: ClipboardTagColor? = nil, to id: UUID, autoPin: Bool = true) throws {
        lock.lock(); defer { lock.unlock() }
        guard let clean = Self.normalizeTag(rawName) else { return }
        var proposed = entries
        guard let index = proposed.firstIndex(where: { $0.id == id }) else { return }
        let canonical = existingCanonicalTag(matching: clean, in: proposed) ?? clean
        var colors = savedTagColors
        var changed = false
        if !proposed[index].hasTag(canonical) {
            guard proposed[index].tags.count < Self.maxTagsPerEntry else { return }
            proposed[index].tags.append(canonical)
            changed = true
        }
        if autoPin && !proposed[index].pinned {
            proposed[index].pinned = true
            proposed[index].pinOrder = nextTopPinOrder(in: proposed)
            changed = true
        }
        if let color {
            if colors[canonical] != color { colors[canonical] = color; changed = true }
        } else if colors[canonical] == nil {
            colors[canonical] = ClipboardTagColor.suggested(for: canonical)
            changed = true
        }
        guard changed else { return }
        try save(normalizePinOrders(in: proposed), tagColors: colors)
    }
    func removeTag(_ name: String, from id: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        var proposed = entries
        guard let index = proposed.firstIndex(where: { $0.id == id }) else { return }
        let before = proposed[index].tags.count
        proposed[index].tags.removeAll { $0.caseInsensitiveCompare(name) == .orderedSame }
        guard proposed[index].tags.count != before else { return }
        try save(proposed, tagColors: savedTagColors)
    }
    func setTagColor(_ color: ClipboardTagColor, for name: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard let canonical = existingCanonicalTag(matching: name, in: entries) else { return }
        var colors = savedTagColors
        guard colors[canonical] != color else { return }
        colors[canonical] = color
        try save(entries, tagColors: colors)
    }
    func renameTag(from oldName: String, to rawNewName: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard let cleanNew = Self.normalizeTag(rawNewName),
              let oldCanonical = existingCanonicalTag(matching: oldName, in: entries) else { return }
        let targetName: String
        if oldCanonical.caseInsensitiveCompare(cleanNew) == .orderedSame {
            targetName = cleanNew
        } else {
            targetName = existingCanonicalTag(matching: cleanNew, in: entries) ?? cleanNew
        }
        guard oldCanonical != targetName else { return }
        var proposed = entries
        for idx in proposed.indices {
            guard proposed[idx].hasTag(oldCanonical) else { continue }
            var updated: [String] = []
            for tag in proposed[idx].tags {
                let mapped = tag.caseInsensitiveCompare(oldCanonical) == .orderedSame ? targetName : tag
                if !updated.contains(where: { $0.caseInsensitiveCompare(mapped) == .orderedSame }) {
                    updated.append(mapped)
                }
            }
            proposed[idx].tags = Array(updated.prefix(Self.maxTagsPerEntry))
        }
        var colors = savedTagColors
        let preservedColor = colors[targetName] ?? colors[oldCanonical] ?? ClipboardTagColor.suggested(for: targetName)
        colors.removeValue(forKey: oldCanonical)
        colors[targetName] = preservedColor
        try save(proposed, tagColors: colors)
    }
    func deleteTag(_ name: String) throws {
        lock.lock(); defer { lock.unlock() }
        var proposed = entries
        var changed = false
        for idx in proposed.indices {
            let before = proposed[idx].tags.count
            proposed[idx].tags.removeAll { $0.caseInsensitiveCompare(name) == .orderedSame }
            if proposed[idx].tags.count != before { changed = true }
        }
        var colors = savedTagColors
        for key in colors.keys where key.caseInsensitiveCompare(name) == .orderedSame {
            colors.removeValue(forKey: key); changed = true
        }
        guard changed else { return }
        try save(proposed, tagColors: colors)
    }
    func remove(_ id: UUID) throws {
        try lock.withLock {
            try save(normalizePinOrders(in: entries.filter { $0.id != id }), tagColors: savedTagColors)
        }
    }
    func clear(includingPinned: Bool = false) throws { try lock.withLock { try save(includingPinned ? [] : entries.filter(\.pinned), tagColors: savedTagColors) } }
    func prune(now: Date = Date()) throws {
        lock.lock(); defer { lock.unlock() }
        let proposed = trim(entries, now: now)
        if proposed != entries { try save(proposed, tagColors: savedTagColors) }
    }
    private func existingCanonicalTag(matching name: String, in values: [ClipboardHistoryEntry]) -> String? {
        for entry in values {
            if let hit = entry.tags.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { return hit }
        }
        return savedTagColors.keys.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame })
    }
    private func pruneUnusedTagColors(_ colors: [String: ClipboardTagColor], for values: [ClipboardHistoryEntry]) -> [String: ClipboardTagColor] {
        var activeTags: Set<String> = []
        for entry in values { activeTags.formUnion(entry.tags) }
        var result: [String: ClipboardTagColor] = [:]
        for tag in activeTags {
            if let exact = colors[tag] {
                result[tag] = exact
            } else if let folded = colors.first(where: { $0.key.caseInsensitiveCompare(tag) == .orderedSame })?.value {
                result[tag] = folded
            } else {
                result[tag] = ClipboardTagColor.suggested(for: tag)
            }
        }
        return result
    }
    static func sortEntries(_ values: [ClipboardHistoryEntry]) -> [ClipboardHistoryEntry] {
        values.sorted { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned }
            if lhs.pinned {
                switch (lhs.pinOrder, rhs.pinOrder) {
                case let (a?, b?) where a != b: return a < b
                case (.some, .none): return true
                case (.none, .some): return false
                default: break
                }
            }
            return lhs.copiedAt > rhs.copiedAt
        }
    }
    private func nextTopPinOrder(in values: [ClipboardHistoryEntry]) -> Int {
        let existingMin = values.compactMap { $0.pinned ? $0.pinOrder : nil }.min() ?? 0
        return existingMin - 1
    }
    private func normalizePinOrders(in values: [ClipboardHistoryEntry]) -> [ClipboardHistoryEntry] {
        var sorted = Self.sortEntries(values)
        let hasExplicit = sorted.contains { $0.pinned && $0.pinOrder != nil }
        guard hasExplicit else { return sorted }
        var nextOrder = 0
        for idx in sorted.indices {
            if sorted[idx].pinned {
                sorted[idx].pinOrder = nextOrder
                nextOrder += 1
            } else {
                sorted[idx].pinOrder = nil
            }
        }
        return sorted
    }
    private func payloadURL(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".clip") }
    private func trim(_ values: [ClipboardHistoryEntry], now: Date) -> [ClipboardHistoryEntry] {
        let threshold = now.addingTimeInterval(-Double(max(1, retentionDays)) * 86400)
        var result = Self.sortEntries(values.filter { $0.pinned || $0.copiedAt >= threshold })
        var bytes = result.reduce(0) { $0 + $1.byteCount }
        while result.count > max(1, min(10_000, maximumCount)) || bytes > maximumBytes {
            guard let index = result.lastIndex(where: { !$0.pinned }) else { break }
            bytes -= result[index].byteCount; result.remove(at: index)
        }
        return result
    }
    private func writePrivate(_ data: Data, to url: URL) throws {
        let tempURL = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = Darwin.open(tempURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { throw ClipboardHistoryFailure.unavailable }
        var closed = false
        defer {
            if !closed { Darwin.close(fd) }
        }
        let wroteAll = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return data.isEmpty }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                written += n
            }
            return true
        }
        guard wroteAll else {
            Darwin.close(fd); closed = true
            try? FileManager.default.removeItem(at: tempURL)
            throw ClipboardHistoryFailure.unavailable
        }
        if fcntl(fd, F_FULLFSYNC) != 0 { _ = fsync(fd) }
        Darwin.close(fd); closed = true
        guard Darwin.rename(tempURL.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: tempURL)
            throw ClipboardHistoryFailure.unavailable
        }
    }
    private func save(_ proposed: [ClipboardHistoryEntry], tagColors colors: [String: ClipboardTagColor]) throws {
        let prunedColors = pruneUnusedTagColors(colors, for: proposed)
        let manifest = Manifest(version: 2, entries: proposed, tagColors: prunedColors.isEmpty ? nil : prunedColors)
        let data = try encryption.seal(JSONEncoder().encode(manifest), context: "manifest-v2")
        guard data.count <= Self.maxManifestBytes else { throw ClipboardHistoryFailure.full }
        try writePrivate(data, to: manifestURL)
        entries = proposed; savedTagColors = prunedColors; cleanupPayloads()
    }
    private func cleanupPayloads() {
        let retained = Set(entries.map { $0.id.uuidString + ".clip" })
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for url in files {
            let uuid = UUID(uuidString: url.deletingPathExtension().lastPathComponent)
            if url.lastPathComponent == "history.json" || (uuid != nil && (url.pathExtension == "plist" || url.pathExtension == "clip") && !retained.contains(url.lastPathComponent)) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
    func matching(_ query: String) -> [ClipboardHistoryEntry] {
        lock.lock(); defer { lock.unlock() }
        return Self.sortEntries(entries.filter { $0.matches(query) })
    }
}
