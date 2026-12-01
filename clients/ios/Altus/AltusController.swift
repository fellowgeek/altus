import UIKit
import Network
import QuickLook
import AVFoundation
@preconcurrency import VisionKit
import UniformTypeIdentifiers
@preconcurrency import WebKit

final class AltusController: MainViewController, QLPreviewControllerDataSource, QLPreviewControllerDelegate,
    UIDocumentPickerDelegate, UIDropInteractionDelegate, VNDocumentCameraViewControllerDelegate,
    UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    private let network = NWPathMonitor()
    private var lastPath: NWPath.Status?
    private let playback = Playback()
    private var previewURL: URL?
    private let exports = FileManager.default.temporaryDirectory.appendingPathComponent("AltusExports", isDirectory: true)

    override func viewDidLoad() {
        super.viewDidLoad()
        try? FileManager.default.removeItem(at: exports)
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.backgroundColor = .systemBackground
        webView.scrollView.backgroundColor = .systemBackground
        webView.addInteraction(UIDropInteraction(delegate: self))
        network.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                let previous = self.lastPath
                self.lastPath = path.status
                if previous != nil && previous != path.status {
                    _ = try? await self.webView.evaluateJavaScript("void window.AltusMobile?.refreshConnection()")
                }
            }
        }
        network.start(queue: DispatchQueue(label: "app.altus.connection"))
        client.onSignOut = { [weak self] in
            guard let self else { return }
            importDestination = nil
            playback.stop()
            uploads.values.forEach { $0.cancel() }
            if presentedViewController != nil { dismiss(animated: false) }
            previewURL = nil
            try? FileManager.default.removeItem(at: exports)
        }
        client.onAuthenticationExpired = { [weak self] in
            self?.webView.evaluateJavaScript("if (window.Altus?.state.user) location.reload()")
        }
        playback.changed = { [weak self] state in
            self?.webView.callAsyncJavaScript("window.AltusMobile?.audioState(state)", arguments: ["state": state], in: nil, in: .page) { _ in }
        }
        client.onSync = { [weak self] status in
            guard let self else { return }
            self.webView.callAsyncJavaScript("window.AltusMobile?.syncStatus(status, pending)", arguments: ["status": status, "pending": client.library?.hasPendingDownloads ?? false], in: nil, in: .page) { _ in }
        }
    }

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { previewURL == nil ? 0 : 1 }
    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { previewURL! as NSURL }
    func previewControllerDidDismiss(_ controller: QLPreviewController) {
        clearPreview()
    }

    private func clearPreview() {
        if let previewURL { try? FileManager.default.removeItem(at: previewURL.deletingLastPathComponent()) }
        previewURL = nil
    }

    func previewController(_ controller: QLPreviewController, editingModeFor previewItem: QLPreviewItem) -> QLPreviewItemEditingMode {
        .createCopy
    }

    func previewController(_ controller: QLPreviewController, didSaveEditedCopyOf previewItem: QLPreviewItem, at url: URL) {
        let folder = exports.appendingPathComponent(UUID().uuidString)
        let copy = folder.appendingPathComponent(url.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: copy)
            share([copy], anchor: nil, from: controller)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            let alert = UIAlertController(title: "Couldn’t share edited copy", message: error.localizedDescription, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            controller.present(alert, animated: true)
        }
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

    private func share(_ urls: [URL], anchor: LibraryRow?, from presenter: UIViewController? = nil) {
        let source = presenter?.view ?? webView!
        let sheet = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        let popover = sheet.popoverPresentationController
        popover?.sourceView = source
        let x = anchor?["x"] as? Double ?? source.bounds.midX
        let y = anchor?["y"] as? Double ?? source.bounds.midY
        popover?.sourceRect = CGRect(x: max(0, min(x, source.bounds.width)), y: max(0, min(y, source.bounds.height)), width: 1, height: 1)
        sheet.completionWithItemsHandler = { _, _, _, _ in
            for url in urls { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        }
        (presenter ?? self).present(sheet, animated: true)
    }

    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
        client.profile != nil && session.hasItemsConforming(toTypeIdentifiers: [UTType.data.identifier])
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
        UIDropProposal(operation: .copy)
    }

    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
        guard let library = client.library else { return }
        Task {
            do {
                guard let folder = try await webView.evaluateJavaScript("window.Altus.state.currentFolderId") as? Int,
                      client.library === library else { return }
                let target = SharedInbox.Destination(library: library.name, folder: folder)
                for item in session.items { try await SharedInbox.stage(item.itemProvider, destination: target) }
                _ = try? await webView.evaluateJavaScript("void window.AltusMobile.openInbox()")
            } catch {
                webView.callAsyncJavaScript("window.Altus.showToast(message, 'error')", arguments: ["message": error.localizedDescription], in: nil, in: .page) { _ in }
            }
        }
    }

    private var importDestination: SharedInbox.Destination?
    private var uploads: [String: Task<Void, Error>] = [:]
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let target = importDestination else { return }
        Task {
            do {
                try await Task.detached {
                    for url in urls { _ = try SharedInbox.stage(url, suggestedName: nil, destination: target) }
                }.value
            } catch {
                webView.callAsyncJavaScript("window.Altus.showToast(message, 'error')", arguments: ["message": error.localizedDescription], in: nil, in: .page) { _ in }
            }
            if client.library?.name == target.library {
                _ = try? await webView.evaluateJavaScript("void window.AltusMobile.openInbox()")
            } else {
                SharedInbox.discardUploads(for: target.library)
            }
        }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        importDestination = nil
        picker.dismiss(animated: true)
    }

    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        let image = info[.originalImage] as? UIImage
        finishCapture(picker) { target in
            guard let photo = image else { throw MobileError.message("The camera did not return a photo.") }
            _ = try CameraCapture.stagePhoto(photo, destination: target)
        }
    }

    func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
        importDestination = nil
        controller.dismiss(animated: true)
    }

    func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) {
        importDestination = nil
        controller.dismiss(animated: true) { self.showCaptureError(error) }
    }

    private func showCaptureError(_ error: Error) {
        webView.callAsyncJavaScript("window.Altus.showToast(message, 'error')", arguments: ["message": error.localizedDescription], in: nil, in: .page) { _ in }
    }

    func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
        finishCapture(controller) { target in
            _ = try CameraCapture.stageScan(pageCount: scan.pageCount, destination: target) { scan.imageOfPage(at: $0) }
        }
    }

    private func finishCapture(_ controller: UIViewController, stage: @escaping @Sendable (SharedInbox.Destination) throws -> Void) {
        guard presentedViewController === controller, let target = importDestination else { return }
        importDestination = nil
        controller.dismiss(animated: true) {
            Task {
                do {
                    try await Task.detached(priority: .utility) { try stage(target) }.value
                    guard self.client.library?.name == target.library else {
                        SharedInbox.discardUploads(for: target.library)
                        return
                    }
                    _ = try? await self.webView.evaluateJavaScript("void window.AltusMobile.openInbox()")
                } catch { self.showCaptureError(error) }
            }
        }
    }

    private let client = AltusSession.shared

    override func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let frame = message.frameInfo.request.url,
              frame.standardizedFileURL == Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "www")?.standardizedFileURL,
              let command = message.body as? String, command.hasPrefix("ios:altusRequest:?") else { return }
        super.userContentController(controller, didReceive: message)
    }

    @objc func altusRequest(_ parameters: [String: String]) {
        guard let id = parameters["id"], UUID(uuidString: id) != nil else { return }
        Task { @MainActor [self] in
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
                case "disconnect":
                    client.disconnect()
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
                    } catch let error as URLError where [.notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .networkConnectionLost, .timedOut, .resourceUnavailable].contains(error.code) {
                        guard fields["method"] as? String == "GET", let library = client.library, let profile = client.profile else { throw error }
                        result = ["offline": library.snapshot, "user": profile]
                    }
                case "availability":
                    result = client.library?.availability(for: fields["ids"] as? [Int] ?? []) ?? [:]
                case "transferInfo":
                    result = ["logs": client.library?.transferLogs ?? [], "pending": client.library?.hasPendingDownloads ?? false]
                case "clearLogs":
                    client.library?.clearLogs()
                    result = [:]
                case "matchIcon":
                    let accents = ["blue", "indigo", "violet", "rose", "orange", "amber", "emerald", "teal"]
                    guard let accent = fields["accent"] as? String, accents.contains(accent) else {
                        throw MobileError.message("Unknown accent color.")
                    }
                    let icon = accent == "blue" ? nil : accent.capitalized
                    let app = UIApplication.shared
                    if app.supportsAlternateIcons, app.alternateIconName != icon {
                        try await app.setAlternateIconName(icon)
                    }
                    result = [:]
                case "retryFavorites":
                    client.scheduleFavorites()
                    result = [:]
                case "readText":
                    let url = try await prepareFile(fields)
                    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                    let limit = 5 * 1024 * 1024
                    guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= limit else {
                        throw MobileError.message("Text previews are limited to 5 MB.")
                    }
                    let data = try Data(contentsOf: url, options: .mappedIfSafe)
                    let encoding: String.Encoding = data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) ? .utf16 : .utf8
                    guard let text = String(data: data, encoding: encoding) else { throw MobileError.message("Unsupported text encoding.") }
                    result = ["text": text]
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
                case "takePhoto", "scanDocument":
                    let takingPhoto = parameters["action"] == "takePhoto"
                    if takingPhoto {
                        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
                            throw MobileError.message("A camera is required to take a photo.")
                        }
                    } else if !VNDocumentCameraViewController.isSupported {
                        throw MobileError.message("Document scanning requires a supported iPhone or iPad camera.")
                    }
                    guard let library = client.library, let folder = fields["folder"] as? Int, folder >= 0 else {
                        throw MobileError.message("Open an Altus folder before using the camera.")
                    }
                    guard await AVCaptureDevice.requestAccess(for: .video) else {
                        throw MobileError.message("Allow camera access for Altus in Settings.")
                    }
                    guard client.library === library else { throw CancellationError() }
                    guard presentedViewController == nil else { throw MobileError.message("Close the open view first.") }
                    importDestination = .init(library: library.name, folder: folder)
                    if takingPhoto {
                        let camera = UIImagePickerController()
                        camera.sourceType = .camera
                        camera.mediaTypes = [UTType.image.identifier]
                        camera.cameraCaptureMode = .photo
                        camera.modalPresentationStyle = .fullScreen
                        camera.delegate = self
                        present(camera, animated: true)
                    } else {
                        let scanner = VNDocumentCameraViewController()
                        scanner.delegate = self
                        present(scanner, animated: true)
                    }
                    result = [:]
                case "pickFiles":
                    guard let library = client.library, presentedViewController == nil else { throw MobileError.message("File picker unavailable.") }
                    importDestination = .init(library: library.name, folder: OfflineLibrary.integer(fields["folder"]))
                    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
                    picker.allowsMultipleSelection = true
                    picker.delegate = self
                    present(picker, animated: true)
                    result = [:]
                case "inbox":
                    result = ["items": try SharedInbox.list(library: client.library?.name)]
                case "cancelUpload":
                    uploads[fields["id"] as? String ?? ""]?.cancel()
                    result = [:]
                case "upload", "discard":
                    let item = fields["id"] as? String ?? ""
                    guard uploads[item] == nil else { throw MobileError.message("Upload already in progress.") }
                    let url = try SharedInbox.file(item)
                    let directory = try SharedInbox.root().appendingPathComponent(item)
                    let target = try SharedInbox.destination(item)
                    if let target, target.library != client.library?.name { throw CancellationError() }
                    if parameters["action"] == "upload" {
                        let folder = target?.folder ?? OfflineLibrary.integer(fields["folder"])
                        if target != nil { try Data().write(to: directory.appendingPathComponent("attempted"), options: .atomic) }
                        let task = Task { [self] in
                            try await client.upload(url, folder: folder) { [weak self] fraction in
                                Task { @MainActor in
                                    self?.webView.callAsyncJavaScript("window.AltusMobile?.uploadProgress(id, fraction)",
                                        arguments: ["id": item, "fraction": fraction], in: nil, in: .page) { _ in }
                                }
                            }
                        }
                        uploads[item] = task
                        defer { uploads.removeValue(forKey: item) }
                        let library = client.library
                        do { try await task.value }
                        catch {
                            if library === client.library, !task.isCancelled {
                                library?.recordError("Upload · " + url.lastPathComponent, error.localizedDescription)
                            }
                            throw error
                        }
                    }
                    try FileManager.default.removeItem(at: directory)
                    result = [:]
                case "audio":
                    if fields["command"] as? String == "open" {
                        let id = OfflineLibrary.integer(fields["ID"])
                        try await playback.open(id: id, name: fields["NAME"] as? String ?? "", size: OfflineLibrary.integer(fields["SIZE"]), asset: client.audioAsset(id, file: fields))
                    } else {
                        try playback.control(fields["command"] as? String ?? "", position: fields["position"] as? Double)
                    }
                    result = playback.state
                case "preview", "export":
                    guard presentedViewController == nil else { throw MobileError.message("Close the open preview first.") }
                    let url = try await prepareFile(fields)
                    guard presentedViewController == nil else {
                        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                        throw MobileError.message("Close the open preview first.")
                    }
                    if parameters["action"] == "preview" {
                        previewURL = url
                        let preview = QLPreviewController()
                        preview.dataSource = self
                        preview.delegate = self
                        let type = UTType(filenameExtension: url.pathExtension)
                        if type?.conforms(to: .image) == true || type?.conforms(to: .movie) == true {
                            let navigation = MediaPreviewNavigation(rootViewController: preview)
                            navigation.modalPresentationStyle = .fullScreen
                            preview.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
                                self?.dismiss(animated: true) { self?.clearPreview() }
                            })
                            present(navigation, animated: true)
                        } else {
                            present(preview, animated: true)
                        }
                    } else {
                        share([url], anchor: fields["anchor"] as? LibraryRow)
                    }
                    result = [:]
                default:
                    throw MobileError.message("Unknown mobile operation.")
                }
                reply(id, result, "")
            } catch {
                if ["export", "exportMany", "preview", "readText"].contains(parameters["action"] ?? ""),
                   !(error is CancellationError) {
                    client.library?.recordError("File download", error.localizedDescription)
                }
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


private final class MediaPreviewNavigation: UINavigationController {
    override func setNavigationBarHidden(_ hidden: Bool, animated: Bool) {
        super.setNavigationBarHidden(false, animated: animated)
    }

    override func setToolbarHidden(_ hidden: Bool, animated: Bool) {
        super.setToolbarHidden(false, animated: animated)
    }
}

enum CameraCapture {
    static func stagePhoto(_ photo: UIImage, destination: SharedInbox.Destination) throws -> String {
        try stageFile(named: "Photo", extension: "jpg", destination: destination) { url in
            guard let bytes = photo.jpegData(compressionQuality: 0.92) else {
                throw MobileError.message("Could not prepare the photo for upload.")
            }
            try bytes.write(to: url, options: .completeFileProtection)
        }
    }

    static func stageScan(pageCount: Int, destination: SharedInbox.Destination? = nil, image: (Int) -> UIImage) throws -> String {
        guard pageCount > 0 else { throw MobileError.message("No pages were scanned.") }
        return try stageFile(named: "Scan", extension: "pdf", destination: destination) { url in
            let pdf = UIGraphicsPDFRenderer(bounds: .zero)
            try pdf.writePDF(to: url) { context in
                for index in 0..<pageCount {
                    autoreleasepool {
                        let page = image(index)
                        let scale = 792 / max(page.size.width, page.size.height)
                        let bounds = CGRect(x: 0, y: 0, width: page.size.width * scale, height: page.size.height * scale)
                        context.beginPage(withBounds: bounds, pageInfo: [:])
                        page.draw(in: bounds)
                    }
                }
            }
        }
    }

    private static func stageFile(named prefix: String, extension suffix: String, destination: SharedInbox.Destination?,
                                  write: (URL) throws -> Void) throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(suffix)
        defer { try? FileManager.default.removeItem(at: url) }
        try write(url)
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return try SharedInbox.stage(url, suggestedName: prefix + " " + date.string(from: Date()) + "." + suffix, destination: destination)
    }
}
