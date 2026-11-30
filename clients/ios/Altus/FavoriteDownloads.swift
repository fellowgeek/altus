import Foundation

/// One system-managed transfer session survives suspension and process relaunch.
@MainActor
final class FavoriteDownloads: NSObject, @preconcurrency URLSessionDownloadDelegate {
    static let shared = FavoriteDownloads()
    static let identifier = "app.altus.cloud.favorites"
    static let completed = Notification.Name("AltusFavoriteDownloadCompleted")

    struct Item: Codable, Hashable {
        let library: String
        let id: Int
        let size: Int
        let mtime: Int

        var version: String { "\(mtime)-\(size)" }
        var filename: String { "ready-\(id)-\(version)" }

        init(library: String, row: LibraryRow) {
            self.library = library
            id = OfflineLibrary.integer(row["ID"])
            size = OfflineLibrary.integer(row["SIZE"])
            mtime = OfflineLibrary.integer(row["MTIME"])
        }
    }

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpMaximumConnectionsPerHost = 2
        config.sessionSendsLaunchEvents = true
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()
    private var restoringQueue = false
    private var recoveringTasks = 0
    private var eventsFinished = false
    private var systemCompletion: (() -> Void)?

    func reconnect(completion: @escaping () -> Void) {
        systemCompletion = completion
        eventsFinished = false
        let client = AltusSession.shared
        _ = session
        guard let library = client.library, queues[library.name] == nil else { return }
        restoringQueue = true
        Task {
            do { try await library.submitMissing(using: client) }
            catch { library.notify?("Favorite download paused: " + error.localizedDescription) }
            restoringQueue = false
            finishBackgroundEventsIfReady()
        }
    }

    private func item(for task: URLSessionTask) -> Item? {
        guard let text = task.taskDescription else { return nil }
        return try? JSONDecoder().decode(Item.self, from: Data(text.utf8))
    }

    // Only the current batch is handed to the system. Large libraries keep lightweight
    // descriptors in memory instead of thousands of live tasks and credential headers.
    static let batchSize = 2
    static let batchPause: TimeInterval = 10
    @MainActor private final class Queue {
        var pending: [Item] = []
        var active: Set<Int> = []
        var retriedAuthentication: Set<Item> = []
        var retries: [Item] = []
        var retryCount: [Item: Int] = [:]
        var notBefore = Date().addingTimeInterval(FavoriteDownloads.batchPause)
        let request: (Item) throws -> URLRequest?

        init(request: @escaping (Item) throws -> URLRequest?) {
            self.request = request
        }
    }
    private var queues: [String: Queue] = [:]

    func replace(library: String, items: Set<Item>, request: @escaping (Item) throws -> URLRequest?) async throws {
        let queue = Queue(request: request)
        if let previous = queues[library] { queue.notBefore = previous.notBefore }
        queues[library] = queue
        let tasks = await session.allTasks
        try Task.checkCancellation()
        guard queues[library] === queue else { return }
        var pending = items
        for task in tasks.sorted(by: { $0.taskIdentifier < $1.taskIdentifier }) {
            guard let item = item(for: task), item.library == library,
                  task.state != .completed && task.state != .canceling else { continue }
            guard queue.active.count < Self.batchSize, pending.remove(item) != nil else {
                task.cancel()
                continue
            }
            queue.active.insert(task.taskIdentifier)
        }
        // Pop from the end in stable ID order, including across reconciliations.
        queue.pending = pending.sorted { $0.id > $1.id }
        submitBatch(queue)
    }

    private func submitBatch(_ queue: Queue) {
        guard queue.active.isEmpty else { return }
        if queue.pending.isEmpty && !queue.retries.isEmpty {
            queue.pending = queue.retries.reversed()
            queue.retries.removeAll(keepingCapacity: true)
        }
        while queue.active.count < Self.batchSize {
            guard let item = queue.pending.popLast() else { break }
            do {
                guard let request = try queue.request(item) else { continue }
                let description = String(decoding: try JSONEncoder().encode(item), as: UTF8.self)
                let task = session.downloadTask(with: request)
                task.taskDescription = description
                task.priority = URLSessionTask.lowPriority
                task.earliestBeginDate = queue.notBefore
                queue.active.insert(task.taskIdentifier)
                task.resume()
            } catch {
                notify(item, error: error)
                return
            }
        }
    }

    func cancel(library: String) {
        queues.removeValue(forKey: library)
        Task {
            for task in await session.allTasks where item(for: task)?.library == library { task.cancel() }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let item = item(for: downloadTask) else { return }
        do {
            guard let http = downloadTask.response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            // Complete the task before retrying it with a renewed session.
            if http.statusCode == 401 { return }
            if [408, 429].contains(http.statusCode) || (500..<600).contains(http.statusCode) {
                throw URLError(.resourceUnavailable)
            }
            guard http.statusCode == 200 else {
                throw MobileError.message("The server returned HTTP \(http.statusCode).")
            }
            guard http.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().hasPrefix("attachment") == true else {
                throw MobileError.message("The server response did not identify the download as a file attachment.")
            }
            let received = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard let received else { throw MobileError.message("Could not read the downloaded file size.") }
            guard received == item.size else {
                throw MobileError.message("Received \(received.formatted()) bytes. Expected \(item.size.formatted()) bytes.")
            }
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            let destination = support.appendingPathComponent(item.library).appendingPathComponent(item.filename)
            if !FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.moveItem(at: location, to: destination)
            }
            notify(item)
        } catch { handleFailure(item, task: downloadTask, error: error) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let item = item(for: task) else { return }
        if let error, (error as? URLError)?.code != .cancelled { handleFailure(item, task: task, error: error) }
        guard let queue = queues[item.library], queue.active.contains(task.taskIdentifier) else { return }
        let unauthorized = (task.response as? HTTPURLResponse)?.statusCode == 401
        if error == nil && unauthorized {
            let client = AltusSession.shared
            if let request = task.originalRequest, client.library?.name == item.library,
               queue.retriedAuthentication.insert(item).inserted {
                recoveringTasks += 1
                Task {
                    defer {
                        finish(task, item: item, queue: queue)
                        recoveringTasks -= 1
                        finishBackgroundEventsIfReady()
                    }
                    do {
                        guard queues[item.library] === queue, client.library?.name == item.library else { return }
                        if try await client.recoverSession(for: request, status: 401) { queue.retries.append(item) }
                    } catch { notify(item, error: error) }
                }
                return
            }
            notify(item, error: MobileError.message("The server could not authorize this download."))
        }
        finish(task, item: item, queue: queue)
    }

    private func finish(_ task: URLSessionTask, item: Item, queue: Queue) {
        guard queues[item.library] === queue, queue.active.remove(task.taskIdentifier) != nil,
              queue.active.isEmpty else { return }
        queue.notBefore = Date().addingTimeInterval(Self.batchPause)
        submitBatch(queue)
    }

    private func handleFailure(_ item: Item, task: URLSessionTask, error: Error) {
        if let code = (error as? URLError)?.code,
           [.networkConnectionLost, .notConnectedToInternet, .timedOut, .cannotConnectToHost,
            .cannotFindHost, .dnsLookupFailed, .resourceUnavailable].contains(code),
           let queue = queues[item.library], queue.active.contains(task.taskIdentifier),
           queue.retryCount[item, default: 0] < 3 {
            queue.retryCount[item, default: 0] += 1
            queue.retries.append(item)
        } else {
            notify(item, error: error)
        }
    }

    private func notify(_ item: Item, error: Error? = nil) {
        NotificationCenter.default.post(name: Self.completed, object: item.library, userInfo: ["error": error?.localizedDescription ?? "", "id": item.id, "version": item.version])
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        eventsFinished = true
        finishBackgroundEventsIfReady()
    }

    private func finishBackgroundEventsIfReady() {
        guard eventsFinished && !restoringQueue && recoveringTasks == 0 else { return }
        let completion = systemCompletion
        systemCompletion = nil
        completion?()
    }
}
