import AVFoundation
import MediaPlayer
import XCTest
@testable import Altus

@MainActor
final class OfflineLibraryTests: XCTestCase {
    func testCachedAudioCanPlayAfterRelaunch() async throws {
        let name = "Favorites-" + UUID().uuidString
        let manager = FileManager.default
        let support = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let root = support.appendingPathComponent(name)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }

        let recording = root.appendingPathComponent("track.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000))
        buffer.frameLength = buffer.frameCapacity
        do {
            let writer = try AVAudioFile(forWriting: recording, settings: format.settings)
            try writer.write(from: buffer)
        }
        let bytes = UUID().uuidString
        try manager.moveItem(at: recording, to: root.appendingPathComponent(bytes))
        let size = try XCTUnwrap(root.appendingPathComponent(bytes).resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let row: LibraryRow = ["ID": 4, "NAME": "track.wav", "SIZE": size, "MTIME": 10]
        let manifest: LibraryRow = ["files": [row], "copies": ["4": bytes], "versions": ["4": "10-" + String(size)]]
        try JSONSerialization.data(withJSONObject: manifest).write(to: root.appendingPathComponent("library.json"))

        let restored = try OfflineLibrary(restoring: name)
        XCTAssertEqual(restored.availability(for: [4])["4"], "Available offline")
        let playable = try XCTUnwrap(restored.audioURL(4, extension: "wav"))
        let duration = try await AVURLAsset(url: playable).load(.duration)
        XCTAssertEqual(duration.seconds, 1, accuracy: 0.01)
        let player = Playback()
        try player.open(id: 4, name: "track.wav", size: size, asset: AVURLAsset(url: playable))
        XCTAssertEqual(player.state["size"] as? Int, size)
        let center = MPNowPlayingInfoCenter.default()
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "track.wav")
        try player.control("pause", position: nil)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Float, 0)
        player.stop()
        XCTAssertNil(center.nowPlayingInfo)
        XCTAssertThrowsError(try restored.audioURL(4, extension: "../wav"))
        restored.purge()
        XCTAssertFalse(manager.fileExists(atPath: playable.path))
    }

    func testIncomingFilesWithMatchingNamesRemainDistinct() throws {
        let input = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("txt")
        defer { try? FileManager.default.removeItem(at: input) }
        try Data("one".utf8).write(to: input)
        let first = try SharedInbox.file(SharedInbox.stage(input, suggestedName: "Résumé.txt"))
        defer { try? FileManager.default.removeItem(at: first.deletingLastPathComponent()) }
        try Data("two".utf8).write(to: input)
        let second = try SharedInbox.file(SharedInbox.stage(input, suggestedName: "Résumé.txt"))
        defer { try? FileManager.default.removeItem(at: second.deletingLastPathComponent()) }
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first.lastPathComponent, second.lastPathComponent)
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "one")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "two")
    }
}
