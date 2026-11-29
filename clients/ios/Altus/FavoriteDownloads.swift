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
        config.httpMaximumConnectionsPerHost = 3
        config.sessionSendsLaunchEvents = true
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()
    private var systemCompletion: (() -> Void)?

    func reconnect(completion: @escaping () -> Void) {
        systemCompletion = completion
        _ = session
    }

    private func item(for task: URLSessionTask) -> Item? {
        guard let text = task.taskDescription else { return nil }
        return try? JSONDecoder().decode(Item.self, from: Data(text.utf8))
    }

    func replace(library: String, requests: [Item: URLRequest]) async throws {
        var needed = requests
        let tasks = await session.allTasks
        try Task.checkCancellation()
        for task in tasks {
            guard let item = item(for: task), item.library == library else { continue }
            if needed.removeValue(forKey: item) == nil { task.cancel() }
        }
        for (item, request) in needed {
            let task = session.downloadTask(with: request)
            task.taskDescription = String(decoding: try JSONEncoder().encode(item), as: UTF8.self)
            task.resume()
        }
    }

    func cancel(library: String) {
        Task {
            for task in await session.allTasks where item(for: task)?.library == library { task.cancel() }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let item = item(for: downloadTask) else { return }
        do {
            guard let http = downloadTask.response as? HTTPURLResponse, http.statusCode == 200,
                  http.value(forHTTPHeaderField: "Content-Disposition")?.hasPrefix("attachment") == true,
                  try location.resourceValues(forKeys: [.fileSizeKey]).fileSize == item.size else {
                throw MobileError.message("The server did not return the complete file.")
            }
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            let destination = support.appendingPathComponent(item.library).appendingPathComponent(item.filename)
            if !FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.moveItem(at: location, to: destination)
            }
            notify(item)
        } catch { notify(item, error: error) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, let item = item(for: task), (error as? URLError)?.code != .cancelled { notify(item, error: error) }
    }

    private func notify(_ item: Item, error: Error? = nil) {
        NotificationCenter.default.post(name: Self.completed, object: item.library, userInfo: ["error": error?.localizedDescription ?? "", "id": item.id, "version": item.version])
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let completion = systemCompletion
        systemCompletion = nil
        completion?()
    }
}
