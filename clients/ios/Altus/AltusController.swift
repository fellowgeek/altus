import UIKit
import Network
import QuickLook
import UniformTypeIdentifiers
@preconcurrency import WebKit

final class AltusController: MainViewController, QLPreviewControllerDataSource, QLPreviewControllerDelegate, UIDocumentPickerDelegate, UIDropInteractionDelegate {
    private let network = NWPathMonitor()
    private var lastPath: NWPath.Status?
    private let playback = Playback()
    private var previewURL: URL?
    private let exports = FileManager.default.temporaryDirectory.appendingPathComponent("AltusExports", isDirectory: true)

    override func viewDidLoad() {
        super.viewDidLoad()
        try? FileManager.default.removeItem(at: exports)
        webView.backgroundColor = .systemBackground
        webView.scrollView.backgroundColor = .systemBackground
        webView.addInteraction(UIDropInteraction(delegate: self))
        network.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                let previous = self.lastPath
                self.lastPath = path.status
                if previous != nil && previous != path.status {
                    self.webView.evaluateJavaScript("void window.AltusMobile?.refreshConnection()", completionHandler: nil)
                }
            }
        }
        network.start(queue: DispatchQueue(label: "app.altus.connection"))
        client.onSignOut = { [weak self] in
            guard let self else { return }
            playback.stop()
            uploads.values.forEach { $0.cancel() }
            if presentedViewController != nil { dismiss(animated: false) }
            previewURL = nil
            try? FileManager.default.removeItem(at: exports)
        }
        playback.changed = { [weak self] state in
            self?.webView.callAsyncJavaScript("window.AltusMobile?.audioState(state)", arguments: ["state": state], in: nil, in: .page) { _ in }
        }
        client.onSync = { [weak self] status in
            self?.webView.callAsyncJavaScript("window.AltusMobile?.syncStatus(status)", arguments: ["status": status], in: nil, in: .page) { _ in }
        }
    }

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { previewURL == nil ? 0 : 1 }
    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { previewURL! as NSURL }
    func previewControllerDidDismiss(_ controller: QLPreviewController) {
        if let previewURL { try? FileManager.default.removeItem(at: previewURL.deletingLastPathComponent()) }
        previewURL = nil
    }

    private func prepareFile(_ row: LibraryRow) async throws -> URL {
        let id = OfflineLibrary.integer(row["ID"])
        guard id > 0, let name = row["NAME"] as? String, name != ".", name != "..", !name.isEmpty,
              name == (name as NSString).lastPathComponent else { throw MobileError.message("Invalid file name.") }
        let folder = exports.appendingPathComponent(UUID().uuidString)
        let result = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            if let local = client.library?.localURL(id) {
                try FileManager.default.linkItem(at: local, to: result)
            } else {
                let downloaded = try await client.download(id, expectedSize: OfflineLibrary.integer(row["SIZE"]))
                try FileManager.default.moveItem(at: downloaded, to: result)
            }
            return result
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private func share(_ urls: [URL], anchor: LibraryRow?) {
        let sheet = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        let popover = sheet.popoverPresentationController
        popover?.sourceView = webView
        let x = anchor?["x"] as? Double ?? webView.bounds.midX
        let y = anchor?["y"] as? Double ?? webView.bounds.midY
        popover?.sourceRect = CGRect(x: max(0, min(x, webView.bounds.width)), y: max(0, min(y, webView.bounds.height)), width: 1, height: 1)
        sheet.completionWithItemsHandler = { _, _, _, _ in
            for url in urls { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        }
        present(sheet, animated: true)
    }

    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
        client.profile != nil && session.hasItemsConforming(toTypeIdentifiers: [UTType.data.identifier])
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
        UIDropProposal(operation: .copy)
    }

    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
        Task {
            do {
                for item in session.items { try await SharedInbox.stage(item.itemProvider) }
                webView.evaluateJavaScript("void window.AltusMobile.openInbox()", completionHandler: nil)
            } catch {
                webView.callAsyncJavaScript("window.Altus.showToast(message, 'error')", arguments: ["message": error.localizedDescription], in: nil, in: .page) { _ in }
            }
        }
    }

    private var uploads: [String: Task<Void, Error>] = [:]
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        Task {
            do {
                try await Task.detached {
                    for url in urls { _ = try SharedInbox.stage(url, suggestedName: nil) }
                }.value
                webView.evaluateJavaScript("void window.AltusMobile.openInbox()", completionHandler: nil)
            } catch {
                webView.callAsyncJavaScript("window.Altus.showToast(message, 'error')", arguments: ["message": error.localizedDescription], in: nil, in: .page) { _ in }
            }
        }
    }

    private let client = AltusSession()

    override func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let frame = message.frameInfo.request.url,
              frame.standardizedFileURL == Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "www")?.standardizedFileURL,
              let command = message.body as? String, command.hasPrefix("ios:altusRequest:?") else { return }
        super.userContentController(controller, didReceive: message)
    }

    @objc func altusRequest(_ parameters: [String: String]) {
        guard let id = parameters["id"], UUID(uuidString: id) != nil else { return }
        Task { @MainActor in
            do {
                let bytes = Data((parameters["payload"] ?? "{}").utf8)
                let fields = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] ?? [:]
                let result: [String: Any]
                if client.faceIDLocked && !["state", "unlockFaceID", "passwordInstead"].contains(parameters["action"] ?? "") {
                    throw MobileError.message("Unlock Altus to continue.")
                }
                switch parameters["action"] {
                case "state":
                    result = ["server": client.server?.absoluteString ?? "", "locked": client.faceIDLocked]
                case "unlockFaceID":
                    try await client.unlockFaceID()
                    result = [:]
                case "passwordInstead":
                    if client.faceIDLocked { client.clearSession() }
                    result = [:]
                case "connect":
                    try await client.connect(fields["address"] as? String ?? "")
                    result = [:]
                case "api":
                    do {
                        result = try await client.api(fields)
                        if let path = fields["path"] as? String,
                           ["/api/v1/auth/login", "/api/v1/auth/verify"].contains(path),
                           result["status"] as? Int == 200,
                           let body = result["body"] as? LibraryRow, let data = body["data"] as? LibraryRow,
                           data["user"] is LibraryRow, client.canOfferFaceID {
                            offerFaceID()
                        }
                    } catch let error as URLError where [.notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .networkConnectionLost, .timedOut].contains(error.code) {
                        guard fields["method"] as? String == "GET", let library = client.library, let profile = client.profile else { throw error }
                        result = ["offline": library.snapshot, "user": profile]
                    }
                case "availability":
                    result = client.library?.availability(for: fields["ids"] as? [Int] ?? []) ?? [:]
                case "retryFavorites":
                    client.scheduleFavorites()
                    result = [:]
                case "thumbnail":
                    result = ["src": try await client.thumbnail(OfflineLibrary.integer(fields["id"]))]
                case "exportMany":
                    guard presentedViewController == nil, let rows = fields["files"] as? [LibraryRow], !rows.isEmpty else { throw MobileError.message("Select files to export.") }
                    var urls: [URL] = []
                    do {
                        if fields["offline"] as? Bool == true {
                            for row in rows { urls.append(try await prepareFile(row)) }
                        } else {
                            let archive = try await client.archive(rows.map { OfflineLibrary.integer($0["ID"]) })
                            let folder = exports.appendingPathComponent(UUID().uuidString)
                            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                            let zip = folder.appendingPathComponent("Altus files.zip")
                            try FileManager.default.moveItem(at: archive, to: zip)
                            urls.append(zip)
                        }
                        share(urls, anchor: fields["anchor"] as? LibraryRow)
                    } catch {
                        for url in urls { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                        throw error
                    }
                    result = [:]
                case "pickFiles":
                    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
                    picker.allowsMultipleSelection = true
                    picker.delegate = self
                    present(picker, animated: true)
                    result = [:]
                case "inbox":
                    result = ["items": try SharedInbox.list()]
                case "cancelUpload":
                    uploads[fields["id"] as? String ?? ""]?.cancel()
                    result = [:]
                case "upload", "discard":
                    let item = fields["id"] as? String ?? ""
                    guard uploads[item] == nil else { throw MobileError.message("Upload already in progress.") }
                    let url = try SharedInbox.file(item)
                    if parameters["action"] == "upload" {
                        let folder = OfflineLibrary.integer(fields["folder"])
                        let task = Task {
                            try await client.upload(url, folder: folder) { [weak self] fraction in
                                Task { @MainActor in
                                    self?.webView.callAsyncJavaScript("window.AltusMobile?.uploadProgress(id, fraction)",
                                        arguments: ["id": item, "fraction": fraction], in: nil, in: .page) { _ in }
                                }
                            }
                        }
                        uploads[item] = task
                        defer { uploads.removeValue(forKey: item) }
                        try await task.value
                    }
                    try FileManager.default.removeItem(at: url.deletingLastPathComponent())
                    result = [:]
                case "audio":
                    if fields["command"] as? String == "open" {
                        let id = OfflineLibrary.integer(fields["ID"])
                        try playback.open(id: id, name: fields["NAME"] as? String ?? "", asset: client.audioAsset(id, file: fields))
                    } else {
                        try playback.control(fields["command"] as? String ?? "", position: fields["position"] as? Double)
                    }
                    result = playback.state
                case "preview", "export":
                    guard presentedViewController == nil else { throw MobileError.message("Close the open preview first.") }
                    let url = try await prepareFile(fields)
                    if parameters["action"] == "preview" {
                        previewURL = url
                        let preview = QLPreviewController()
                        preview.dataSource = self
                        preview.delegate = self
                        present(preview, animated: true)
                    } else {
                        share([url], anchor: fields["anchor"] as? LibraryRow)
                    }
                    result = [:]
                default:
                    throw MobileError.message("Unknown mobile operation.")
                }
                reply(id, result, "")
            } catch {
                reply(id, [:], error.localizedDescription)
            }
        }
    }

    private func offerFaceID() {
        let alert = UIAlertController(title: "Use Face ID for Altus?",
                                      message: "Unlock your saved session with Face ID the next time you open Altus.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Not Now", style: .cancel))
        alert.addAction(UIAlertAction(title: "Use Face ID", style: .default) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                do { try await self.client.enableFaceID() }
                catch {
                    let notice = UIAlertController(title: "Face ID was not enabled", message: error.localizedDescription, preferredStyle: .alert)
                    notice.addAction(UIAlertAction(title: "OK", style: .default))
                    self.present(notice, animated: true)
                }
            }
        })
        present(alert, animated: true)
    }

    private func reply(_ id: String, _ result: [String: Any], _ error: String) {
        webView.callAsyncJavaScript("window.altusBridgeReply(id, result, error)", arguments: ["id": id, "result": result, "error": error], in: nil, in: .page) { _ in }
    }
}
