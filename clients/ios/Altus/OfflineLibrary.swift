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
    private var worker: Task<Void, Never>?
    private var dirty = false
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
        try collectDownloads()
        observeDownloads()
    }

    var name: String { root.lastPathComponent }
    var snapshot: LibraryRow {
        ["folders": folders, "files": files, "ready": Array(copies.keys), "lastScan": lastScan]
    }

    private func observeDownloads() {
        downloadObserver = NotificationCenter.default.addObserver(forName: FavoriteDownloads.completed, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, note.object as? String == self.name,
                      let id = note.userInfo?["id"] as? Int,
                      let row = self.files.first(where: { Self.integer($0["ID"]) == id }),
                      FavoriteDownloads.Item(library: self.name, row: row).version == note.userInfo?["version"] as? String else { return }
                do {
                    if let error = note.userInfo?["error"] as? String, !error.isEmpty { throw MobileError.message(error) }
                    try self.collectDownloads()
                    self.notify?(self.syncStatus)
                } catch { self.notify?("Favorite download paused: " + error.localizedDescription) }
            }
        }
    }

    private var syncStatus: String {
        let count = files.filter { row in
            let item = FavoriteDownloads.Item(library: name, row: row)
            return versions[String(item.id)] == item.version && localURL(item.id) != nil
        }.count
        return count == files.count ? "Favorites available offline" : "Downloading Favorites · \(count) of \(files.count) ready"
    }

    private func collectDownloads() throws {
        var changed = false
        for row in files {
            let item = FavoriteDownloads.Item(library: name, row: row)
            let ready = root.appendingPathComponent(item.filename)
            guard FileManager.default.fileExists(atPath: ready.path) else { continue }
            let leaf = UUID().uuidString
            // Link before committing the manifest so a retry can recover the completed transfer.
            try FileManager.default.linkItem(at: ready, to: root.appendingPathComponent(leaf))
            copies[String(item.id)] = leaf
            versions[String(item.id)] = item.version
            changed = true
        }
        if changed {
            try save()
            for row in files {
                let item = FavoriteDownloads.Item(library: name, row: row)
                try? FileManager.default.removeItem(at: root.appendingPathComponent(item.filename))
            }
            try evictUnusedCopies()
        }
    }

    deinit {
        if let downloadObserver { NotificationCenter.default.removeObserver(downloadObserver) }
    }

    func availability(for ids: [Int]) -> [String: String] {
        let requested = Set(ids)
        var states: [String: String] = [:]
        for row in files {
            let item = FavoriteDownloads.Item(library: name, row: row)
            guard requested.contains(item.id) else { continue }
            let key = String(item.id)
            states[key] = versions[key] == item.version && localURL(item.id) != nil
                ? "Available offline" : "Download pending"
        }
        return states
    }

    func purge() {
        worker?.cancel()
        FavoriteDownloads.shared.cancel(library: name)
        try? FileManager.default.removeItem(at: root)
    }

    nonisolated static func integer(_ value: Any?) -> Int {
        (value as? NSNumber)?.intValue ?? Int(value as? String ?? "") ?? 0
    }

    private func save() throws {
        let record: LibraryRow = ["files": files, "folders": folders, "copies": copies, "versions": versions, "lastScan": lastScan]
        try JSONSerialization.data(withJSONObject: record).write(to: manifest, options: .atomic)
    }

    func localURL(_ id: Int) -> URL? {
        guard let leaf = copies[String(id)], UUID(uuidString: leaf) != nil else { return nil }
        let url = root.appendingPathComponent(leaf)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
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

    func schedule(using client: AltusSession) {
        dirty = true
        guard worker == nil else { return }
        worker = Task {
            defer { worker = nil }
            while dirty && !Task.isCancelled {
                dirty = false
                do {
                    try await reconcile(using: client)
                    notify?(syncStatus)
                } catch {
                    if !Task.isCancelled { notify?("Favorite download paused: " + error.localizedDescription) }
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
        try save()
        try collectDownloads()
        var requests: [FavoriteDownloads.Item: URLRequest] = [:]
        for (id, row) in wanted {
            let item = FavoriteDownloads.Item(library: name, row: row)
            if versions[String(id)] != item.version || localURL(id) == nil {
                requests[item] = try client.favoriteRequest(id)
            }
        }
        try await FavoriteDownloads.shared.replace(library: name, requests: requests)
        try Task.checkCancellation()
        try evictUnusedCopies()
    }

    private func evictUnusedCopies() throws {
        let retained = Set(copies.values)
        let wanted = Set(files.map { FavoriteDownloads.Item(library: name, row: $0).filename })
        for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            let name = url.lastPathComponent
            let base = url.deletingPathExtension().lastPathComponent
            let orphan = UUID(uuidString: base) != nil && !retained.contains(base)
            if orphan || (name.hasPrefix("ready-") && !wanted.contains(name)) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }
}
