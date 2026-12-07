import Foundation
import Network
import UniformTypeIdentifiers
import Darwin

/// Serves only the queued audio, on the interface used to reach the selected receiver.
@MainActor
final class CastAudioRelay {
    struct Track {
        let id: Int
        let row: LibraryRow
        let size: Int
        let type: String
        let file: URL?
        let path = "/" + UUID().uuidString

        init(_ row: LibraryRow) throws {
            self.row = row
            file = nil
            id = OfflineLibrary.integer(row["ID"])
            size = OfflineLibrary.integer(row["SIZE"])
            let suffix = ((row["NAME"] as? String ?? "") as NSString).pathExtension.lowercased()
            let indexed = row["MIME_TYPE"] as? String ?? ""
            let detected = UTType(filenameExtension: suffix)?.preferredMIMEType ?? ""
            let type = [indexed, detected].first { $0.range(of: "^audio/[a-zA-Z0-9.+-]+$", options: .regularExpression) != nil }
            guard id > 0, size >= 0, let type else { throw MobileError.message("This file has no playable audio type.") }
            self.type = type
        }

        init(folder: CastFolderAudio, first: Track) {
            id = first.id
            row = first.row
            file = folder.file
            size = folder.size
            type = "audio/mp4"
        }
    }

    private let session: AltusSession
    private let library: OfflineLibrary
    private let host: String
    private let listener: NWListener
    private var starting: CheckedContinuation<Void, Error>?
    private var stopped = false
    private var requests: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var paths: [String: Track] = [:]
    private var tracks: [Int: Track] = [:]
    private(set) var folderAudio: CastFolderAudio?

    init(peer: String, rows: [LibraryRow], session: AltusSession) throws {
        guard let library = session.library else { throw MobileError.message("Sign in to cast audio.") }
        self.session = session
        self.library = library
        host = try Self.localAddress(to: peer)
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: .any)
        listener = try NWListener(using: parameters)
        for row in rows {
            let track = try Track(row)
            tracks[track.id] = track
            paths[track.path] = track
        }
    }

    // Ask the routing table which local address reaches this speaker. A VPN may also be active.
    private static func localAddress(to peer: String) throws -> String {
        let failure = MobileError.message("Connect this phone and the Cast device to the same Wi-Fi.")
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        var addresses: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(peer, "8009", &hints, &addresses) == 0, let addresses else { throw failure }
        defer { freeaddrinfo(addresses) }
        let remote = addresses.pointee
        let socket = Darwin.socket(remote.ai_family, SOCK_DGRAM, 0)
        guard socket >= 0 else { throw failure }
        defer { Darwin.close(socket) }
        guard Darwin.connect(socket, remote.ai_addr, remote.ai_addrlen) == 0 else { throw failure }
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout.size(ofValue: storage))
        var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let found = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(socket, $0, &length) == 0 && getnameinfo($0, length, &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0
            }
        }
        guard found else { throw failure }
        return String(cString: name)
    }

    func start() async throws {
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, !self.stopped, self.connections.count < 12 else { connection.cancel(); return }
                self.accept(connection)
            }
        }
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, let continuation = self.starting else { return }
                switch state {
                case .ready: self.starting = nil; continuation.resume()
                case .waiting(let error), .failed(let error): self.starting = nil; continuation.resume(throwing: error)
                case .cancelled: self.starting = nil; continuation.resume(throwing: CancellationError())
                default: break
                }
            }
        }
        try await withCheckedThrowingContinuation { continuation in
            starting = continuation
            listener.start(queue: .main)
        }
    }

    func media(_ id: Int) throws -> (url: URL, type: String) {
        guard let track = tracks[id] else { throw URLError(.resourceUnavailable) }
        return (try url(for: track), track.type)
    }

    func publish(_ folder: CastFolderAudio) throws -> URL {
        guard let id = folder.chapters.first?.id, let first = tracks[id] else { throw URLError(.resourceUnavailable) }
        let source = Track(folder: folder, first: first)
        let address = try url(for: source)
        discardFolder()
        paths[source.path] = source
        folderAudio = folder
        return address
    }

    func discardFolder() {
        guard folderAudio != nil else { return }
        paths = paths.filter { $0.value.file == nil }
        folderAudio = nil
    }

    private func url(for track: Track) throws -> URL {
        let address = host.contains(":") ? "[\(host)]" : host
        guard !stopped, let port = listener.port,
              let url = URL(string: "http://\(address):\(port.rawValue)\(track.path)") else { throw URLError(.cannotConnectToHost) }
        return url
    }

    func stop() {
        folderAudio = nil
        stopped = true
        listener.cancel()
        starting?.resume(throwing: CancellationError())
        starting = nil
        for task in requests.values { task.cancel() }
        for connection in connections.values { connection.cancel() }
        paths.removeAll()
        tracks.removeAll()
    }

    private func accept(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        connections[key] = connection
        connection.start(queue: .main)
        requests[key] = Task {
            defer {
                connection.cancel()
                requests.removeValue(forKey: key)
                connections.removeValue(forKey: key)
            }
            let timeout = Task {
                try await Task.sleep(for: .seconds(10))
                connection.cancel()
            }
            defer { timeout.cancel() }
            do {
                let fields = try await Self.headers(connection)
                timeout.cancel()
                try await serve(connection, fields: fields)
            } catch { }
        }
    }

    private static func headers(_ connection: NWConnection) async throws -> [String] {
        var bytes = Data()
        let end = Data("\r\n\r\n".utf8)
        while bytes.count < 16384 {
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, error in
                    if let data, !data.isEmpty { continuation.resume(returning: data) }
                    else { continuation.resume(throwing: error ?? URLError(.networkConnectionLost)) }
                }
            }
            bytes.append(chunk)
            if let delimiter = bytes.range(of: end) {
                return String(decoding: bytes[..<delimiter.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            }
        }
        throw URLError(.badServerResponse)
    }

    private static func write(_ bytes: Data, to connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: bytes, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private static func response(_ status: String, length: Int = 0, headers: [String] = []) -> Data {
        Data((["HTTP/1.1 " + status, "Connection: close", "Access-Control-Allow-Origin: *",
               "Access-Control-Expose-Headers: Accept-Ranges, Content-Length, Content-Range",
               "Cache-Control: no-store", "Content-Length: \(length)"] + headers + ["", ""]).joined(separator: "\r\n").utf8)
    }

    private static func byteRange(_ header: String?, size: Int) -> Range<Int>? {
        guard let header else { return 0..<size }
        guard size > 0, header.hasPrefix("bytes=") else { return nil }
        let parts = header.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return nil }
        if parts[0].isEmpty {
            guard let suffix = Int(parts[1]), suffix > 0 else { return nil }
            return max(0, size - suffix)..<size
        }
        guard let first = Int(parts[0]), first < size else { return nil }
        if parts[1].isEmpty { return first..<size }
        guard let last = Int(parts[1]), last >= first else { return nil }
        return first..<(min(last, size - 1) + 1)
    }

    private func serve(_ connection: NWConnection, fields: [String]) async throws {
        let request = fields.first?.split(separator: " ") ?? []
        guard request.count == 3, session.library === library, let track = paths[String(request[1])] else {
            try await Self.write(Self.response("404 Not Found"), to: connection)
            return
        }
        if request[0] == "OPTIONS" {
            try await Self.write(Self.response("204 No Content", headers: ["Access-Control-Allow-Methods: GET, HEAD, OPTIONS", "Access-Control-Allow-Headers: Range"]), to: connection)
            return
        }
        guard request[0] == "GET" || request[0] == "HEAD" else {
            try await Self.write(Self.response("405 Method Not Allowed", headers: ["Allow: GET, HEAD, OPTIONS"]), to: connection)
            return
        }
        let range = fields.dropFirst().first { $0.lowercased().hasPrefix("range:") }?.dropFirst(6).trimmingCharacters(in: .whitespaces)
        guard let bytes = Self.byteRange(range, size: track.size) else {
            try await Self.write(Self.response("416 Range Not Satisfiable", headers: ["Content-Range: bytes */\(track.size)"]), to: connection)
            return
        }
        var headers = ["Content-Type: " + track.type, "Accept-Ranges: bytes", "X-Content-Type-Options: nosniff"]
        if range != nil { headers.append("Content-Range: bytes \(bytes.lowerBound)-\(bytes.upperBound - 1)/\(track.size)") }
        let head = Self.response(range == nil ? "200 OK" : "206 Partial Content", length: bytes.count, headers: headers)
        if request[0] == "HEAD" || bytes.isEmpty { try await Self.write(head, to: connection); return }
        var file = track.file ?? library.localURL(for: track.row)
        var temporary: URL?
        defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
        var offset = bytes.lowerBound
        while offset < bytes.upperBound {
            try Task.checkCancellation()
            guard !stopped, session.library === library else { throw CancellationError() }
            let count = min(512 * 1024, bytes.upperBound - offset)
            var chunk: Data?
            do {
                if file == nil {
                    let (url, response) = try await session.castAudioRange(track.id, start: offset, count: count)
                    if response.statusCode == 200, try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == track.size {
                        // Older servers send some audio formats as a complete attachment.
                        temporary = url
                        file = url
                    } else {
                        defer { try? FileManager.default.removeItem(at: url) }
                        guard response.statusCode == 206,
                              response.value(forHTTPHeaderField: "Content-Range") == "bytes \(offset)-\(offset + count - 1)/\(track.size)",
                              try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == count else { throw URLError(.badServerResponse) }
                        chunk = try Data(contentsOf: url, options: .mappedIfSafe)
                    }
                }
                if let file {
                    let start = offset
                    chunk = try await Task.detached(priority: .utility) {
                        let handle = try FileHandle(forReadingFrom: file)
                        defer { try? handle.close() }
                        try handle.seek(toOffset: UInt64(start))
                        return try handle.read(upToCount: count)
                    }.value
                }
                guard chunk?.count == count else { throw URLError(.cannotDecodeContentData) }
            } catch {
                if offset == bytes.lowerBound && !stopped { try? await Self.write(Self.response("502 Bad Gateway"), to: connection) }
                throw error
            }
            try Task.checkCancellation()
            if offset == bytes.lowerBound { try await Self.write(head, to: connection) }
            if let chunk { try await Self.write(chunk, to: connection) }
            offset += count
        }
    }
}
