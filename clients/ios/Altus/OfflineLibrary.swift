import Foundation

typealias LibraryRow = [String: Any]

@MainActor
final class OfflineLibrary {
    private let root: URL
    private let manifest: URL
    private var folders: [LibraryRow] = []
    private var files: [LibraryRow] = []
    private var lastScan: TimeInterval = 0
    private var copies: [String: String] = [:]
    private var versions: [String: String] = [:]
    private var items: [Int: FavoriteDownloads.Item] = [:]
    private var fileOffsets: [Int: Int] = [:]
    private var available: Set<Int> = []
    private var failed: Set<Int> = []
    private var worker: Task<Void, Never>?
    private var dirty = false
    private var hasReconciled = false
    private var downloadObserver: NSObjectProtocol?
    var notify: ((String) -> Void)?

    init() throws {
        let manager = FileManager.default
        var directory = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Favorites-" + UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        root = directory
        manifest = root.appendingPathComponent("library.json")
        observeDownloads()
    }

    init(restoring name: String) throws {
        guard name.hasPrefix("Favorites-"), UUID(uuidString: String(name.dropFirst(10))) != nil else {
            throw MobileError.message("Invalid offline library.")
        }
        root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent(name)
        manifest = root.appendingPathComponent("library.json")
        if FileManager.default.fileExists(atPath: manifest.path) {
            let contents = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? LibraryRow
            folders = contents?["folders"] as? [LibraryRow] ?? []
            lastScan = contents?["lastScan"] as? TimeInterval ?? 0
            files = contents?["files"] as? [LibraryRow] ?? []
            copies = contents?["copies"] as? [String: String] ?? [:]
            versions = contents?["versions"] as? [String: String] ?? [:]
        }
        try indexCopies()
        observeDownloads()
    }

    var hasPendingDownloads: Bool { available.count < items.count || scanFailed }
    private var scanFailed = false
    private var logKey: String { "transfer-log-" + name }
    private var storedLogs: [LibraryRow] { UserDefaults.standard.array(forKey: logKey) as? [LibraryRow] ?? [] }

    var transferLogs: [LibraryRow] {
        storedLogs.map { entry in
            // Earlier releases stored only the file ID in the operation label.
            let prefix = "Favorite download · #"
            guard entry["filePath"] == nil, let operation = entry["operation"] as? String,
                  operation.hasPrefix(prefix), let id = Int(operation.dropFirst(prefix.count)),
                  let offset = fileOffsets[id] else { return entry }
            var enriched = entry
            enriched.merge(logFileDetails(files[offset])) { original, _ in original }
            enriched["currentDetails"] = true
            return enriched
        }
    }

    private func logFileDetails(_ row: LibraryRow) -> LibraryRow {
        var details: LibraryRow = [:]
        details["filePath"] = row["PATH"] as? String ?? row["NAME"] as? String
        if let size = row["SIZE"] { details["fileSize"] = Self.integer(size) }
        return details
    }

    func recordError(_ operation: String, _ message: String, file: LibraryRow? = nil) {
        var entries = Array(storedLogs.prefix(99))
        var entry: LibraryRow = ["operation": operation, "message": String(message.prefix(500)),
                                 "time": Date().timeIntervalSince1970]
        if let file { entry.merge(logFileDetails(file)) { original, _ in original } }
        entries.insert(entry, at: 0)
        UserDefaults.standard.set(entries, forKey: logKey)
    }

    func clearLogs() { UserDefaults.standard.removeObject(forKey: logKey) }

    var name: String { root.lastPathComponent }
    var snapshot: LibraryRow {
        ["folders": folders, "files": files, "ready": Array(copies.keys), "lastScan": lastScan]
    }

    private func observeDownloads() {
        downloadObserver = NotificationCenter.default.addObserver(forName: FavoriteDownloads.completed, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, note.object as? String == self.name,
                      let id = note.userInfo?["id"] as? Int,
                      let item = self.items[id], item.version == note.userInfo?["version"] as? String else { return }
                if let error = note.userInfo?["error"] as? String, !error.isEmpty {
                    self.recordError("Favorite download · #\(id)", error, file: self.fileOffsets[id].map { self.files[$0] })
                    self.failed.insert(id)
                } else {
                    // The completed transfer is already atomically installed under its versioned name.
                    self.copies[String(id)] = item.filename
                    self.versions[String(id)] = item.version
                    self.available.insert(id)
                    self.failed.remove(id)
                }
                self.notify?(self.syncStatus)
            }
        }
    }

    private var syncStatus: String {
        if !failed.isEmpty { return "Favorite download paused: \(failed.count) need retry · \(available.count) of \(items.count) ready" }
        return available.count == items.count ? "Favorites available offline" : "Downloading Favorites · \(available.count) of \(items.count) ready"
    }

    private func indexCopies() throws {
        let entries = Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
        items.removeAll(keepingCapacity: true)
        available.removeAll(keepingCapacity: true)
        fileOffsets.removeAll(keepingCapacity: true)
        for (offset, row) in files.enumerated() {
            let item = FavoriteDownloads.Item(library: name, row: row)
            let key = String(item.id)
            items[item.id] = item
            fileOffsets[item.id] = offset
            if entries.contains(item.filename) {
                copies[key] = item.filename
                versions[key] = item.version
            }
            if let leaf = copies[key], entries.contains(leaf),
               leaf == item.filename || UUID(uuidString: leaf) != nil {
                if versions[key] == item.version { available.insert(item.id) }
            } else {
                copies.removeValue(forKey: key)
                versions.removeValue(forKey: key)
            }
        }
    }

    deinit {
        if let downloadObserver { NotificationCenter.default.removeObserver(downloadObserver) }
    }

    func availability(for ids: [Int]) -> [String: String] {
        var states: [String: String] = [:]
        for id in ids where items[id] != nil {
            states[String(id)] = available.contains(id) ? "Available offline" : "Download pending"
        }
        return states
    }

    func purge() {
        clearLogs()
        SharedInbox.discardUploads(for: name)
        worker?.cancel()
        FavoriteDownloads.shared.cancel(library: name)
        try? FileManager.default.removeItem(at: root)
    }

    nonisolated static func integer(_ value: Any?) -> Int {
        (value as? NSNumber)?.intValue ?? Int(value as? String ?? "") ?? 0
    }

    private func save() async throws {
        let record: LibraryRow = ["files": files, "folders": folders, "copies": copies, "versions": versions, "lastScan": lastScan]
        let destination = manifest
        try await Task.detached(priority: .utility) {
            try JSONSerialization.data(withJSONObject: record).write(to: destination, options: .atomic)
        }.value
    }

    func localURL(_ id: Int) -> URL? {
        guard let leaf = copies[String(id)], UUID(uuidString: leaf) != nil || leaf == items[id]?.filename else { return nil }
        let url = root.appendingPathComponent(leaf)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func localURL(for row: LibraryRow) -> URL? {
        let item = FavoriteDownloads.Item(library: name, row: row)
        guard versions[String(item.id)] == item.version, let url = localURL(item.id),
              (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == item.size else { return nil }
        return url
    }

    func audioURL(_ id: Int, extension suffix: String) throws -> URL? {
        guard let bytes = localURL(id) else { return nil }
        guard suffix.range(of: #"^[a-zA-Z0-9]{1,12}$"#, options: .regularExpression) != nil else {
            throw MobileError.message("Unknown audio format.")
        }
        // AVFoundation uses the extension to select a decoder for local assets.
        let playable = bytes.appendingPathExtension(suffix)
        if !FileManager.default.fileExists(atPath: playable.path) {
            try FileManager.default.linkItem(at: bytes, to: playable)
        }
        return playable
    }

    func schedule(using client: AltusSession, accountRefresh: Bool = false) {
        if accountRefresh && (worker != nil || (hasReconciled && failed.isEmpty && Date().timeIntervalSince1970 - lastScan < 60)) {
            return
        }
        dirty = true
        guard worker == nil else { return }
        worker = Task(priority: .utility) {
            defer { worker = nil }
            // Let the first library screen load before fetching the recursive Favorites listing.
            try? await Task.sleep(for: .seconds(2))
            while dirty && !Task.isCancelled {
                dirty = false
                do {
                    try await reconcile(using: client)
                    scanFailed = false
                    hasReconciled = true
                    notify?(syncStatus)
                } catch {
                    if !Task.isCancelled {
                        scanFailed = true
                        recordError("Favorites", error.localizedDescription)
                        notify?("Favorite download paused: " + error.localizedDescription)
                    }
                }
            }
        }
    }

    private func reconcile(using client: AltusSession) async throws {
        let tree = try await client.list("folders?all=1", key: "folders")
        let starred = try await client.list("files?favorites=1", key: "files")
        let children = Dictionary(grouping: tree) { Self.integer($0["PARENT_ID"]) }
        var queue = tree.filter { Self.integer($0["IS_FAVORITE"]) == 1 }
        var wanted: [Int: LibraryRow] = [:]
        for row in starred { wanted[Self.integer(row["ID"])] = row }
        var selected = Set<Int>()
        while let row = queue.popLast() {
            try Task.checkCancellation()
            let id = Self.integer(row["ID"])
            guard id > 0, selected.insert(id).inserted else { continue }
            if selected.count.isMultiple(of: 8) { try await Task.sleep(for: .milliseconds(250)) }
            queue += children[id] ?? []
            for file in try await client.list("files?folder_id=" + String(id), key: "files") {
                wanted[Self.integer(file["ID"])] = file
            }
        }
        try Task.checkCancellation()
        // Keep ancestors for offline navigation to a directly starred nested file.
        let parents = Dictionary(tree.map { (Self.integer($0["ID"]), Self.integer($0["PARENT_ID"])) }, uniquingKeysWith: { first, _ in first })
        let ancestry = selected.compactMap { parents[$0] } + wanted.values.map { Self.integer($0["FOLDER_ID"]) }
        for id in ancestry {
            var next = id
            while next > 0, selected.insert(next).inserted { next = parents[next] ?? 0 }
        }
        folders = tree.filter { selected.contains(Self.integer($0["ID"])) }
        files = Array(wanted.values)
        lastScan = Date().timeIntervalSince1970
        copies = copies.filter { wanted[Int($0.key) ?? 0] != nil }
        versions = versions.filter { copies[$0.key] != nil }
        try indexCopies()
        failed.removeAll()
        try await save()
        try Task.checkCancellation()
        try await submitMissing(using: client)
        try Task.checkCancellation()
        try evictUnusedCopies()
    }

    func submitMissing(using client: AltusSession) async throws {
        let missing = Set(items.values.filter { !available.contains($0.id) })
        if !missing.isEmpty {
            try await client.prepareSession()
            guard client.library === self else { throw CancellationError() }
        }
        try await FavoriteDownloads.shared.replace(library: name, items: missing) { [weak client, weak self] item in
            guard let self, let client, client.library === self else { throw CancellationError() }
            guard self.items[item.id] == item, !self.available.contains(item.id) else { return nil }
            return try client.favoriteRequest(item.id)
        }
    }

    private func evictUnusedCopies() throws {
        let retained = Set(copies.values)
        let wanted = Set(items.values.map(\.filename))
        for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            let name = url.lastPathComponent
            let base = url.deletingPathExtension().lastPathComponent
            let orphan = UUID(uuidString: base) != nil && !retained.contains(base)
            if orphan || (name.hasPrefix("ready-") && !wanted.contains(base)) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }
}
