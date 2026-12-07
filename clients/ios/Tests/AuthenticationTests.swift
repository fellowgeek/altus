import AVFoundation
import Foundation
import Security
import UIKit
import XCTest
@testable import Altus

private final class AuthProtocol: URLProtocol {
    struct Reply {
        var status = 200
        var fields: LibraryRow = [:]
        var cookie: String?
        var contentType = "application/json"
        var body: Data?
        var headers: [String: String] = [:]
        var stallUntilCancelled = false
    }

    @MainActor static var handler: (URLRequest) throws -> Reply = { _ in throw URLError(.unsupportedURL) }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Task { @MainActor in
            do {
                let reply = try Self.handler(request)
                if reply.stallUntilCancelled { return }
                var headers = reply.headers
                headers["Content-Type"] = reply.contentType
                if let cookie = reply.cookie { headers["Set-Cookie"] = "sid=\(cookie); Path=/; Secure; HttpOnly" }
                let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: headers)!
                let bytes = try reply.body ?? JSONSerialization.data(withJSONObject: ["success": reply.status == 200, "data": reply.fields])
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: bytes)
                client?.urlProtocolDidFinishLoading(self)
            } catch { client?.urlProtocol(self, didFailWithError: error) }
        }
    }
}

@MainActor
final class AuthenticationTests: XCTestCase {
    private let service = "AltusTests-" + UUID().uuidString
    private let server = URL(string: "https://altus.invalid")!
    private let token = String(repeating: "a", count: 80)
    private let user: LibraryRow = ["id": 12, "username": "tester", "email": NSNull()]
    private var defaults: UserDefaults { UserDefaults(suiteName: service)! }

    private func open() -> AltusSession {
        defaults.set(server, forKey: "altus.server")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AuthProtocol.self]
        return AltusSession(configuration: config, defaults: defaults, servicePrefix: service)
    }

    private func request(_ path: String, method: String = "GET", body: LibraryRow? = nil) throws -> LibraryRow {
        var value: LibraryRow = ["path": "/api/v1/" + path, "method": method]
        if let body { value["body"] = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self) }
        return value
    }

    private func jsonBody(_ request: URLRequest) throws -> LibraryRow {
        if let data = request.httpBody { return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? LibraryRow) }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: stream) as? LibraryRow)
    }

    private func pair(_ client: AltusSession, totp: Bool = false) async throws {
        AuthProtocol.handler = { [self] req in
            XCTAssertNil(req.value(forHTTPHeaderField: "Token"))
            if req.url?.lastPathComponent == "csrfToken" {
                return .init(fields: ["csrf_token": "bootstrap"], cookie: "anonymous")
            }
            XCTAssertEqual(try jsonBody(req)["request_api_token"] as? Bool, true)
            if req.url?.lastPathComponent == "login", totp {
                return .init(fields: ["totp_required": true, "csrf_token": "challenge"], cookie: "pending")
            }
            if totp {
                XCTAssertEqual(req.url?.lastPathComponent, "verify")
                XCTAssertEqual(req.value(forHTTPHeaderField: "Cookie"), "sid=pending")
                XCTAssertEqual(req.value(forHTTPHeaderField: "X-CSRF-Token"), "challenge")
            }
            return .init(fields: ["user": user, "api_token": token, "csrf_token": "first"], cookie: "first")
        }
        let login = try await client.api(request("auth/login", method: "POST", body: ["username": "tester", "password": "fixture"]))
        var reply = login
        if totp {
            XCTAssertNil(client.profile)
            XCTAssertNil(open().profile)
            reply = try await client.api(request("auth/verify", method: "POST", body: ["code": "123456", "user_id": 12]))
        }
        XCTAssertEqual(reply["status"] as? Int, 200)
        let fields = try XCTUnwrap((reply["body"] as? LibraryRow)?["data"] as? LibraryRow)
        XCTAssertNil(fields["api_token"])
        XCTAssertNil(fields["csrf_token"])
        XCTAssertEqual((fields["user"] as? LibraryRow)?["id"] as? Int, 12)
    }

    private func coverPNG(width: Int, height: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: width, height: height)
        return UIGraphicsImageRenderer(size: size, format: format).pngData { $0.fill(CGRect(origin: .zero, size: size)) }
    }

    private func thumbnailSize(_ source: String) throws -> CGSize {
        let prefix = "data:image/jpeg;base64,"
        XCTAssertTrue(source.hasPrefix(prefix))
        let data = try XCTUnwrap(Data(base64Encoded: String(source.dropFirst(prefix.count))))
        return try XCTUnwrap(UIImage(data: data)).size
    }

    func testOnlineMP3CoverUsesAuthenticatedThumbnail() async throws {
        let client = open()
        defer { client.clearSession() }
        try await pair(client)
        let cover = coverPNG(width: 640, height: 400)
        var response = AuthProtocol.Reply(contentType: "image/png", body: cover)
        AuthProtocol.handler = { req in
            XCTAssertEqual(req.url?.path, "/api/v1/files/41/stream")
            XCTAssertEqual(req.url?.query, "thumb=1")
            XCTAssertEqual(req.value(forHTTPHeaderField: "Cookie"), "sid=first")
            return response
        }
        let source = try await client.thumbnail(41, mp3Cover: true)
        XCTAssertEqual(try thumbnailSize(source), CGSize(width: 320, height: 200))

        for missing in [AuthProtocol.Reply(status: 204, body: Data()), .init(contentType: "audio/mpeg", body: cover)] {
            response = missing
            do {
                _ = try await client.thumbnail(41, mp3Cover: true)
                XCTFail("Expected an unavailable cover")
            } catch let error as MobileError {
                XCTAssertEqual(error.localizedDescription, "Thumbnail unavailable.")
            }
        }
    }

    func testDownloadedMP3PrefersFrontCoverOfflineAfterRelaunch() async throws {
        let paired = open()
        defer { paired.clearSession() }
        try await pair(paired)
        let library = try XCTUnwrap(paired.library)
        let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: false).appendingPathComponent(library.name)
        // ID3v2.3 APIC frames, a back cover followed by a front cover, then silent MPEG audio.
        var tag = Data()
        for (type, png) in [(UInt8(4), coverPNG(width: 40, height: 40)), (UInt8(3), coverPNG(width: 640, height: 400))] {
            let picture = Data("\0image/png\0".utf8) + Data([type, 0]) + png
            var size = UInt32(picture.count).bigEndian
            tag += Data("APIC".utf8) + withUnsafeBytes(of: &size) { Data($0) } + Data([0, 0]) + picture
        }
        let tagSize = [21, 14, 7, 0].map { UInt8((tag.count >> $0) & 127) }
        var mp3 = Data("ID3".utf8) + Data([3, 0, 0] + tagSize) + tag
        let frame = Data([0xff, 0xfb, 0x90, 0x64]) + Data(repeating: 0, count: 413)
        for _ in 0..<6 { mp3 += frame }
        let row: LibraryRow = ["ID": 41, "NAME": "Track.MP3", "SIZE": mp3.count, "MTIME": 10]
        let copy = FavoriteDownloads.Item(library: library.name, row: row).filename
        try mp3.write(to: directory.appendingPathComponent(copy))
        try JSONSerialization.data(withJSONObject: ["files": [row]]).write(to: directory.appendingPathComponent("library.json"))

        let restored = open()
        defer { restored.clearSession() }
        AuthProtocol.handler = { _ in
            XCTFail("A downloaded cover should be available without a server request")
            throw URLError(.notConnectedToInternet)
        }
        let source = try await restored.thumbnail(41, mp3Cover: true)
        XCTAssertEqual(try thumbnailSize(source), CGSize(width: 320, height: 200))
        let asset = try await restored.audioAsset(41, file: row)
        let duration = try await asset.load(.duration)
        XCTAssertGreaterThan(duration.seconds, 0)
    }

    func testCastRelayServesOnlyQueuedAudioAndPrefersDownloadedFavorites() async throws {
        let paired = open()
        defer { paired.clearSession() }
        try await pair(paired)
        let library = try XCTUnwrap(paired.library)
        let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: false).appendingPathComponent(library.name)
        let cached: LibraryRow = ["ID": 41, "NAME": "Cached.mp3", "SIZE": 6, "MTIME": 12]
        let online: LibraryRow = ["ID": 42, "NAME": "Online.mp3", "SIZE": 6, "MTIME": 13]
        let filename = FavoriteDownloads.Item(library: library.name, row: cached).filename
        try Data("abcdef".utf8).write(to: directory.appendingPathComponent(filename))
        try JSONSerialization.data(withJSONObject: ["files": [cached]]).write(to: directory.appendingPathComponent("library.json"))
        let client = open()
        defer { client.clearSession() }
        var upstreamRequests = 0
        var allowUpstream = false
        AuthProtocol.handler = { request in
            XCTAssertTrue(allowUpstream, "A downloaded Favorite must work without contacting the server")
            if request.url?.path == "/api/v1/auth/login" {
                return .init(fields: ["user": self.user, "csrf_token": "renewed"], cookie: "renewed")
            }
            upstreamRequests += 1
            XCTAssertEqual(request.url?.path, "/api/v1/files/42/stream")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "sid=renewed")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=2-4")
            return .init(status: 206, contentType: "audio/mpeg", body: Data("CDE".utf8), headers: ["Content-Range": "bytes 2-4/6"])
        }
        let relay = try CastAudioRelay(peer: "127.0.0.1", rows: [cached, online], session: client)
        try await relay.start()
        defer { relay.stop() }
        func fetch(_ url: URL, method: String = "GET", range: String? = nil) async throws -> (Data, HTTPURLResponse) {
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.setValue(range, forHTTPHeaderField: "Range")
            let (data, reply) = try await URLSession.shared.data(for: request)
            return (data, try XCTUnwrap(reply as? HTTPURLResponse))
        }
        let local = try relay.media(41).url
        let head = try await fetch(local, method: "HEAD")
        XCTAssertEqual(head.1.value(forHTTPHeaderField: "Content-Length"), "6")
        XCTAssertTrue(head.0.isEmpty)
        let suffix = try await fetch(local, range: "bytes=-3")
        XCTAssertEqual(suffix.1.statusCode, 206)
        XCTAssertEqual(suffix.0, Data("def".utf8))
        let invalid = try await fetch(local, range: "bytes=8-")
        XCTAssertEqual(invalid.1.statusCode, 416)
        let missing = try await fetch(local.deletingLastPathComponent().appendingPathComponent("41"))
        XCTAssertEqual(missing.1.statusCode, 404)
        XCTAssertEqual(upstreamRequests, 0)
        allowUpstream = true
        let streamed = try await fetch(relay.media(42).url, range: "bytes=2-4")
        XCTAssertEqual(streamed.0, Data("CDE".utf8))
        XCTAssertEqual(streamed.1.value(forHTTPHeaderField: "Content-Range"), "bytes 2-4/6")
        XCTAssertEqual(upstreamRequests, 1)
    }

    func testCastFolderServesCachedAndOnlineSongsFromOneSeekableFile() async throws {
        let paired = open()
        defer { paired.clearSession() }
        try await pair(paired)
        let library = try XCTUnwrap(paired.library)
        let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: false).appendingPathComponent(library.name)

        func tone(_ frequency: Double) throws -> Data {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100))
            buffer.frameLength = buffer.frameCapacity
            let samples = try XCTUnwrap(buffer.floatChannelData?[0])
            for frame in 0..<Int(buffer.frameLength) {
                samples[frame] = Float(0.25 * sin(2 * .pi * frequency * Double(frame) / format.sampleRate))
            }
            let file = directory.appendingPathComponent("tone.wav")
            defer { try? FileManager.default.removeItem(at: file) }
            do { try AVAudioFile(forWriting: file, settings: format.settings).write(from: buffer) }
            return try Data(contentsOf: file)
        }
        let first = try tone(220), second = try tone(660)
        let cached: LibraryRow = ["ID": 12, "NAME": "First.wav", "SIZE": first.count, "MTIME": 9]
        let online: LibraryRow = ["ID": 13, "NAME": "Second.wav", "SIZE": second.count, "MTIME": 10]
        try first.write(to: directory.appendingPathComponent(FavoriteDownloads.Item(library: library.name, row: cached).filename))
        try JSONSerialization.data(withJSONObject: ["files": [cached]]).write(to: directory.appendingPathComponent("library.json"))
        let client = open()
        defer { client.clearSession() }
        var downloads = 0
        AuthProtocol.handler = { request in
            if request.url?.path == "/api/v1/auth/login" {
                return .init(fields: ["user": self.user, "csrf_token": "renewed"], cookie: "renewed")
            }
            if request.url?.path == "/api/v1/folders" { throw URLError(.notConnectedToInternet) }
            if request.url?.path == "/api/v1/files/14/download" { throw URLError(.fileDoesNotExist) }
            XCTAssertEqual(request.url?.path, "/api/v1/files/13/download")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "sid=renewed")
            downloads += 1
            return .init(contentType: "audio/wav", body: second, headers: ["Content-Disposition": "attachment"])
        }
        let unavailable: LibraryRow = ["ID": 14, "NAME": "Missing.mp3", "SIZE": 6, "MTIME": 10]
        let rows = [cached, online, unavailable]
        let relay = try CastAudioRelay(peer: "127.0.0.1", rows: rows, session: client)
        try await relay.start()
        defer { relay.stop() }
        let url: URL, temporary: URL
        do {
            let audio = try await CastFolderAudio.prepare(rows, session: client)
            XCTAssertEqual(audio.chapters.map(\.id), [12, 13])
            XCTAssertEqual(audio.duration, 2, accuracy: 0.02)
            XCTAssertEqual(audio.chapter(at: 0.99).id, 12)
            XCTAssertEqual(audio.chapter(at: 1.0).id, 13)
            XCTAssertEqual(audio.chapter(at: 8).start, 1, accuracy: 0.01)
            url = try relay.publish(audio)
            temporary = audio.file
        }
        let (bytes, response) = try await URLSession.shared.data(from: url)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertEqual(http.mimeType, "audio/mp4")
        var range = URLRequest(url: url)
        range.setValue("bytes=-80", forHTTPHeaderField: "Range")
        let (tail, partial) = try await URLSession.shared.data(for: range)
        XCTAssertEqual((partial as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(tail, bytes.suffix(80))
        XCTAssertEqual(downloads, 1)
        relay.discardFolder()
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path))
        let (_, revoked) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((revoked as? HTTPURLResponse)?.statusCode, 404)

        // Decode what the receiver fetched, after revoking the only URL it needed.
        let received = directory.appendingPathComponent("received.m4a")
        try bytes.write(to: received)
        let file = try AVAudioFile(forReading: received)
        let rate = file.processingFormat.sampleRate
        for (offset, frequency) in [(0.25, 220.0), (1.25, 660.0)] {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(rate / 4)))
            file.framePosition = AVAudioFramePosition(offset * rate)
            try file.read(into: buffer)
            let samples = try XCTUnwrap(buffer.floatChannelData?[0])
            let frames = Int(buffer.frameLength)
            XCTAssertGreaterThan(frames, 1)
            guard frames > 1 else { return }
            let crossings = (1..<frames).filter { samples[$0 - 1] < 0 && samples[$0] >= 0 }.count
            XCTAssertEqual(Double(crossings) * rate / Double(frames), frequency, accuracy: 6)
        }
    }

    func testSlowFolderPreparationYieldsToOriginalAudioQueue() async throws {
        let client = open()
        defer { client.clearSession() }
        try await pair(client)
        var downloads = 0
        AuthProtocol.handler = { request in
            if request.url?.path == "/api/v1/folders" { throw URLError(.notConnectedToInternet) }
            XCTAssertEqual(request.url?.path, "/api/v1/files/1/download")
            downloads += 1
            return .init(stallUntilCancelled: true)
        }
        let rows: [LibraryRow] = (1...30).map { ["ID": $0, "NAME": "Track.mp3", "SIZE": 4096] }
        let start = ContinuousClock.now
        let folder = await CastFolderAudio.prepareForHandoff(rows, session: client)
        XCTAssertNil(folder)
        XCTAssertEqual(downloads, 1)
        XCTAssertLessThan(start.duration(to: .now), .seconds(10))
    }

    func testOfflineFolderPlaybackAdvancesWrapsAndStopsInEachMode() async throws {
        let paired = open()
        defer { paired.clearSession() }
        try await pair(paired)
        let library = try XCTUnwrap(paired.library)
        let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: false).appendingPathComponent(library.name)
        let recording = directory.appendingPathComponent("fixture.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3200))
        buffer.frameLength = buffer.frameCapacity
        do { try AVAudioFile(forWriting: recording, settings: format.settings).write(from: buffer) }
        let bytes = try Data(contentsOf: recording)
        let rows: [LibraryRow] = try (1...3).map { id in
            let row: LibraryRow = ["ID": id, "NAME": "Track \(id).wav", "SIZE": bytes.count, "MTIME": 10]
            try bytes.write(to: directory.appendingPathComponent(FavoriteDownloads.Item(library: library.name, row: row).filename))
            return row
        }
        try JSONSerialization.data(withJSONObject: ["files": rows]).write(to: directory.appendingPathComponent("library.json"))
        let restored = open()
        let player = FolderPlayback(session: restored)
        defer { player.stop(); restored.clearSession() }
        AuthProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }

        for mode in ["folder", "shuffle", "single", "loop"] {
            var visited: [Int] = []
            player.changed = { state in
                if let id = state["id"] as? Int, id > 0, visited.last != id { visited.append(id) }
            }
            try player.command(["command": "open", "ID": 2, "tracks": rows, "mode": mode])
            for _ in 0..<120 {
                try await Task.sleep(for: .milliseconds(50))
                if mode == "loop", visited.count >= 4 { break }
                let state = player.state
                if state["playing"] as? Bool == false, (state["position"] as? Double ?? 0) > 0.35,
                   state["hasNext"] as? Bool == false { break }
            }
            XCTAssertEqual(player.state["error"] as? String, "", mode)
            switch mode {
            case "folder": XCTAssertEqual(visited, [2, 3, 1])
            case "single": XCTAssertEqual(visited, [2])
            case "loop": XCTAssertEqual(Array(visited.prefix(4)), [2, 3, 1, 2])
            default:
                XCTAssertEqual(visited.first, 2)
                XCTAssertEqual(visited.sorted(), [1, 2, 3])
            }
            if mode != "loop" { XCTAssertEqual(player.state["playing"] as? Bool, false, mode) }
            player.stop()
        }
    }

    func testTOTPRelaunchAndExpiredMutationShareRenewal() async throws {
        let initial = open()
        defer { initial.clearSession() }
        try await pair(initial, totp: true)
        let client = open()
        defer { client.clearSession() }
        XCTAssertEqual(client.library?.name, initial.library?.name)
        var exchanges = 0
        var expired = false
        var writes = 0
        AuthProtocol.handler = { [self] req in
            if req.url?.lastPathComponent == "login" {
                XCTAssertEqual(req.httpMethod, "POST")
                XCTAssertEqual(req.value(forHTTPHeaderField: "Token"), token)
                XCTAssertNil(req.value(forHTTPHeaderField: "Cookie"))
                XCTAssertNil(req.value(forHTTPHeaderField: "X-CSRF-Token"))
                exchanges += 1
                return .init(fields: ["user": user, "csrf_token": "csrf-\(exchanges)"], cookie: "renewed-\(exchanges)")
            }
            XCTAssertNil(req.value(forHTTPHeaderField: "Token"))
            if expired && req.value(forHTTPHeaderField: "Cookie") == "sid=renewed-1" {
                return .init(status: req.httpMethod == "GET" ? 401 : 403)
            }
            XCTAssertEqual(req.value(forHTTPHeaderField: "Cookie"), "sid=renewed-\(exchanges)")
            if req.httpMethod == "POST" {
                XCTAssertEqual(req.value(forHTTPHeaderField: "X-CSRF-Token"), "csrf-\(exchanges)")
                writes += 1
            }
            return .init(fields: req.url?.lastPathComponent == "me" ? ["user": user] : [:])
        }
        let reads = try request("files")
        async let first = client.api(reads)
        async let second = client.api(reads)
        let replies = try await [first, second]
        XCTAssertEqual(replies.compactMap { $0["status"] as? Int }, [200, 200])
        XCTAssertEqual(exchanges, 1)
        expired = true
        let reply = try await client.api(request("folders", method: "POST", body: ["name": "example"]))
        XCTAssertEqual(reply["status"] as? Int, 200)
        XCTAssertEqual(exchanges, 2)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(client.library?.name, initial.library?.name)
        let download = try client.favoriteRequest(4)
        XCTAssertEqual(download.value(forHTTPHeaderField: "Cookie"), "sid=renewed-2")
        XCTAssertNil(download.value(forHTTPHeaderField: "Token"))
    }

    func testTransientFailurePreservesPairingAndRejectionRemovesIt() async throws {
        let initial = open()
        defer { initial.clearSession() }
        try await pair(initial)
        let client = open()
        defer { client.clearSession() }
        let library = try XCTUnwrap(client.library)
        for status in [429, 503, 401] {
            AuthProtocol.handler = { req in
                XCTAssertEqual(req.url?.lastPathComponent, "login")
                return .init(status: status)
            }
            do {
                let response = try await client.api(request("auth/me"))
                XCTAssertEqual(status, 401)
                XCTAssertEqual(response["status"] as? Int, 401)
            } catch let error as URLError {
                XCTAssertNotEqual(status, 401)
                XCTAssertEqual(error.code, .resourceUnavailable)
                XCTAssertTrue(client.library === library)
                XCTAssertEqual(open().library?.name, library.name)
            }
        }
        XCTAssertNil(client.profile)
        XCTAssertNil(open().library)
    }

    func testLegacyCookieWorksUntilExpiryThenNextSignInPairsDevice() async throws {
        let library = try OfflineLibrary()
        defer { library.purge() }
        let cookie: LibraryRow = ["Name": "sid", "Value": "legacy", "Path": "/", "Domain": "altus.invalid"]
        let record: LibraryRow = ["server": server.absoluteString, "cookies": [cookie],
                                  "profile": ["id": 12], "library": library.name]
        let bytes = try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0)
        let item: LibraryRow = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service + " authenticated session",
                                kSecValueData as String: bytes]
        XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
        let client = open()
        defer { client.clearSession() }
        var status = 200
        AuthProtocol.handler = { [self] req in
            XCTAssertEqual(req.url?.lastPathComponent, "me")
            XCTAssertEqual(req.value(forHTTPHeaderField: "Cookie"), "sid=legacy")
            XCTAssertNil(req.value(forHTTPHeaderField: "Token"))
            return .init(status: status, fields: status == 200 ? ["user": user] : [:])
        }
        let me = try await client.api(request("auth/me"))
        XCTAssertEqual(me["status"] as? Int, 200)
        XCTAssertEqual(client.library?.name, library.name)
        status = 401
        let denied = try await client.api(request("auth/me"))
        XCTAssertEqual(denied["status"] as? Int, 401)
        XCTAssertNil(client.profile)
        try await pair(client)
        let restored = open()
        XCTAssertEqual(restored.library?.name, client.library?.name)
        AuthProtocol.handler = { [self] req in
            XCTAssertEqual(req.value(forHTTPHeaderField: "Token"), token)
            return .init(fields: ["user": user, "csrf_token": "renewed"], cookie: "new")
        }
        try await restored.prepareSession()
    }

    func testForbiddenMutationIsNotReplayedWithAValidSession() async throws {
        let client = open()
        defer { client.clearSession() }
        try await pair(client)
        var paths = [String]()
        AuthProtocol.handler = { [self] req in
            let path = try XCTUnwrap(req.url?.lastPathComponent)
            paths.append(path)
            XCTAssertNil(req.value(forHTTPHeaderField: "Token"))
            return path == "me" ? .init(fields: ["user": user]) : .init(status: 403)
        }
        let reply = try await client.api(request("folders", method: "POST", body: ["name": "example"]))
        XCTAssertEqual(reply["status"] as? Int, 403)
        XCTAssertEqual(paths, ["folders", "me"])
        XCTAssertNotNil(client.profile)
    }

    func testRenewalRejectsADifferentAccount() async throws {
        let initial = open()
        defer { initial.clearSession() }
        try await pair(initial)
        let restored = open()
        AuthProtocol.handler = { _ in
            .init(fields: ["user": ["id": 77], "csrf_token": "other"], cookie: "other")
        }
        let reply = try await restored.api(request("auth/me"))
        XCTAssertEqual(reply["status"] as? Int, 401)
        XCTAssertNil(restored.library)
        XCTAssertNil(open().profile)
    }

    func testConnectionProbeExplainsFailuresAndPreservesServer() async {
        let client = open()
        let cases: [(String, (URLRequest) throws -> AuthProtocol.Reply)] = [
            ("hostname", { _ in throw URLError(.cannotFindHost) }),
            ("certificate", { _ in throw URLError(.serverCertificateUntrusted) }),
            ("too long", { _ in throw URLError(.timedOut) }),
            ("HTTP 503", { _ in .init(status: 503) }),
            ("Altus API", { _ in .init(fields: [:]) })
        ]
        for (message, handler) in cases {
            AuthProtocol.handler = handler
            do {
                try await client.connect("https://other.invalid")
                XCTFail("Unexpectedly accepted the server")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(message), error.localizedDescription)
                XCTAssertEqual(client.server, server)
            }
        }
    }

    func testChangeServerForgetsPairingAndRemovesDownloadedFavorites() async throws {
        let client = open()
        defer { client.clearSession() }
        try await pair(client)
        let library = try XCTUnwrap(client.library)
        let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: false).appendingPathComponent(library.name)
        try Data([42]).write(to: directory.appendingPathComponent("favorite.bin"))
        let loggedOut = expectation(description: "Old server received logout")
        AuthProtocol.handler = { req in
            if req.url?.lastPathComponent == "logout" {
                XCTAssertEqual(req.httpMethod, "POST")
                XCTAssertEqual(req.value(forHTTPHeaderField: "Cookie"), "sid=first")
                XCTAssertEqual(req.value(forHTTPHeaderField: "X-CSRF-Token"), "first")
                loggedOut.fulfill()
            }
            throw URLError(.notConnectedToInternet)
        }

        client.disconnect()
        XCTAssertNil(client.server)
        XCTAssertNil(client.profile)
        XCTAssertNil(client.library)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertNil(defaults.url(forKey: "altus.server"))
        // Even selecting the original server again must require a fresh sign-in.
        XCTAssertNil(open().profile)
        await fulfillment(of: [loggedOut], timeout: 3)
    }

    func testOfflineLogoutForgetsTheTokenOnThisDevice() async throws {
        let initial = open()
        defer { initial.clearSession() }
        try await pair(initial)
        let client = open()
        AuthProtocol.handler = { _ in
            XCTFail("A cold offline logout should not exchange the saved token.")
            throw URLError(.notConnectedToInternet)
        }
        let reply = try await client.api(request("auth/logout", method: "POST"))
        XCTAssertEqual(reply["status"] as? Int, 200)
        XCTAssertNil(client.library)
        let reopened = open()
        XCTAssertNil(reopened.profile)
        let me = try await reopened.api(request("auth/me"))
        XCTAssertEqual(me["status"] as? Int, 401)
    }
}
