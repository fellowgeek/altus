import Foundation
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import UIKit
import Security
import LocalAuthentication

enum MobileError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

private final class RedirectPolicy: NSObject, URLSessionTaskDelegate {
    private let progress: (@Sendable (Double) -> Void)?
    init(progress: (@Sendable (Double) -> Void)? = nil) { self.progress = progress }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        if totalBytesExpectedToSend > 0 { progress?(Double(totalBytesSent) / Double(totalBytesExpectedToSend)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class AltusSession {
    static let shared = AltusSession()
    private(set) var server = UserDefaults.standard.url(forKey: "altus.server")
    private(set) var library: OfflineLibrary?
    private(set) var profile: LibraryRow?
    private var generation = UUID()
    var onSignOut: (() -> Void)?
    var onSync: ((String) -> Void)?
    private var csrf = ""
    private let session: URLSession
    private var cookies: [HTTPCookie] = []
    private let key: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "Altus authenticated session"
    ]

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: RedirectPolicy(), delegateQueue: nil)
        if !faceIDLocked { try? restore(key) }
    }

    private let faceIDLibraryKey = "altus.faceID.library"
    private var biometricContext: LAContext?
    private var biometricKey: [String: Any] {
        var query = key
        query[kSecAttrService as String] = "Altus Face ID session"
        return query
    }

    var faceIDLocked: Bool {
        UserDefaults.standard.string(forKey: faceIDLibraryKey) != nil && biometricContext == nil
    }

    var canOfferFaceID: Bool {
        let context = LAContext()
        return profile != nil && biometricContext == nil && !faceIDLocked &&
            context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) &&
            context.biometryType == .faceID
    }

    private func authenticateFace(reason: String) async throws -> LAContext {
        let context = LAContext()
        context.localizedFallbackTitle = ""
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil),
              context.biometryType == .faceID else {
            throw MobileError.message("Face ID is unavailable. Try again or sign in with your password.")
        }
        _ = try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason)
        return context
    }

    func enableFaceID() async throws {
        guard canOfferFaceID, let library else { throw MobileError.message("Face ID is unavailable.") }
        let scope = generation
        let context = try await authenticateFace(reason: "Protect your saved Altus session.")
        guard scope == generation, self.library === library else { throw CancellationError() }
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                                                           .biometryCurrentSet, nil) else {
            throw MobileError.message("Could not protect this session with Face ID.")
        }
        var item = biometricKey
        item[kSecAttrAccessControl as String] = access
        item[kSecUseAuthenticationContext as String] = context
        item[kSecValueData as String] = try sessionData()
        // A reinstall can leave a biometric item from an earlier app container.
        SecItemDelete(biometricKey as CFDictionary)
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
            throw MobileError.message("Could not enable Face ID in Keychain.")
        }
        guard SecItemDelete(key as CFDictionary) == errSecSuccess else {
            SecItemDelete(biometricKey as CFDictionary)
            throw MobileError.message("Could not finish enabling Face ID.")
        }
        UserDefaults.standard.set(library.name, forKey: faceIDLibraryKey)
        biometricContext = context
    }

    func unlockFaceID() async throws {
        guard faceIDLocked else { return }
        let scope = generation
        let context = try await authenticateFace(reason: "Unlock your saved Altus session.")
        guard scope == generation, faceIDLocked else { throw CancellationError() }
        var query = biometricKey
        query[kSecUseAuthenticationContext as String] = context
        try restore(query)
        biometricContext = context
    }

    private func restore(_ lookup: [String: Any]) throws {
        var query = lookup
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let record = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              record["server"] as? String == server?.absoluteString,
              let rows = record["cookies"] as? [[String: Any]] else {
            throw MobileError.message("This saved session is unavailable. Sign in with your password.")
        }
        profile = record["profile"] as? LibraryRow
        if let name = record["library"] as? String { library = try? OfflineLibrary(restoring: name) }
        cookies = rows.compactMap { row in
            HTTPCookie(properties: Dictionary(uniqueKeysWithValues: row.map { (HTTPCookiePropertyKey(rawValue: $0.key), $0.value) }))
        }
    }

    private func sessionData() throws -> Data {
        let rows = cookies.compactMap { cookie in cookie.properties.map {
            Dictionary(uniqueKeysWithValues: $0.map { ($0.key.rawValue, $0.value) })
        }}
        return try PropertyListSerialization.data(fromPropertyList: ["server": server?.absoluteString ?? "", "cookies": rows, "profile": profile ?? [:], "library": library?.name ?? ""], format: .binary, options: 0)
    }

    private func persist() throws {
        let bytes = try sessionData()
        if let context = biometricContext {
            var query = biometricKey
            query[kSecUseAuthenticationContext as String] = context
            guard SecItemUpdate(query as CFDictionary, [kSecValueData as String: bytes] as CFDictionary) == errSecSuccess else {
                throw MobileError.message("Could not update the protected session.")
            }
            return
        }
        let attributes: [String: Any] = [kSecValueData as String: bytes, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var result = SecItemUpdate(key as CFDictionary, attributes as CFDictionary)
        if result == errSecItemNotFound {
            result = SecItemAdd(key.merging(attributes) { _, value in value } as CFDictionary, nil)
        }
        guard result == errSecSuccess else { throw MobileError.message("Could not save the session in Keychain.") }
    }

    func connect(_ address: String) async throws {
        let value = address.contains("://") ? address : "https://" + address
        guard let url = URL(string: value), url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
            throw MobileError.message("Enter an HTTPS address for your Altus server.")
        }
        let request = URLRequest(url: url.appendingPathComponent("api/v1/auth/csrfToken"))
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fields = envelope["data"] as? [String: Any], fields["csrf_token"] is String else {
            throw MobileError.message("This address did not return an Altus API response.")
        }
        clearSession()
        server = url
        UserDefaults.standard.set(url, forKey: "altus.server")
    }

    func clearSession() {
        onSignOut?()
        generation = UUID()
        if library == nil, let name = UserDefaults.standard.string(forKey: faceIDLibraryKey) {
            (try? OfflineLibrary(restoring: name))?.purge()
        }
        SecItemDelete(biometricKey as CFDictionary)
        UserDefaults.standard.removeObject(forKey: faceIDLibraryKey)
        biometricContext?.invalidate()
        biometricContext = nil
        library?.purge()
        library = nil
        profile = nil
        cookies = []
        csrf = ""
        SecItemDelete(key as CFDictionary)
    }

    func api(_ payload: [String: Any]) async throws -> [String: Any] {
        guard let server, let path = payload["path"] as? String,
              let parts = URLComponents(string: path), parts.scheme == nil, parts.host == nil,
              parts.path.range(of: #"^/api/v1/(auth/(me|csrfToken|login|verify|logout)|files(/([0-9]+|storageUsage|search))?|folders(/[0-9]+)?)$"#, options: .regularExpression) != nil,
              var destination = URLComponents(url: server.appendingPathComponent(String(parts.path.dropFirst())), resolvingAgainstBaseURL: false) else {
            throw MobileError.message("Unsupported Altus request.")
        }
        destination.percentEncodedQuery = parts.percentEncodedQuery
        guard let url = destination.url, let method = payload["method"] as? String,
              ["GET","POST","PUT","DELETE"].contains(method) else { throw MobileError.message("Invalid request.") }
        if parts.path == "/api/v1/files/search", method != "GET" { throw MobileError.message("Invalid search request.") }
        let logout = parts.path == "/api/v1/auth/logout"
        defer { if logout { clearSession() } }
        if method != "GET" && csrf.isEmpty {
            _ = try await api(["path": "/api/v1/auth/csrfToken", "method": "GET"])
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(csrf, forHTTPHeaderField: "X-CSRF-Token")
        for (name, value) in HTTPCookie.requestHeaderFields(with: cookies) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let body = payload["body"] as? String {
            request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let scope = generation
        let (bytes, response) = try await session.data(for: request)
        guard scope == generation else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse,
              let envelope = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw MobileError.message("The server returned an unexpected response.")
        }
        let headers = http.allHeaderFields.reduce(into: [String: String]()) { result, entry in
            if let value = entry.value as? String { result[String(describing: entry.key)] = value }
        }
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: headers, for: url) {
            cookies.removeAll { $0.name == cookie.name && $0.path == cookie.path }
            if cookie.expiresDate.map({ $0 > Date() }) ?? true { cookies.append(cookie) }
        }
        var fields = envelope["data"] as? [String: Any] ?? [:]
        if let token = fields.removeValue(forKey: "csrf_token") as? String { csrf = token }
        if http.statusCode == 401 && parts.path != "/api/v1/auth/login" && parts.path != "/api/v1/auth/verify" { clearSession() }
        if let user = fields["user"] as? LibraryRow, http.statusCode == 200 {
            if library == nil || OfflineLibrary.integer(profile?["id"]) != OfflineLibrary.integer(user["id"]) {
                library?.purge()
                library = try OfflineLibrary()
            }
            profile = user
            try persist()
            scheduleFavorites(accountRefresh: parts.path == "/api/v1/auth/me")
        } else if http.statusCode / 100 == 2, method != "GET", !logout, !parts.path.contains("/auth/") {
            scheduleFavorites()
        }
        return ["status": http.statusCode, "body": ["data": fields, "success": envelope["success"] ?? false, "errors": envelope["errors"] ?? []]]
    }

    func scheduleFavorites(accountRefresh: Bool = false) {
        library?.notify = onSync
        library?.schedule(using: self, accountRefresh: accountRefresh)
    }

    func list(_ path: String, key: String) async throws -> [LibraryRow] {
        let reply = try await api(["path": "/api/v1/" + path, "method": "GET"])
        guard reply["status"] as? Int == 200, let body = reply["body"] as? LibraryRow,
              let fields = body["data"] as? LibraryRow, let rows = fields[key] as? [LibraryRow] else {
            throw MobileError.message("Could not read the Favorites listing.")
        }
        return rows
    }

    func upload(_ file: URL, folder: Int, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard folder >= 0, let server, let scope = library else { throw MobileError.message("Sign in to upload files.") }
        if csrf.isEmpty { _ = try await api(["path": "/api/v1/auth/csrfToken", "method": "GET"]) }
        let boundary = "Altus-" + UUID().uuidString
        let body = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: body) }
        let prepare = Task.detached {
            let name = file.lastPathComponent
            guard name.rangeOfCharacter(from: .controlCharacters) == nil else { throw MobileError.message("Rename the file to remove control characters.") }
            let quotedName = name.replacingOccurrences(of: "\\", with: "_").replacingOccurrences(of: "\"", with: "_")
            var prefix = "--\(boundary)\r\nContent-Disposition: form-data; name=\"folder_id\"\r\n\r\n\(folder)\r\n"
            prefix += "--\(boundary)\r\nContent-Disposition: form-data; name=\"conflict\"\r\n\r\nkeep_both\r\n"
            prefix += "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(quotedName)\"\r\nContent-Type: application/octet-stream\r\n\r\n"
            try Data(prefix.utf8).write(to: body)
            let output = try FileHandle(forWritingTo: body)
            defer { try? output.close() }
            try output.seekToEnd()
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            while let chunk = try input.read(upToCount: 262144), !chunk.isEmpty {
                try Task.checkCancellation()
                try output.write(contentsOf: chunk)
            }
            try output.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
        }
        try await withTaskCancellationHandler { try await prepare.value } onCancel: { prepare.cancel() }
        try Task.checkCancellation()
        guard library === scope else { throw CancellationError() }
        var request = URLRequest(url: server.appendingPathComponent("api/v1/files/upload"))
        request.httpMethod = "POST"
        request.allHTTPHeaderFields = HTTPCookie.requestHeaderFields(with: cookies)
        request.setValue(csrf, forHTTPHeaderField: "X-CSRF-Token")
        request.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
        let (data, response) = try await session.upload(for: request, fromFile: body, delegate: RedirectPolicy(progress: progress))
        guard library === scope else { throw CancellationError() }
        let envelope = try? JSONSerialization.jsonObject(with: data) as? LibraryRow
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status), envelope?["success"] as? Bool == true else {
            throw MobileError.message((envelope?["errors"] as? [String])?.first ?? "Upload outcome uncertain. Check the destination before retrying.")
        }
        scheduleFavorites()
    }

    func audioAsset(_ id: Int, file: LibraryRow) throws -> AVURLAsset {
        guard id > 0, let server, let library else { throw MobileError.message("Sign in to play audio.") }
        let suffix = (file["NAME"] as? NSString)?.pathExtension ?? ""
        let detected = UTType(mimeType: file["MIME_TYPE"] as? String ?? "")?.preferredFilenameExtension ?? ""
        if let local = try library.audioURL(id, extension: suffix.isEmpty ? detected : suffix) { return AVURLAsset(url: local) }
        let url = server.appendingPathComponent("api/v1/files/" + String(id) + "/stream")
        return AVURLAsset(url: url, options: [AVURLAssetHTTPCookiesKey: cookies])
    }

    func thumbnail(_ id: Int) async throws -> String {
        guard id > 0, let scope = library, let server else { throw MobileError.message("Sign in to load thumbnails.") }
        let source: CGImageSource?
        if let file = scope.localURL(id) {
            source = CGImageSourceCreateWithURL(file as CFURL, nil)
        } else {
            var components = URLComponents(url: server.appendingPathComponent("api/v1/files/\(id)/stream"), resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "thumb", value: "1")]
            var request = URLRequest(url: components.url!)
            request.allHTTPHeaderFields = HTTPCookie.requestHeaderFields(with: cookies)
            let (file, response) = try await session.download(for: request)
            defer { try? FileManager.default.removeItem(at: file) }
            guard (response as? HTTPURLResponse)?.statusCode == 200, scope === library else { throw CancellationError() }
            source = CGImageSourceCreateWithURL(file as CFURL, nil)
        }
        guard let source, let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 320,
            kCGImageSourceCreateThumbnailWithTransform: true
        ] as CFDictionary), let bytes = UIImage(cgImage: image).jpegData(compressionQuality: 0.75) else {
            throw MobileError.message("Thumbnail unavailable.")
        }
        return "data:image/jpeg;base64," + bytes.base64EncodedString()
    }

    func favoriteRequest(_ id: Int) throws -> URLRequest {
        guard id > 0, let server, library != nil else { throw MobileError.message("Sign in to download Favorites.") }
        var request = URLRequest(url: server.appendingPathComponent("api/v1/files/\(id)/download"))
        request.allHTTPHeaderFields = HTTPCookie.requestHeaderFields(with: cookies)
        return request
    }

    func download(_ id: Int, expectedSize: Int) async throws -> URL {
        guard id > 0, let server else { throw MobileError.message("Invalid file.") }
        return try await downloadAttachment(server.appendingPathComponent("api/v1/files/\(id)/download"), expectedSize: expectedSize)
    }

    func archive(_ ids: [Int]) async throws -> URL {
        guard !ids.isEmpty, ids.allSatisfy({ $0 > 0 }), let server else { throw MobileError.message("Select files to export.") }
        var url = URLComponents(url: server.appendingPathComponent("api/v1/stream/batchDownload"), resolvingAgainstBaseURL: false)!
        url.queryItems = [URLQueryItem(name: "file_ids", value: ids.map(String.init).joined(separator: ","))]
        return try await downloadAttachment(url.url!, expectedSize: nil)
    }

    private func downloadAttachment(_ url: URL, expectedSize: Int?) async throws -> URL {
        guard let scope = library else { throw MobileError.message("Sign in to download files.") }
        var request = URLRequest(url: url)
        request.allHTTPHeaderFields = HTTPCookie.requestHeaderFields(with: cookies)
        let (temporary, response) = try await session.download(for: request)
        do {
            guard library === scope else { throw CancellationError() }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.value(forHTTPHeaderField: "Content-Disposition")?.hasPrefix("attachment") == true,
                  expectedSize == nil || (try? temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize) == expectedSize else {
                throw MobileError.message("The server did not return the complete file.")
            }
            return temporary
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }
}
