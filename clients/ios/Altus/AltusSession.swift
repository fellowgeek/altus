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
    private(set) var server: URL?
    private let defaults: UserDefaults
    private(set) var library: OfflineLibrary?
    private(set) var profile: LibraryRow?
    private var generation = UUID()
    var onAuthenticationExpired: (() -> Void)?
    var onSignOut: (() -> Void)?
    var onSync: ((String) -> Void)?
    private var csrf = ""
    private let session: URLSession
    private var cookies: [HTTPCookie] = []
    private var apiToken: String?
    private var renewal: Task<Void, Error>?
    private let key: [String: Any]
    private let biometricService: String

    init(configuration: URLSessionConfiguration = .ephemeral, defaults: UserDefaults = .standard, servicePrefix: String = "Altus") {
        self.defaults = defaults
        server = defaults.url(forKey: "altus.server")
        key = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: servicePrefix + " authenticated session"]
        biometricService = servicePrefix + " Face ID session"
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
        query[kSecAttrService as String] = biometricService
        return query
    }

    var faceIDLocked: Bool {
        defaults.string(forKey: faceIDLibraryKey) != nil && biometricContext == nil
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
        defaults.set(library.name, forKey: faceIDLibraryKey)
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
              record["server"] as? String == server?.absoluteString else {
            throw MobileError.message("This saved session is unavailable. Sign in with your password.")
        }
        if let token = record["api_token"] as? String, token.utf8.count == 80, record["profile"] is LibraryRow {
            apiToken = token
        } else if let rows = record["cookies"] as? [[String: Any]] {
            // Earlier versions saved only the server session. Honor it until the next interactive sign-in.
            cookies = rows.compactMap { row in
                HTTPCookie(properties: Dictionary(uniqueKeysWithValues: row.map { (HTTPCookiePropertyKey(rawValue: $0.key), $0.value) }))
            }
        } else {
            throw MobileError.message("This saved session is unavailable. Sign in with your password.")
        }
        profile = record["profile"] as? LibraryRow
        if let name = record["library"] as? String { library = try? OfflineLibrary(restoring: name) }
    }

    private func sessionData() throws -> Data {
        let savedProfile = profile?.filter { !($0.value is NSNull) } ?? [:]
        var record: LibraryRow = ["server": server?.absoluteString ?? "", "profile": savedProfile, "library": library?.name ?? ""]
        if let apiToken {
            record["api_token"] = apiToken
        } else {
            record["cookies"] = cookies.compactMap { cookie in cookie.properties.map {
                Dictionary(uniqueKeysWithValues: $0.map { ($0.key.rawValue, $0.value) })
            }}
        }
        return try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0)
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
        let request = URLRequest(url: url.appendingPathComponent("api/v1/auth/csrfToken"), timeoutInterval: 15)
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            switch error.code {
            case .timedOut:
                throw MobileError.message("The server took too long to respond. Check the address and try again.")
            case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
                 .clientCertificateRequired:
                throw MobileError.message("Could not establish a trusted HTTPS connection. Check the server address and certificate.")
            case .cannotFindHost, .dnsLookupFailed:
                throw MobileError.message("Could not find that server. Check the hostname and your network connection.")
            case .cannotConnectToHost, .notConnectedToInternet, .networkConnectionLost:
                throw MobileError.message("Could not reach the server. Check your connection and make sure the server is running.")
            default: throw error
            }
        }
        if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 {
            throw MobileError.message("The server returned HTTP \(status). Check the Altus base address and try again.")
        }
        guard let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              envelope["success"] as? Bool == true, let fields = envelope["data"] as? [String: Any],
              let token = fields["csrf_token"] as? String, !token.isEmpty else {
            throw MobileError.message("This address did not return an Altus API response. Check the Altus base address.")
        }
        clearSession()
        server = url
        defaults.set(url, forKey: "altus.server")
    }

    func clearSession() {
        onSignOut?()
        generation = UUID()
        renewal?.cancel()
        renewal = nil
        apiToken = nil
        if library == nil, let name = defaults.string(forKey: faceIDLibraryKey) {
            (try? OfflineLibrary(restoring: name))?.purge()
        }
        SecItemDelete(biometricKey as CFDictionary)
        defaults.removeObject(forKey: faceIDLibraryKey)
        biometricContext?.invalidate()
        biometricContext = nil
        library?.purge()
        library = nil
        profile = nil
        cookies = []
        csrf = ""
        SecItemDelete(key as CFDictionary)
    }

    private var cookieHeader: String? { HTTPCookie.requestHeaderFields(with: cookies)["Cookie"] }

    private func sessionRequest(_ base: URLRequest) -> URLRequest {
        var request = base
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        if !["GET", "HEAD"].contains(base.httpMethod ?? "GET"), !csrf.isEmpty {
            request.setValue(csrf, forHTTPHeaderField: "X-CSRF-Token")
        }
        return request
    }

    private func responseCookies(_ response: HTTPURLResponse) -> [HTTPCookie] {
        guard let headers = response.allHeaderFields as? [String: String], let url = response.url else { return [] }
        return HTTPCookie.cookies(withResponseHeaderFields: headers, for: url)
    }

    private struct SignInRequired: LocalizedError {
        var errorDescription: String? { "Sign in to Altus again." }
    }

    private func expired() -> SignInRequired {
        clearSession()
        onAuthenticationExpired?()
        return SignInRequired()
    }

    // All callers awaiting the same expired session share one token exchange.
    private func renew() async throws {
        if let renewal { return try await renewal.value }
        guard let apiToken, let server, let owner = profile?["id"] as? Int else { throw expired() }
        let scope = generation
        let task = Task {
            defer { if scope == generation { renewal = nil } }
            var request = URLRequest(url: server.appendingPathComponent("api/v1/auth/login"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(apiToken, forHTTPHeaderField: "Token")
            let (data, response) = try await session.data(for: request)
            guard scope == generation else { throw CancellationError() }
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            let envelope = (try? JSONSerialization.jsonObject(with: data)) as? LibraryRow
            if http.statusCode == 401, envelope?["success"] as? Bool == false { throw expired() }
            let newCookies = responseCookies(http)
            guard http.statusCode == 200, envelope?["success"] as? Bool == true,
                  let fields = envelope?["data"] as? LibraryRow, let user = fields["user"] as? LibraryRow,
                  let id = user["id"] as? Int, let freshCSRF = fields["csrf_token"] as? String, !freshCSRF.isEmpty,
                  !newCookies.isEmpty else {
                throw URLError(.resourceUnavailable)
            }
            guard id == owner else { throw expired() }
            cookies = newCookies
            csrf = freshCSRF
        }
        renewal = task
        try await task.value
    }

    func prepareSession() async throws {
        if let renewal { try await renewal.value }
        else if apiToken != nil && cookies.isEmpty { try await renew() }
    }

    // The router can reject an expired cookie's CSRF header before it checks the account.
    // Probe a forbidden mutation so permission errors do not trigger a replay.
    func recoverSession(for request: URLRequest, status: Int) async throws -> Bool {
        guard profile != nil, let server else { return false }
        if status == 403 && !["GET", "HEAD"].contains(request.httpMethod ?? "GET") {
            var probe = URLRequest(url: server.appendingPathComponent("api/v1/auth/me"))
            probe.setValue(request.value(forHTTPHeaderField: "Cookie"), forHTTPHeaderField: "Cookie")
            let scope = generation
            let (_, response) = try await session.data(for: probe)
            guard scope == generation else { throw CancellationError() }
            guard (response as? HTTPURLResponse)?.statusCode == 401 else { return false }
        } else if status != 401 { return false }
        if request.value(forHTTPHeaderField: "Cookie") == cookieHeader || cookies.isEmpty {
            try await renew()
        }
        return true
    }

    private func sendAuthenticated<T>(_ base: URLRequest, discard: (T) -> Void = { _ in },
                                      send: (URLRequest) async throws -> (T, URLResponse)) async throws -> (T, URLResponse) {
        let scope = generation
        try await prepareSession()
        for attempt in 0...1 {
            guard scope == generation else { throw CancellationError() }
            let request = sessionRequest(base)
            let (value, response) = try await send(request)
            do {
                guard scope == generation else { throw CancellationError() }
                if attempt == 0, let http = response as? HTTPURLResponse,
                   try await recoverSession(for: request, status: http.statusCode) {
                    discard(value)
                    continue
                }
                return (value, response)
            } catch {
                discard(value)
                throw error
            }
        }
        throw URLError(.badServerResponse)
    }

    func disconnect() {
        logout()
        server = nil
        defaults.removeObject(forKey: "altus.server")
    }

    private func logout() {
        guard let server else { clearSession(); return }
        var base = URLRequest(url: server.appendingPathComponent("api/v1/auth/logout"))
        base.httpMethod = "POST"
        base.setValue("application/json", forHTTPHeaderField: "Accept")
        var request = sessionRequest(base)
        clearSession()
        guard let cookie = request.value(forHTTPHeaderField: "Cookie"), !cookie.isEmpty else { return }
        // Local sign-out takes effect immediately, even if the server is offline.
        Task {
            if request.value(forHTTPHeaderField: "X-CSRF-Token") == nil, let server = base.url?.deletingLastPathComponent() {
                // Older Keychain records contain a cookie but no CSRF token.
                var bootstrap = URLRequest(url: server.appendingPathComponent("csrfToken"))
                bootstrap.setValue(cookie, forHTTPHeaderField: "Cookie")
                guard let (data, _) = try? await session.data(for: bootstrap),
                      let envelope = try? JSONSerialization.jsonObject(with: data) as? LibraryRow,
                      let token = (envelope["data"] as? LibraryRow)?["csrf_token"] as? String else { return }
                request.setValue(token, forHTTPHeaderField: "X-CSRF-Token")
            }
            _ = try? await session.data(for: request)
        }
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
        let scope = generation
        let pairing = ["/api/v1/auth/login", "/api/v1/auth/verify"].contains(parts.path)
        let bootstrap = parts.path == "/api/v1/auth/csrfToken"
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if parts.path == "/api/v1/auth/logout" {
            guard method == "POST" else { throw MobileError.message("Invalid logout request.") }
            logout()
            return ["status": 200, "body": ["success": true, "data": ["logged_out": true]]]
        }
        if parts.path == "/api/v1/auth/me", profile == nil {
            return ["status": 401, "body": ["success": false, "errors": ["Sign in to Altus again."]]]
        }
        if method != "GET", csrf.isEmpty, apiToken == nil, !bootstrap {
            _ = try await api(["path": "/api/v1/auth/csrfToken", "method": "GET"])
            guard scope == generation else { throw CancellationError() }
        }
        if let body = payload["body"] as? String {
            request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if pairing {
            guard method == "POST", let body = request.httpBody,
                  var fields = try JSONSerialization.jsonObject(with: body) as? LibraryRow else {
                throw MobileError.message("Invalid sign-in request.")
            }
            fields["request_api_token"] = true
            request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        }
        let bytes: Data, response: URLResponse
        do {
            if pairing || bootstrap {
                (bytes, response) = try await session.data(for: sessionRequest(request))
            } else {
                (bytes, response) = try await sendAuthenticated(request) { try await session.data(for: $0) }
            }
        } catch is SignInRequired {
            return ["status": 401, "body": ["success": false, "errors": ["Sign in to Altus again."]]]
        }
        guard scope == generation else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if parts.path == "/api/v1/auth/me", http.statusCode == 429 || (500..<600).contains(http.statusCode) {
            throw URLError(.resourceUnavailable)
        }
        guard let envelope = try JSONSerialization.jsonObject(with: bytes) as? LibraryRow else {
            throw MobileError.message("The server returned an unexpected response.")
        }
        var fields = envelope["data"] as? LibraryRow ?? [:]
        let token = fields.removeValue(forKey: "api_token") as? String
        let newCSRF = fields.removeValue(forKey: "csrf_token") as? String
        if (pairing || bootstrap) && http.statusCode == 200 {
            for cookie in responseCookies(http) {
                cookies.removeAll { $0.name == cookie.name && $0.path == cookie.path }
                if cookie.expiresDate.map({ $0 > Date() }) ?? true { cookies.append(cookie) }
            }
            if let newCSRF { csrf = newCSRF }
        }
        if let user = fields["user"] as? LibraryRow, http.statusCode == 200 {
            if pairing {
                guard let token, token.utf8.count == 80, user["id"] is Int else {
                    clearSession()
                    throw MobileError.message("Update the Altus server to enable persistent sign-in.")
                }
                apiToken = token
            }
            do {
                if library == nil || OfflineLibrary.integer(profile?["id"]) != OfflineLibrary.integer(user["id"]) {
                    library?.purge()
                    library = try OfflineLibrary()
                }
                profile = user
                try persist()
            } catch {
                if pairing { clearSession() }
                throw error
            }
            scheduleFavorites(accountRefresh: parts.path == "/api/v1/auth/me")
        } else if http.statusCode / 100 == 2, method != "GET", !parts.path.contains("/auth/") {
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
        if csrf.isEmpty && apiToken == nil { _ = try await api(["path": "/api/v1/auth/csrfToken", "method": "GET"]) }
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
        request.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
        let (data, response) = try await sendAuthenticated(request) {
            try await session.upload(for: $0, fromFile: body, delegate: RedirectPolicy(progress: progress))
        }
        guard library === scope else { throw CancellationError() }
        let envelope = try? JSONSerialization.jsonObject(with: data) as? LibraryRow
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status), envelope?["success"] as? Bool == true else {
            throw MobileError.message((envelope?["errors"] as? [String])?.first ?? "Upload outcome uncertain. Check the destination before retrying.")
        }
        scheduleFavorites()
    }

    func castTickets(_ ids: [Int]) async throws -> [String: LibraryRow] {
        guard let server, library != nil else { throw MobileError.message("Sign in to cast audio.") }
        var request = URLRequest(url: server.appendingPathComponent("api/v1/cast/tickets"))
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: ["ids": ids])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await sendAuthenticated(request) { try await session.data(for: $0) }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let body = try? JSONSerialization.jsonObject(with: bytes) as? LibraryRow,
              let data = body["data"] as? LibraryRow, let tracks = data["tracks"] as? [String: LibraryRow] else {
            throw MobileError.message("Connect to an Altus server with Google Cast support.")
        }
        return tracks
    }

    func castAudioRange(_ id: Int, start: Int, count: Int) async throws -> (URL, HTTPURLResponse) {
        guard let server, library != nil, id > 0 else { throw MobileError.message("Sign in to cast audio.") }
        var request = URLRequest(url: server.appendingPathComponent("api/v1/files/\(id)/stream"))
        request.setValue("bytes=\(start)-\(start + count - 1)", forHTTPHeaderField: "Range")
        let (file, response) = try await sendAuthenticated(request, discard: { try? FileManager.default.removeItem(at: $0) }) {
            try await session.download(for: $0)
        }
        guard let http = response as? HTTPURLResponse else {
            try? FileManager.default.removeItem(at: file)
            throw URLError(.badServerResponse)
        }
        return (file, http)
    }

    func audioAsset(_ id: Int, file: LibraryRow) async throws -> AVURLAsset {
        guard id > 0, let server, let library else { throw MobileError.message("Sign in to play audio.") }
        let suffix = (file["NAME"] as? NSString)?.pathExtension ?? ""
        let detected = UTType(mimeType: file["MIME_TYPE"] as? String ?? "")?.preferredFilenameExtension ?? ""
        if let local = try library.audioURL(id, extension: suffix.isEmpty ? detected : suffix) { return AVURLAsset(url: local) }
        var probe = URLRequest(url: server.appendingPathComponent("api/v1/auth/me"))
        probe.httpMethod = "HEAD"
        let (_, response) = try await sendAuthenticated(probe) { try await session.data(for: $0) }
        guard (response as? HTTPURLResponse)?.statusCode == 200, self.library === library else {
            throw MobileError.message("Could not authorize audio playback.")
        }
        let url = server.appendingPathComponent("api/v1/files/" + String(id) + "/stream")
        return AVURLAsset(url: url, options: [AVURLAssetHTTPCookiesKey: cookies])
    }

    func thumbnail(_ id: Int, mp3Cover: Bool = false) async throws -> String {
        guard id > 0, let scope = library, let server else { throw MobileError.message("Sign in to load thumbnails.") }
        let thumbnail: String?
        if let file = scope.localURL(id) {
            if mp3Cover {
                thumbnail = try await Self.embeddedCover(at: file)
            } else {
                thumbnail = Self.thumbnailImage(CGImageSourceCreateWithURL(file as CFURL, nil))
            }
        } else {
            var components = URLComponents(url: server.appendingPathComponent("api/v1/files/\(id)/stream"), resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "thumb", value: "1")]
            let url = components.url!
            if mp3Cover {
                (thumbnail, _) = try await sendAuthenticated(URLRequest(url: url)) { request in
                    try await Self.remoteCover(for: request, using: session)
                }
            } else {
                let (file, response) = try await downloadWithSession(url)
                defer { try? FileManager.default.removeItem(at: file) }
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw MobileError.message("Thumbnail unavailable.") }
                thumbnail = Self.thumbnailImage(CGImageSourceCreateWithURL(file as CFURL, nil))
            }
        }
        guard scope === library else { throw CancellationError() }
        guard let thumbnail else { throw MobileError.message("Thumbnail unavailable.") }
        return thumbnail
    }

    // The server accepts up to 8 MiB of embedded ID3 data.
    private nonisolated static let maxCoverBytes = 8 * 1024 * 1024

    private nonisolated static func remoteCover(for request: URLRequest, using session: URLSession) async throws -> (String?, URLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        // Older servers can return the audio stream for a thumbnail request.
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.mimeType?.hasPrefix("image/") == true,
              response.expectedContentLength <= maxCoverBytes else { return (nil, response) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maxCoverBytes else { return (nil, response) }
            data.append(byte)
        }
        return (coverImage(data), response)
    }

    private nonisolated static func embeddedCover(at file: URL) async throws -> String? {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        guard let header = try input.read(upToCount: 10), header.count == 10, header.starts(with: "ID3".utf8) else { return nil }
        // ID3 stores the tag length in four 7-bit bytes. Bound it before AVFoundation loads any pictures.
        let sizeBytes = header.suffix(4)
        guard sizeBytes.allSatisfy({ $0 < 128 }), sizeBytes.reduce(0, { ($0 << 7) | Int($1) }) <= maxCoverBytes else { return nil }

        // Offline copies have extensionless names.
        let asset = AVURLAsset(url: file, options: [AVURLAssetOverrideMIMETypeKey: "audio/mpeg"])
        // commonMetadata exposes only one picture, which can be the back cover.
        let entries = try await asset.loadMetadata(for: .id3Metadata)
        var fallback: String?
        for entry in entries where entry.commonKey == .commonKeyArtwork {
            let attributes = try? await entry.load(.extraAttributes)
            let front = attributes?[AVMetadataExtraAttributeKey(rawValue: "pictureType")] as? String == "Cover (front)"
            guard front || fallback == nil, let data = try? await entry.load(.dataValue), let thumbnail = coverImage(data) else { continue }
            if front { return thumbnail }
            fallback = thumbnail
        }
        return fallback
    }

    private nonisolated static func coverImage(_ data: Data) -> String? {
        guard data.count <= maxCoverBytes, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 16_000_000 / height else { return nil }
        return thumbnailImage(source)
    }

    private nonisolated static func thumbnailImage(_ source: CGImageSource?) -> String? {
        guard let source, let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 320,
            kCGImageSourceCreateThumbnailWithTransform: true
        ] as CFDictionary), let bytes = UIImage(cgImage: image).jpegData(compressionQuality: 0.75) else {
            return nil
        }
        return "data:image/jpeg;base64," + bytes.base64EncodedString()
    }

    func favoriteRequest(_ id: Int) throws -> URLRequest {
        guard id > 0, let server, library != nil else { throw MobileError.message("Sign in to download Favorites.") }
        return sessionRequest(URLRequest(url: server.appendingPathComponent("api/v1/files/\(id)/download")))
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

    private func downloadWithSession(_ url: URL) async throws -> (URL, URLResponse) {
        try await sendAuthenticated(URLRequest(url: url), discard: { try? FileManager.default.removeItem(at: $0) }) {
            try await session.download(for: $0)
        }
    }

    private func downloadAttachment(_ url: URL, expectedSize: Int?) async throws -> URL {
        guard let scope = library else { throw MobileError.message("Sign in to download files.") }
        let (temporary, response) = try await downloadWithSession(url)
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
