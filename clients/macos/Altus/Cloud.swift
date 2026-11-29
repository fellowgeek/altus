import Foundation
import Security

struct SyncError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct PairingRequired: LocalizedError {
    var errorDescription: String? { "Sign in to authorize this Mac for background sync." }
}

struct HTTPError: LocalizedError {
    let status: Int
    let message: String
    var errorDescription: String? { message }
}

struct RemoteItem: Codable, Equatable {
    let revision: Int
    let kind: String
    let id: Int
    let path: String
    let size: Int64
    let active: Int
    var folder: Bool { kind == "folder" }
    var key: String { "\(kind)-\(id)" }
}

struct Page: Decodable {
    let epoch: String
    let owner: Int
    let until: Int
    let items: [RemoteItem]
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

actor Cloud {
    let server: URL
    private let session: URLSession
    private var csrf = ""
    private var cookie = ""
    private var key: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Altus Mac API token",
         kSecAttrAccount as String: server.absoluteString]
    }

    init(_ server: URL) {
        self.server = server
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = 8
        session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }

    func renew(owner: Int) async throws {
        var query = key
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        let result = SecItemCopyMatching(query as CFDictionary, &value)
        if result == errSecItemNotFound { throw PairingRequired() }
        guard result == errSecSuccess, let data = value as? Data else {
            throw SyncError("Unlock your login keychain to resume sync.")
        }
        var req = request("auth/login", method: "POST")
        req.setValue(nil, forHTTPHeaderField: "Cookie")
        req.setValue(nil, forHTTPHeaderField: "X-CSRF-Token")
        req.setValue(String(decoding: data, as: UTF8.self), forHTTPHeaderField: "Token")
        let (bytes, reply) = try await session.data(for: req)
        if (reply as? HTTPURLResponse)?.statusCode == 401 { throw PairingRequired() }
        let fields = try response(bytes, reply)
        guard (fields["user"] as? [String: Any])?["id"] as? Int == owner else { throw PairingRequired() }
    }

    func checkSignInServer() async throws {
        let fields: [String: Any]
        do { (fields, _) = try await json("auth/csrfToken") }
        catch let error as HTTPError where [200, 301, 302, 404].contains(error.status) {
            throw SyncError("Altus couldn’t be found at this address. Check the server URL.")
        }
        guard let token = fields["csrf_token"] as? String, !token.isEmpty else {
            throw SyncError("Altus couldn’t be found at this address. Check the server URL.")
        }
    }

    // Called only after the server has verified password and any required TOTP.
    func signIn(_ path: String, credentials: [String: String], owner: Int?) async throws -> Bool {
        var body: [String: Any] = credentials
        body["request_api_token"] = true
        let fields: [String: Any]
        do { (fields, _) = try await json(path, method: "POST", body: body) }
        catch let error as HTTPError where error.status == 401 {
            throw SyncError(path == "auth/verify"
                ? "Invalid or expired authenticator code. Enter the current code and try again."
                : "Invalid username or password. Check your credentials and try again.")
        }
        if fields["totp_required"] as? Bool == true { return false }
        guard let id = (fields["user"] as? [String: Any])?["id"] as? Int,
              owner == nil || id == owner else { throw SyncError("Sign in with the account paired with this folder.") }
        guard let token = fields["api_token"] as? String, token.utf8.count == 80 else {
            throw SyncError("Update the Altus server to enable persistent Mac sign-in.")
        }
        try saveToken(token)
        return true
    }

    func removeSavedToken() throws {
        let result = SecItemDelete(key as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else {
            throw SyncError("Keychain could not remove the saved Altus token.")
        }
    }

    func forget() async throws {
        try removeSavedToken()
        if !cookie.isEmpty { _ = try? await json("auth/logout", method: "POST") }
        cookie = ""
        csrf = ""
        session.invalidateAndCancel()
    }

    private func saveToken(_ token: String) throws {
        // Use the user's login keychain with the app's default access control.
        // This also works for a directly distributed, ad-hoc-signed Mac app.
        let attrs: [String: Any] = [kSecValueData as String: Data(token.utf8)]
        let result = SecItemUpdate(key as CFDictionary, attrs as CFDictionary)
        if result == errSecItemNotFound {
            guard SecItemAdd(key.merging(attrs) { _, b in b } as CFDictionary, nil) == errSecSuccess else {
                throw SyncError("Could not save the token in Keychain.")
            }
        } else if result != errSecSuccess { throw SyncError("Could not update the token in Keychain.") }
    }

    func request(_ path: String, method: String = "GET", cursor: Int? = nil, epoch: String? = nil) -> URLRequest {
        let parts = path.components(separatedBy: "?")
        var url = URLComponents(url: server.appendingPathComponent("api/v1/" + parts[0]), resolvingAgainstBaseURL: false)!
        if parts.count == 2 { url.percentEncodedQuery = parts[1] }
        var req = URLRequest(url: url.url!)
        req.httpMethod = method
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        req.setValue(csrf, forHTTPHeaderField: "X-CSRF-Token")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let cursor { req.setValue(String(cursor), forHTTPHeaderField: "X-Altus-Cursor") }
        req.setValue(epoch, forHTTPHeaderField: "X-Altus-Epoch")
        return req
    }

    private func response(_ bytes: Data, _ response: URLResponse) throws -> [String: Any] {
        guard let http = response as? HTTPURLResponse else { throw SyncError("Invalid server response.") }
        let envelope = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any]
        guard http.statusCode == 200, let fields = envelope?["data"] as? [String: Any], envelope?["success"] as? Bool != false else {
            let message = (envelope?["errors"] as? [String])?.first ?? "Altus returned HTTP \(http.statusCode). Check the server address and version."
            throw HTTPError(status: http.statusCode, message: message)
        }
        if let headers = http.allHeaderFields as? [String: String], let url = http.url {
            let cookies = HTTPCookie.cookies(withResponseHeaderFields: headers, for: url)
            if !cookies.isEmpty { cookie = HTTPCookie.requestHeaderFields(with: cookies)["Cookie"] ?? "" }
        }
        if let token = fields["csrf_token"] as? String { csrf = token }
        return fields
    }

    func json(_ path: String, method: String = "GET", body: [String: Any]? = nil,
              cursor: Int? = nil, epoch: String? = nil) async throws -> ([String: Any], Int?) {
        var req = request(path, method: method, cursor: cursor, epoch: epoch)
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (bytes, reply) = try await session.data(for: req)
        let fields = try response(bytes, reply)
        return (fields, (reply as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Altus-Cursor").flatMap(Int.init))
    }

    func page(after: Int, until: Int?) async throws -> Page {
        let path = "desktop/?after=\(after)" + (until.map { "&until=\($0)" } ?? "")
        let (fields, _) = try await json(path)
        return try JSONDecoder().decode(Page.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    func download(_ item: RemoteItem, epoch: String) async throws -> URL {
        var req = request("files/\(item.id)/download", epoch: epoch)
        req.setValue(String(item.revision), forHTTPHeaderField: "X-Altus-Revision")
        let (file, reply) = try await session.download(for: req)
        guard let http = reply as? HTTPURLResponse, http.statusCode == 200,
              http.value(forHTTPHeaderField: "Content-Disposition")?.hasPrefix("attachment") == true,
              try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(exactly: item.size) else {
            try? FileManager.default.removeItem(at: file)
            throw HTTPError(status: (reply as? HTTPURLResponse)?.statusCode ?? 0, message: "Download changed or was interrupted: \(item.path)")
        }
        return file
    }

    func upload(_ file: URL, folder: Int, overwrite: Bool, cursor: Int, epoch: String) async throws -> (Int, Int) {
        let boundary = UUID().uuidString
        let body = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: body) }
        FileManager.default.createFile(atPath: body.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let out = try FileHandle(forWritingTo: body)
        defer { try? out.close() }
        func write(_ string: String) throws { try out.write(contentsOf: Data(string.utf8)) }
        for (name, value) in [("folder_id", String(folder)), ("conflict", overwrite ? "overwrite" : "cancel")] {
            try write("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        let filename = file.lastPathComponent.replacingOccurrences(of: "\"", with: "\\\"")
        try write("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\nContent-Type: application/octet-stream\r\n\r\n")
        let initial = try Stamp.read(file)
        let source = try FileHandle(forReadingFrom: file)
        defer { try? source.close() }
        while let chunk = try source.read(upToCount: 262144), !chunk.isEmpty {
            try Task.checkCancellation()
            try out.write(contentsOf: chunk)
        }
        guard try Stamp.read(file) == initial else { throw SyncError("File changed while preparing upload.") }
        try write("\r\n--\(boundary)--\r\n")
        try Task.checkCancellation()
        var req = request("files/upload", method: "POST", cursor: cursor, epoch: epoch)
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let (data, reply) = try await session.upload(for: req, fromFile: body)
        let fields = try response(data, reply)
        guard let id = (fields["file"] as? [String: Any])?["id"] as? Int,
              let rev = (reply as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Altus-Cursor").flatMap(Int.init)
        else { throw SyncError("Missing upload receipt.") }
        return (id, rev)
    }
}
