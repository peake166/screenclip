import AppKit
import ImageIO
import OSLog

enum ClipboardPrimaryAction: String, Codable { case paste, copy }

struct ClipboardHistorySettings: Codable, Equatable {
    var schemaVersion = 3
    var isRecording = false
    var retentionDays = 30
    var maximumCount = 5000
    var maximumBytes = 1024 * 1024 * 1024
    var primaryAction = ClipboardPrimaryAction.paste
    var pasteAsPlainText = false
    var excludedApplications: [String: String] = [
        "com.1password.1password": "1Password", "com.agilebits.onepassword7": "1Password",
        "com.bitwarden.desktop": "Bitwarden", "org.keepassxc.keepassxc": "KeePassXC",
        "com.apple.keychainaccess": "钥匙串访问",
        "com.apple.Passwords": "密码",
        "com.apple.systempreferences": "系统设置"
    ]
    init() {}
    private enum CodingKeys: String, CodingKey {
        case schemaVersion, isRecording, retentionDays, maximumCount, maximumBytes, primaryAction, pasteAsPlainText, excludedApplications
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let oldVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        isRecording = try values.decodeIfPresent(Bool.self, forKey: .isRecording) ?? false
        retentionDays = try values.decodeIfPresent(Int.self, forKey: .retentionDays) ?? 30
        maximumCount = try values.decodeIfPresent(Int.self, forKey: .maximumCount) ?? 5000
        maximumBytes = try values.decodeIfPresent(Int.self, forKey: .maximumBytes) ?? 1024 * 1024 * 1024
        primaryAction = (try? values.decode(ClipboardPrimaryAction.self, forKey: .primaryAction)) ?? .paste
        pasteAsPlainText = try values.decodeIfPresent(Bool.self, forKey: .pasteAsPlainText) ?? false
        excludedApplications = try values.decodeIfPresent([String: String].self, forKey: .excludedApplications) ?? excludedApplications
        if oldVersion == 1 {
            if retentionDays == 7 { retentionDays = 30 }
            if maximumCount == 200 { maximumCount = 5000 }
        }
        if oldVersion < 3 {
            if excludedApplications["com.apple.Passwords"] == nil {
                excludedApplications["com.apple.Passwords"] = "密码"
            }
            if excludedApplications["com.apple.systempreferences"] == nil {
                excludedApplications["com.apple.systempreferences"] = "系统设置"
            }
        }
        schemaVersion = 3
    }
}

struct ClipboardHistoryPreview {
    let text: String
    let image: CGImage?
}

@MainActor
final class ClipboardHistory {
    private static let settingsKey = "clipboardHistory.settings.v1"
    private let board: NSPasteboard
    private let defaults: UserDefaults
    private let source: () -> (name: String, id: String)
    private let directory: URL
    private let encryptionKey: Data?
    private let worker = DispatchQueue(label: "com.local.screenclip.history-storage", qos: .userInitiated)
    private var changeCount: Int
    private var timer: Timer?
    private var lastPrune = Date()
    private var store: ClipboardHistoryStore?
    private(set) var entries: [ClipboardHistoryEntry] = []
    private(set) var tagColors: [String: ClipboardTagColor] = [:]
    private(set) var settings = ClipboardHistorySettings()
    private var persistentErrorMessage: String?
    private var transientErrorMessage: String?
    var errorMessage: String? { transientErrorMessage ?? persistentErrorMessage }
    private(set) var pendingOperations = 0
    private(set) var lastCopiedChangeCount: Int?
    private(set) var needsKeychainAuthorization = false
    private var unlockingStore = false
    private var clearingUnavailableStore = false
    private var workspaceObserver: NSObjectProtocol?
    private var lastObservedBundleID = ""
    private var lastExcludedDeactivatedAt: Date?
    private var suppressedSourceBundleID: String?
    private var suppressedChangeCount: Int?
    var onChange: (() -> Void)?

    init(board: NSPasteboard = .general, defaults: UserDefaults = .standard, directory: URL? = nil,
         encryptionKey: Data? = nil, source: @escaping () -> (name: String, id: String) = {
             let app = NSWorkspace.shared.frontmostApplication
             return (app?.localizedName ?? "未知应用", app?.bundleIdentifier ?? "")
         }) {
        self.board = board; self.defaults = defaults; self.source = source; self.encryptionKey = encryptionKey
        changeCount = board.changeCount
        if let data = defaults.data(forKey: Self.settingsKey),
           let value = try? JSONDecoder().decode(ClipboardHistorySettings.self, from: data) { settings = value }
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.local.screenclip/ClipboardHistory", isDirectory: true)
        do {
            let store = try ClipboardHistoryStore(directory: self.directory, encryptionKey: encryptionKey, allowKeychainInteraction: false)
            self.store = store; configure(store, settings: settings)
            entries = store.matching("")
            tagColors = store.tagColors
            Logger(subsystem: "com.local.screenclip", category: "Clipboard").notice("Encrypted history ready")
            // The initial data is immediately searchable; expiry and writes run off the UI thread.
            enqueue(clearsPersistentError: false) { try $0.prune() }
        } catch ClipboardHistoryFailure.needsAuthorization {
            needsKeychainAuthorization = true
            persistentErrorMessage = ClipboardHistoryFailure.needsAuthorization.localizedDescription
            Logger(subsystem: "com.local.screenclip", category: "Clipboard").notice("Encrypted history deferred pending Keychain authorization")
        } catch {
            persistentErrorMessage = error.localizedDescription; settings.isRecording = false
            Logger(subsystem: "com.local.screenclip", category: "Clipboard").error("Encrypted history unavailable; error code: \((error as NSError).code)")
        }
        lastObservedBundleID = source().id
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let nextID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier ?? ""
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.isExcludedApplication(self.lastObservedBundleID) && self.lastObservedBundleID != nextID {
                    self.lastExcludedDeactivatedAt = Date()
                }
                self.lastObservedBundleID = nextID
            }
        }
    }
    deinit {
        if let workspaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver) }
    }
    var allTags: [ClipboardTagSummary] { ClipboardHistoryStore.summarizeTags(entries: entries, colors: tagColors) }
    func tagColor(for name: String) -> ClipboardTagColor {
        tagColors[name]
            ?? tagColors.first(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame })?.value
            ?? ClipboardTagColor.suggested(for: name)
    }
    func isExcludedApplication(_ bundleID: String) -> Bool {
        guard !bundleID.isEmpty else { return false }
        return settings.excludedApplications.keys.contains(where: { $0.caseInsensitiveCompare(bundleID) == .orderedSame })
    }
    /// Associates the current pasteboard write (e.g., screenshot or OCR text) with the captured source app.
    func noteInternalPasteboardWrite(sourceApplicationID: String?) {
        guard let sourceApplicationID, !sourceApplicationID.isEmpty else { return }
        suppressedSourceBundleID = sourceApplicationID
        suppressedChangeCount = board.changeCount
    }
    func matching(_ query: String) -> [ClipboardHistoryEntry] {
        entries.filter { $0.matches(query) }
    }
    func start() {
        guard timer == nil else { return }
        let next = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(next, forMode: .common); timer = next
    }
    func stop() { timer?.invalidate(); timer = nil }
    func poll() {
        if Date().timeIntervalSince(lastPrune) >= 60 {
            lastPrune = Date(); enqueue(clearsPersistentError: false) { try $0.prune() }
        }
        guard board.changeCount != changeCount else { return }
        changeCount = board.changeCount
        guard settings.isRecording, store != nil else { return }
        if let suppressedCount = suppressedChangeCount, suppressedCount == changeCount {
            let sourceID = suppressedSourceBundleID ?? ""
            suppressedChangeCount = nil; suppressedSourceBundleID = nil
            if isExcludedApplication(sourceID) { return }
        }
        let app = source()
        if isExcludedApplication(app.id) { return }
        if let leftAt = lastExcludedDeactivatedAt, Date().timeIntervalSince(leftAt) < 1.0 {
            return
        }
        guard let snapshot = ClipboardCapture.read(board) else { return }
        enqueue { _ = try $0.insert(snapshot, applicationName: app.name, applicationID: app.id) }
    }
    /// Called lazily after NSApplication.run() when the user explicitly opens Clipboard History.
    func unlockWithInteractionIfNeeded() {
        guard store == nil, needsKeychainAuthorization, !unlockingStore else { return }
        unlockingStore = true
        let directory = self.directory, key = encryptionKey, currentSettings = self.settings
        worker.async { [weak self] in
            let result = Result { () -> (ClipboardHistoryStore, [ClipboardHistoryEntry], [String: ClipboardTagColor]) in
                let opened = try ClipboardHistoryStore(directory: directory, encryptionKey: key, allowKeychainInteraction: true)
                return (opened, opened.matching(""), opened.tagColors)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.unlockingStore = false
                switch result {
                case .success(let (opened, loadedEntries, loadedColors)):
                    self.store = opened
                    self.configure(opened, settings: currentSettings)
                    self.entries = loadedEntries
                    self.tagColors = loadedColors
                    self.needsKeychainAuthorization = false
                    self.persistentErrorMessage = nil
                    self.transientErrorMessage = nil
                    self.enqueue(clearsPersistentError: false) { try $0.prune() }
                case .failure(let error):
                    self.persistentErrorMessage = error.localizedDescription
                }
                self.onChange?()
            }
        }
    }
    func updateSettings(_ value: ClipboardHistorySettings) {
        let wasRecording = settings.isRecording
        settings = value; settings.schemaVersion = 3
        settings.retentionDays = max(1, min(90, settings.retentionDays))
        settings.maximumCount = max(1, min(10_000, settings.maximumCount))
        settings.maximumBytes = max(64 * 1024 * 1024, min(2 * 1024 * 1024 * 1024, settings.maximumBytes))
        if store == nil { settings.isRecording = false }
        if wasRecording != settings.isRecording { changeCount = board.changeCount }
        if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: Self.settingsKey) }
        let updated = settings
        enqueue { store in self.configure(store, settings: updated); try store.prune() }
        onChange?()
    }
    func setRecording(_ value: Bool) { var updated = settings; updated.isRecording = value; updateSettings(updated) }

    /// The original item is read on the storage queue. Only the native pasteboard write runs on the main thread.
    func copy(_ id: UUID, plainText: Bool = false, completion: @escaping (Bool) -> Void) {
        guard let store else { completion(false); return }
        worker.async { [weak self] in
            let result = Result { try store.read(id) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { completion(false); return }
                switch result {
                case .success(let snapshot):
                    let output: ClipboardSnapshot
                    if plainText && !snapshot.text.isEmpty {
                        output = ClipboardSnapshot(items: [[.init(type: NSPasteboard.PasteboardType.string.rawValue, data: Data(snapshot.text.utf8))]])
                    } else { output = snapshot }
                    guard ClipboardCapture.write(output, to: self.board) else {
                        self.transientErrorMessage = "复制失败，请重新复制原内容。"; self.onChange?(); completion(false); return
                    }
                    self.changeCount = self.board.changeCount
                    self.lastCopiedChangeCount = self.changeCount
                    self.transientErrorMessage = nil
                    self.enqueue(clearsPersistentError: false) { try $0.touch(id) }
                    completion(true)
                case .failure:
                    self.transientErrorMessage = "这条历史未能复制，请重试或重新复制原内容。"; self.onChange?(); completion(false)
                }
            }
        }
    }
    func loadPreview(_ id: UUID, maximumPixelSize: Int = 1200, completion: @escaping (ClipboardHistoryPreview?) -> Void) {
        guard let store else { completion(nil); return }
        worker.async {
            let result: ClipboardHistoryPreview? = autoreleasepool {
                guard let snapshot = try? store.read(id) else { return nil }
                var image: CGImage?
                if let data = snapshot.imageData, let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) {
                    image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
                }
                let text = snapshot.text
                return ClipboardHistoryPreview(text: String(text.prefix(100_000)) + (text.count > 100_000 ? "\n\n预览已截短，粘贴保留完整内容。" : ""), image: image)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }
    func loadImageData(_ id: UUID, completion: @escaping (Data?) -> Void) {
        guard let store else { completion(nil); return }
        worker.async {
            let data = autoreleasepool { (try? store.read(id))?.imageData }
            DispatchQueue.main.async { completion(data) }
        }
    }
    func loadFullText(_ id: UUID, completion: @escaping (String?) -> Void) {
        guard let store else { completion(nil); return }
        worker.async {
            let text = autoreleasepool { (try? store.read(id))?.text }
            DispatchQueue.main.async { completion(text) }
        }
    }
    func setPinned(_ id: UUID, _ value: Bool) { enqueue { try $0.setPinned(id, value) } }
    func movePinned(_ id: UUID, delta: Int, within visiblePinnedIDs: [UUID]? = nil) { enqueue { try $0.movePinned(id, delta: delta, within: visiblePinnedIDs) } }
    func movePinnedToTop(_ id: UUID) { enqueue { try $0.movePinnedToTop(id) } }
    func reorderPinned(_ draggedID: UUID, before targetID: UUID) { enqueue { try $0.reorderPinned(draggedID, before: targetID) } }
    func reorderPinned(_ draggedID: UUID, after targetID: UUID) { enqueue { try $0.reorderPinned(draggedID, after: targetID) } }
    func setNote(_ note: String?, for id: UUID) { enqueue { try $0.setNote(note, for: id) } }
    func addTag(_ name: String, color: ClipboardTagColor? = nil, to id: UUID) { enqueue { try $0.addTag(name, color: color, to: id, autoPin: true) } }
    func removeTag(_ name: String, from id: UUID) { enqueue { try $0.removeTag(name, from: id) } }
    func setTagColor(_ color: ClipboardTagColor, for name: String) { enqueue { try $0.setTagColor(color, for: name) } }
    func renameTag(from oldName: String, to newName: String) { enqueue { try $0.renameTag(from: oldName, to: newName) } }
    func deleteTag(_ name: String) { enqueue { try $0.deleteTag(name) } }
    func remove(_ id: UUID) { enqueue { try $0.remove(id) } }
    func clear(includingPinned: Bool = false) {
        guard store != nil else {
            guard includingPinned else { transientErrorMessage = "历史无法载入，未删除任何记录。"; onChange?(); return }
            guard !clearingUnavailableStore else { return }
            clearingUnavailableStore = true
            pendingOperations += 1
            let directory = self.directory, key = encryptionKey
            worker.async { [weak self] in
                let result = Result { () -> ClipboardHistoryStore in
                    let actualKey = try key ?? ClipboardHistoryEncryption.keychainKey(createIfMissing: true)
                    for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                        let own = ["history.enc", "history.json"].contains(url.lastPathComponent)
                            || (["plist", "clip"].contains(url.pathExtension) && UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil)
                        if own { try FileManager.default.removeItem(at: url) }
                    }
                    return try ClipboardHistoryStore(directory: directory, encryptionKey: actualKey)
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.clearingUnavailableStore = false
                    self.pendingOperations = max(0, self.pendingOperations - 1)
                    switch result {
                    case .success(let store): self.store = store; self.entries = []; self.tagColors = [:]
                        self.persistentErrorMessage = nil; self.transientErrorMessage = nil
                        let configuration = self.settings
                        self.enqueue { self.configure($0, settings: configuration) }
                    case .failure(let error): self.persistentErrorMessage = error.localizedDescription
                    }
                    self.onChange?()
                }
            }
            return
        }
        enqueue { try $0.clear(includingPinned: includingPinned) }
        changeCount = board.changeCount
    }
    /// Used by deterministic tests and orderly app shutdown; does not capture or paste anything.
    func flush() async {
        repeat {
            await withCheckedContinuation { continuation in
                worker.async { DispatchQueue.main.async { continuation.resume() } }
            }
        } while pendingOperations > 0
    }
    nonisolated private func configure(_ store: ClipboardHistoryStore, settings: ClipboardHistorySettings) {
        store.maximumCount = max(1, min(10_000, settings.maximumCount))
        store.maximumBytes = settings.maximumBytes; store.retentionDays = max(1, min(90, settings.retentionDays))
    }
    private func enqueue(clearsPersistentError: Bool = true, _ operation: @escaping (ClipboardHistoryStore) throws -> Void) {
        guard let store else { onChange?(); return }
        pendingOperations += 1
        worker.async { [weak self] in
            let result = Result { () -> ([ClipboardHistoryEntry], [String: ClipboardTagColor]) in
                try operation(store)
                return (store.matching(""), store.tagColors)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingOperations -= 1
                switch result {
                case .success(let (entries, colors)):
                    self.entries = entries; self.tagColors = colors
                    self.transientErrorMessage = nil
                    if clearsPersistentError { self.persistentErrorMessage = nil }
                case .failure(let error):
                    if let failure = error as? ClipboardHistoryFailure, failure == .full || failure == .encryption {
                        self.persistentErrorMessage = error.localizedDescription
                    } else {
                        self.transientErrorMessage = error.localizedDescription
                    }
                }
                self.onChange?()
            }
        }
    }
}
