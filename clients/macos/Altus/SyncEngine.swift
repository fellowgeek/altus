import Foundation

enum SyncMode: String, CaseIterable { case twoWay = "Two-way", receive = "Receive only" }

struct ProgressInfo {
    var message: String
    var active = false
}

actor SyncEngine {
    let pair: Pair
    let cloud: Cloud
    let state: State
    let fm = FileManager.default
    let report: @Sendable (ProgressInfo) async -> Void
    private var remote: [String: RemoteItem]
    private var bases: [String: Base]
    private var cursor: Int
    private var epoch: String
    private var lastScan = Date.distantPast
    private var needsRetry = false
    private var downloadFailures = [String: (revision: Int, retry: Date, message: String)]()
    private var root: URL
    static var recovery: URL { State.directory.appendingPathComponent("Recovered Files") }

    private let recoveredFiles: URL
    init(pair: Pair, cloud: Cloud, directory: URL = State.directory, report: @escaping @Sendable (ProgressInfo) async -> Void) throws {
        self.pair = pair
        self.cloud = cloud
        self.report = report
        root = try pair.root()
        state = try State(pair.database, directory: directory)
        recoveredFiles = directory.appendingPathComponent("Recovered Files")
        remote = try state.read("remote", RemoteItem.self)
        bases = try state.read("base", Base.self)
        cursor = try state.read("cursor", Int.self)["value"] ?? 0
        epoch = try state.read("epoch", String.self)["value"] ?? ""
    }

    private func refresh() async throws -> Bool {
        let firstInventory = epoch.isEmpty
        var next = cursor
        var end: Int?
        var changes = [RemoteItem]()
        repeat {
            let page = try await cloud.page(after: next, until: end)
            guard page.owner == pair.owner, epoch.isEmpty || epoch == page.epoch, page.until >= next else {
                throw SyncError("The cloud library identity changed. Sync is paused to protect this folder.")
            }
            epoch = page.epoch
            end = page.until
            changes.append(contentsOf: page.items)
            if next < page.until {
                guard let last = page.items.last, last.revision > next else { throw SyncError("Incomplete server inventory.") }
                next = last.revision
            }
        } while next < (end ?? 0)
        guard next != cursor || firstInventory else { return false }
        try state.execute("BEGIN")
        do {
            for item in changes {
                try state.set("remote", item.key, item.active == 1 ? item : nil)
            }
            try state.set("epoch", "value", epoch)
            try state.set("cursor", "value", next)
            try state.execute("COMMIT")
        } catch { try? state.execute("ROLLBACK"); throw error }
        for item in changes { remote[item.key] = item.active == 1 ? item : nil }
        cursor = next
        return !changes.isEmpty
    }

    private func remember(_ base: Base?, key: String) throws {
        try state.set("base", key, base)
        bases[key] = base
    }

    private func validate(_ path: String) throws {
        for part in path.components(separatedBy: "/") {
            guard !part.isEmpty, part != ".", part != "..", !part.hasPrefix("."), !part.contains("\\"),
                  !part.contains(".."), part == part.trimmingCharacters(in: .whitespacesAndNewlines),
                  part.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw SyncError("Unsupported sync path: \(path)")
            }
        }
    }

    private func location(_ path: String) throws -> URL {
        try validate(path)
        guard try Stamp.read(root)?.identity == pair.rootID else { throw SyncError("The sync folder moved or disconnected.") }
        var url = root
        for part in path.components(separatedBy: "/") {
            guard try Stamp.read(url)?.folder == true else { throw SyncError("Folder changed during sync: \(path)") }
            url.appendPathComponent(part)
        }
        return url
    }

    private func scan() throws -> [String: Stamp] {
        var result = [String: Stamp]()
        var failure: Error?
        guard let iter = fm.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles],
                                       errorHandler: { _, err in failure = err; return false }) else { throw SyncError("Could not read the sync folder.") }
        for case let url as URL in iter {
            try Task.checkCancellation()
            let path = String(url.path.dropFirst(root.path.count + 1))
            if ignored(path) { iter.skipDescendants(); continue }
            guard let stamp = try Stamp.read(url) else { throw SyncError("The folder changed during the scan. Retrying.") }
            // Keep unsupported entries visible to reconciliation; never follow symlinks.
            result[path] = stamp
        }
        if let failure { throw failure }
        guard try Stamp.read(root)?.identity == pair.rootID else { throw SyncError("The sync folder moved or disconnected.") }
        return result
    }

    private func ignored(_ path: String) -> Bool {
        path.split(separator: "/").contains { $0.hasPrefix(".") || $0 == "Icon\r" || $0 == "Thumbs.db" || $0 == "desktop.ini" }
    }

    private func recover(_ url: URL, conflict: Bool) throws {
        let dir = conflict ? url.deletingLastPathComponent() : recoveredFiles
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let label = conflict ? "conflict" : "recovered"
        let name = url.deletingPathExtension().lastPathComponent + " (\(label) \(UUID().uuidString.prefix(8)))"
        let dest = dir.appendingPathComponent(name).appendingPathExtension(url.pathExtension)
        try fm.moveItem(at: url, to: dest)
    }

    private func preserveOrRemove(_ url: URL, base: Base, mode: SyncMode) throws {
        guard let current = try Stamp.read(url) else { return }
        if current.folder {
            if try fm.contentsOfDirectory(atPath: url.path).isEmpty { try fm.removeItem(at: url) }
            else { try recover(url, conflict: mode == .twoWay) }
        } else if current == base.stamp {
            // Trash keeps cloud deletions recoverable.
            do { try fm.trashItem(at: url, resultingItemURL: nil) }
            catch { try recover(url, conflict: false) }
        } else { try recover(url, conflict: mode == .twoWay) }
    }

    private func install(_ file: URL, item: RemoteItem, mode: SyncMode) throws {
        defer { try? fm.removeItem(at: file) }
        let url = try location(item.path)
        let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                 appropriateFor: url, create: true)
        defer { try? fm.removeItem(at: staging) }
        let ready = staging.appendingPathComponent(url.lastPathComponent)
        try fm.moveItem(at: file, to: ready)
        try Task.checkCancellation()
        if let current = try Stamp.read(url) {
            if current.type == S_IFREG && fm.contentsEqual(atPath: url.path, andPath: ready.path) &&
                (try? Stamp.read(url)) == current {
                try remember(Base(item: item, stamp: current), key: item.key)
                return
            }
            if let base = bases[item.key], base.item.path == item.path, current == base.stamp {
                guard try Stamp.read(url) == current else { throw SyncError("File changed during download: \(item.path)") }
                _ = try fm.replaceItemAt(url, withItemAt: ready)
            } else {
                try recover(url, conflict: mode == .twoWay)
                try fm.moveItem(at: ready, to: url)
            }
        } else { try fm.moveItem(at: ready, to: url) }
        guard let stamp = try Stamp.read(url) else { throw SyncError("Could not verify \(item.path).") }
        try remember(Base(item: item, stamp: stamp), key: item.key)
    }

    private func hydrate(_ files: [RemoteItem], mode: SyncMode) async throws {
        let total = files.reduce(Int64(0)) { $0 + $1.size }
        var scheduled = 0, finished = 0
        var bytes: Int64 = 0

        try await withThrowingTaskGroup(of: (RemoteItem, Result<URL, Error>).self) { group in
            while finished < files.count {
                try Task.checkCancellation()
                let limit = min(8, max(1, UserDefaults.standard.integer(forKey: "downloads")))
                while scheduled < files.count && scheduled - finished < limit {
                    let item = files[scheduled], version = epoch
                    group.addTask { [cloud] in
                        do { return (item, .success(try await cloud.download(item, epoch: version))) }
                        catch { return (item, .failure(error)) }
                    }
                    scheduled += 1
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                let count = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                let amount = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
                await report(.init(message: "Downloading \(finished + 1) of \(files.count) · \(count) of \(amount)", active: true))
                guard let (item, result) = try await group.next() else { break }
                finished += 1
                do {
                    let file = try result.get()
                    defer { try? fm.removeItem(at: file) }
                    try Task.checkCancellation()
                    try install(file, item: item, mode: mode)
                    downloadFailures[item.key] = nil
                    bytes += item.size
                } catch is CancellationError { throw CancellationError() }
                catch let error as HTTPError where error.status == 401 { throw error }
                catch {
                    downloadFailures[item.key] = (item.revision, Date().addingTimeInterval(30), "\(item.path): \(error.localizedDescription)")
                }
            }
        }

    }

    func sync(mode: SyncMode, dirty: Bool) async throws -> Bool {
        do { return try await pass(mode: mode, dirty: dirty) }
        catch let error as HTTPError where error.status == 401 || error.status == 403 {
            if error.status == 403 {
                // An expired cookie can fail CSRF before the route checks the user.
                do { _ = try await cloud.json("auth/me"); throw error }
                catch let probe as HTTPError where probe.status == 401 {}
            }
            try Task.checkCancellation()
            try await cloud.renew(owner: pair.owner)
            // Reconcile the durable baseline before issuing any further mutations.
            return try await pass(mode: mode, dirty: true)
        }
    }

    // Returns true when a subsequent pass must incorporate a directory or cloud mutation.
    func pass(mode: SyncMode, dirty: Bool) async throws -> Bool {
        root = try pair.root()
        needsRetry = needsRetry || dirty
        let changed = try await refresh()
        if !dirty && !needsRetry && !changed && Date().timeIntervalSince(lastScan) < 300 { return false }
        needsRetry = true
        let disk = try scan()
        let ordered = remote.values.filter { !ignored($0.path) }.sorted { $0.path < $1.path }
        var names = Set<String>()
        for item in ordered {
            try validate(item.path)
            guard names.insert(item.path.precomposedStringWithCanonicalMapping.lowercased()).inserted else {
                throw SyncError("Cloud names collide on this Mac: \(item.path)")
            }
        }
        let byPath = Dictionary(uniqueKeysWithValues: ordered.map { ($0.path, $0) })
        let byIdentity = Dictionary(grouping: disk.keys, by: { disk[$0]!.identity })
        let oldPaths = Set(bases.values.map { $0.item.path })
        let knownIdentities = Set(bases.values.map { $0.stamp.identity })
        func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }
        var newFolders = [String: Int]()
        func parentID(_ path: String) -> Int? {
            let dir = parent(path)
            return dir.isEmpty ? 0 : newFolders[dir] ?? byPath[dir]?.id
        }

        // On a case-insensitive volume, a different spelling can resolve to the same inode.
        for item in ordered where disk[item.path] == nil && (mode == .receive || bases[item.key]?.item.path != item.path) {
            let wanted = root.appendingPathComponent(item.path)
            guard let existing = try Stamp.read(wanted),
                  let spelling = byIdentity[existing.identity]?.first(where: { $0.caseInsensitiveCompare(item.path) == .orderedSame }),
                  parent(spelling) == parent(item.path) else { continue }
            let from = try location(spelling), to = try location(item.path)
            guard rename(from.path, to.path) == 0 else { throw SyncError("Could not restore the spelling of \(item.path).") }
            return true
        }

        // Resolve cloud tombstones from the leaves up, before a path is reused.
        var removed = false
        for (key, base) in bases.sorted(by: { $0.value.item.path.count > $1.value.item.path.count }) where remote[key] == nil {
            try Task.checkCancellation()
            if disk[base.item.path] != nil {
                try preserveOrRemove(location(base.item.path), base: base, mode: mode)
            }
            try remember(nil, key: key)
            removed = true
        }
        if removed { return true }

        // Restore a locally deleted subtree in full when a descendant changed in the cloud.
        var restoreFolders = Set<String>()
        for item in ordered where bases[item.key]?.item != item {
            var path = parent(item.path)
            while !path.isEmpty {
                if disk[path] == nil { restoreFolders.insert(path) }
                path = parent(path)
            }
        }
        for item in ordered where item.folder {
            if let local = disk[item.path], !local.folder { restoreFolders.insert(item.path) }
        }
        func restoreAncestor(_ path: String) -> Bool {
            var ancestor = path
            while !ancestor.isEmpty {
                if restoreFolders.contains(ancestor) { return true }
                ancestor = parent(ancestor)
            }
            return false
        }

        for item in ordered where item.folder {
            try Task.checkCancellation()
            if let base = bases[item.key], base.item.path != item.path,
               disk[base.item.path]?.identity == base.stamp.identity {
                if let destination = disk[item.path], destination.identity != base.stamp.identity {
                    try recover(location(item.path), conflict: mode == .twoWay)
                }
                try fm.moveItem(at: location(base.item.path), to: location(item.path))
                return true
            }
            if let current = disk[item.path], current.folder {
                if bases[item.key]?.item != item || bases[item.key]?.stamp.identity != current.identity {
                    try remember(Base(item: item, stamp: current), key: item.key)
                }
            } else if bases[item.key] == nil || bases[item.key]?.item != item || mode == .receive || restoreAncestor(item.path) {
                let url = try location(item.path)
                if try Stamp.read(url) != nil { try recover(url, conflict: mode == .twoWay) }
                try fm.createDirectory(at: url, withIntermediateDirectories: false)
                guard let created = try Stamp.read(url), created.folder else { throw SyncError("Folder changed during sync.") }
                try remember(Base(item: item, stamp: created), key: item.key)
            }
        }
        // A cloud change takes precedence over a pending local delete.
        var downloads = [RemoteItem]()
        for item in ordered where !item.folder {
            try Task.checkCancellation()
            let base = bases[item.key]
            if let base, base.item.path != item.path, let current = disk[base.item.path],
               try Stamp.read(root.appendingPathComponent(base.item.path)) != nil {
                if current == base.stamp {
                    if let destination = disk[item.path], destination.identity != current.identity {
                        try recover(location(item.path), conflict: mode == .twoWay)
                    }
                    try fm.moveItem(at: location(base.item.path), to: location(item.path))
                } else { try recover(location(base.item.path), conflict: mode == .twoWay) }
            }
            if base?.item != item || disk[item.path]?.folder == true || (mode == .receive && disk[item.path] != base?.stamp) ||
                (disk[item.path] == nil && restoreAncestor(item.path)) {
                guard try Stamp.read(root.appendingPathComponent(parent(item.path)))?.folder == true else {
                    // A local parent deletion raced a remote edit. Restore the ancestry.
                    var dir = root
                    for part in parent(item.path).split(separator: "/") {
                        dir.appendPathComponent(String(part))
                        if try Stamp.read(dir) == nil { try fm.createDirectory(at: dir, withIntermediateDirectories: false) }
                        guard try Stamp.read(dir)?.folder == true else { throw SyncError("Folder conflict at \(dir.lastPathComponent)") }
                    }
                    downloads.append(item)
                    continue
                }
                downloads.append(item)
            }
        }
        let pending = Set(downloads.map(\.key))
        downloadFailures = downloadFailures.filter { pending.contains($0.key) }
        let available = downloads.filter { item in
            guard let failure = downloadFailures[item.key] else { return true }
            return failure.revision != item.revision || failure.retry <= Date()
        }
        if !available.isEmpty {
            try await hydrate(available, mode: mode)
            return true
        }
        // Refresh after remote path changes before interpreting local absences.
        let extras = disk.keys.filter { byPath[$0] == nil }.sorted()
        if mode == .receive {
            for path in extras where try Stamp.read(root.appendingPathComponent(path)) != nil {
                try Task.checkCancellation()
                try recover(location(path), conflict: false)
            }
            if let failure = downloadFailures.values.first { throw SyncError(failure.message) }
            needsRetry = false
            lastScan = Date()
            return false
        }

        var head = cursor
        func writable() throws {
            try Task.checkCancellation()
            guard UserDefaults.standard.string(forKey: "mode") != SyncMode.receive.rawValue else { throw CancellationError() }
            guard try Stamp.read(root)?.identity == pair.rootID else { throw SyncError("The sync folder moved or disconnected.") }
        }
        for path in extras {
            try writable()
            guard let stamp = disk[path], stamp.folder, !knownIdentities.contains(stamp.identity), !oldPaths.contains(path),
                  let parent = parentID(path), try Stamp.read(location(path)) == stamp else { continue }
            try validate(path)
            await report(.init(message: "Creating \(path)", active: true))
            let (fields, receipt) = try await cloud.json("folders/", method: "POST",
                body: ["name": (path as NSString).lastPathComponent, "parent_id": parent], cursor: head, epoch: epoch)
            guard let revision = receipt, let id = (fields["folder"] as? [String: Any])?["id"] as? Int else {
                throw SyncError("Missing folder receipt.")
            }
            newFolders[path] = id
            head = revision
        }
        if !newFolders.isEmpty { return true }
        // Match renames before processing any deletes, including moves into new folders.
        for item in ordered {
            guard !pending.contains(item.key), let base = bases[item.key], disk[item.path] == nil,
                  let candidates = byIdentity[base.stamp.identity], candidates.count == 1, let path = candidates.first,
                  byPath[path] == nil, let parent = parentID(path) else { continue }
            try writable()
            try validate(path)
            guard try Stamp.read(location(path))?.identity == base.stamp.identity else { return true }
            await report(.init(message: "Moving \(path)", active: true))
            let route = item.folder ? "folders" : "files"
            let (_, receipt) = try await cloud.json("\(route)/\(item.id)", method: "PUT",
                body: ["name": (path as NSString).lastPathComponent, item.folder ? "parent_id" : "folder_id": parent],
                cursor: head, epoch: epoch)
            guard let receipt else { throw SyncError("Missing move receipt.") }
            // Advance only the path baseline for our move. Local content edits still need uploading.
            var after = head
            while after < receipt {
                let page = try await cloud.page(after: after, until: receipt)
                guard page.epoch == epoch, page.owner == pair.owner, let last = page.items.last, last.revision > after else {
                    throw SyncError("Incomplete move receipt.")
                }
                for moved in page.items where moved.active == 1 {
                    if let prior = bases[moved.key], prior.item == remote[moved.key] {
                        try remember(Base(item: moved, stamp: prior.stamp), key: moved.key)
                    }
                }
                after = last.revision
            }
            return true
        }

        var uploadErrors = [String]()
        for path in disk.keys.sorted() {
            guard let stamp = disk[path], !stamp.folder, let parent = parentID(path) else { continue }
            let item = byPath[path]
            if let item, pending.contains(item.key) || bases[item.key]?.stamp == stamp { continue }
            try writable()
            do {
                guard stamp.type == S_IFREG, item?.folder != true else { throw SyncError("Unsupported file type: \(path)") }
                let url = try location(path)
                guard try Stamp.read(url) == stamp else { return true }
                await report(.init(message: "Uploading \(path)", active: true))
                let (id, rev) = try await cloud.upload(url, folder: parent, overwrite: item != nil, cursor: head, epoch: epoch)
                head = rev
                let updated = RemoteItem(revision: rev, kind: "file", id: id, path: path, size: stamp.size, active: 1)
                try remember(Base(item: updated, stamp: stamp), key: updated.key)
            } catch is CancellationError { throw CancellationError() }
            catch let error as HTTPError where [401, 403, 412].contains(error.status) { throw error }
            catch { uploadErrors.append("\(path): \(error.localizedDescription)") }
        }
        if let failure = downloadFailures.values.first { throw SyncError(failure.message) }
        if let first = uploadErrors.first { throw SyncError(first) }
        for item in ordered.sorted(by: { $0.path.count > $1.path.count }) {
            guard !pending.contains(item.key), let base = bases[item.key], base.item == item, disk[item.path] == nil else { continue }
            try writable()
            // On a case-insensitive volume, an alternate spelling may still resolve.
            guard try Stamp.read(root.appendingPathComponent(item.path)) == nil else { continue }
            if byIdentity[base.stamp.identity] != nil { continue }
            await report(.init(message: "Deleting \(item.path)", active: true))
            let route = item.folder ? "folders" : "files"
            let (_, rev) = try await cloud.json("\(route)/\(item.id)", method: "DELETE", cursor: head, epoch: epoch)
            guard let rev else { throw SyncError("Missing delete receipt.") }
            head = rev
            try remember(nil, key: item.key)
        }
        lastScan = Date()
        needsRetry = false
        return head != cursor
    }
}
