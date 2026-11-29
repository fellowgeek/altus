import AVFoundation
import MediaPlayer
import PDFKit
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
        try await player.open(id: 4, name: "track.wav", size: size, asset: AVURLAsset(url: playable))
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

    func testTransferLogIsScopedToLibraryAndCanBeClearedAfterRelaunch() throws {
        let library = try OfflineLibrary()
        let other = try OfflineLibrary()
        defer { library.purge(); other.purge() }
        library.recordError("Upload", "Connection interrupted")
        let restored = try OfflineLibrary(restoring: library.name)
        XCTAssertEqual(restored.transferLogs.first?["message"] as? String, "Connection interrupted")
        XCTAssertTrue(other.transferLogs.isEmpty)
        restored.clearLogs()
        XCTAssertTrue(library.transferLogs.isEmpty)
    }

    func testScannedPagesAreStagedAsOnePDF() throws {
        let sizes = [CGSize(width: 100, height: 200), CGSize(width: 180, height: 100)]
        let id = try ScannedDocument.stage(pageCount: sizes.count) { index in
            UIGraphicsImageRenderer(size: sizes[index]).image { context in
                UIColor.white.setFill()
                context.fill(CGRect(origin: .zero, size: sizes[index]))
            }
        }
        let file = try SharedInbox.file(id)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let pdf = try XCTUnwrap(PDFDocument(url: file))
        XCTAssertEqual(file.pathExtension, "pdf")
        XCTAssertEqual(pdf.pageCount, 2)
        XCTAssertEqual(pdf.page(at: 0)?.bounds(for: .mediaBox).height, 792)
        XCTAssertEqual(pdf.page(at: 1)?.bounds(for: .mediaBox).width, 792)
    }

    func testCompletedBackgroundTransferIsAvailableAfterRelaunch() throws {
        let manager = FileManager.default
        let name = "Favorites-" + UUID().uuidString
        let root = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent(name)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let rows = [1, 2].map { ["ID": $0, "SIZE": 3, "MTIME": 7] }
        let manifest = try JSONSerialization.data(withJSONObject: ["files": rows])
        try manifest.write(to: root.appendingPathComponent("library.json"))
        let completed = FavoriteDownloads.Item(library: name, row: rows[0])
        try Data("one".utf8).write(to: root.appendingPathComponent(completed.filename))
        let library = try OfflineLibrary(restoring: name)
        XCTAssertEqual(library.availability(for: [1, 2, 3]), ["1": "Available offline", "2": "Download pending"])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(library.localURL(1))), Data("one".utf8))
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
