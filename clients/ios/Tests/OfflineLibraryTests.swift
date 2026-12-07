import AVFoundation
import MediaPlayer
import PDFKit
import WebKit
import XCTest
@testable import Altus

@MainActor
final class OfflineLibraryTests: XCTestCase {
    func testFirstCastLoadPreloadsTheFollowingTrackAndPreservesHandoffPosition() throws {
        let items = try [81, 82].map { id in
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:4100/\(id)"))
            return CastPlayback.queueItem(id: id, title: "Track \(id)", url: url, type: "audio/mpeg", tag: "folder")
        }
        let load = CastPlayback.queueLoad(items, loop: false, position: 19, playing: true)
        let queue = try XCTUnwrap(load.queueData)
        let tracks = try XCTUnwrap(queue.items)
        XCTAssertEqual(tracks.map { $0.mediaInformation.contentID }, items.map { $0.mediaInformation.contentURL?.absoluteString })
        XCTAssertEqual(tracks.count, 2)
        XCTAssertTrue(tracks.allSatisfy { $0.autoplay && $0.preloadTime > 0 })
        XCTAssertTrue(tracks.allSatisfy { !$0.startTime.isFinite || $0.startTime <= 0 })
        XCTAssertEqual(queue.startIndex, 0)
        XCTAssertEqual(queue.startTime, 19)
        XCTAssertEqual(queue.repeatMode, .off)
        XCTAssertEqual(load.startTime, 19)
        XCTAssertEqual(load.autoplay, true)
        let pausedLoop = CastPlayback.queueLoad(items, loop: true, position: 3, playing: false)
        XCTAssertEqual(pausedLoop.autoplay, false)
        XCTAssertEqual(pausedLoop.queueData?.repeatMode, .all)
    }

    func testCastFolderPreparationLimitsAndReceiverMetadata() throws {
        let size = 10 * 1024 * 1024
        let rows: [LibraryRow] = [["ID": 1, "SIZE": size], ["ID": 2, "SIZE": 4], ["ID": 3, "SIZE": size], ["ID": 4, "SIZE": 4]]
        XCTAssertEqual(CastFolderAudio.bufferablePrefix(rows).map { OfflineLibrary.integer($0["ID"]) }, [1, 2])
        XCTAssertTrue(CastFolderAudio.bufferablePrefix([["SIZE": 0]] + rows).isEmpty)
        XCTAssertEqual(CastFolderAudio.bufferablePrefix(Array(repeating: ["SIZE": 8], count: 30)).count, 12)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:4100/folder"))
        let item = CastPlayback.queueItem(id: 1, title: "Altus music folder", url: url, type: "audio/mp4", tag: "test", folderDuration: 120)
        let info = item.mediaInformation
        XCTAssertEqual((info.customData as? LibraryRow)?["folderAudio"] as? Bool, true)
        XCTAssertEqual(info.streamDuration, 120)
        XCTAssertEqual(info.streamType, .buffered)
        let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        XCTAssertFalse(permitted.contains { $0.contains("cast") })
    }

    func testBundledWebInterfaceLoadsScriptsAndStyles() async throws {
        let controller = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { ($0.delegate as? SceneDelegate)?.window?.rootViewController as? AltusController }
            .first)
        let ready = """
            typeof window.AltusMobile?.refreshConnection === 'function' &&
            getComputedStyle(document.documentElement).getPropertyValue('--space-12').trim() === '48px' &&
            getComputedStyle(document.querySelector('.privacy-policy-link')).minHeight === '48px'
            """
        for _ in 0..<100 {
            if (try? await controller.webView.evaluateJavaScript(ready) as? Bool) == true { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("The bundled scripts and styles did not load in the app web view.")
    }

    func testParentFolderTileKeepsItsHeightWhenAlone() async throws {
        let controller = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { ($0.delegate as? SceneDelegate)?.window?.rootViewController as? AltusController }
            .first)
        let script = """
            (() => {
                if (document.readyState !== 'complete' || !document.querySelector('.folders-grid')) return null;
                const grid = document.createElement('div');
                grid.className = 'folders-grid';
                grid.style.cssText = 'position:absolute; visibility:hidden; width:320px';
                grid.innerHTML = '<button type="button" class="folder-card folder-card-parent"><span class="folder-card-main"><span class="folder-name">Up one level</span></span></button>';
                document.body.append(grid);
                try {
                    const parent = grid.firstElementChild;
                    const alone = parent.getBoundingClientRect().height;
                    grid.insertAdjacentHTML('beforeend', '<div class="folder-card"><div class="folder-card-main"><span class="folder-name">Photos</span></div><div class="folder-actions-row"><button class="folder-menu-btn">More</button></div></div>');
                    return [alone, parent.getBoundingClientRect().height, grid.lastElementChild.getBoundingClientRect().height];
                } finally {
                    grid.remove();
                }
            })()
            """
        for _ in 0..<100 {
            if let heights = try? await controller.webView.evaluateJavaScript(script) as? [Double], heights.count == 3 {
                XCTAssertGreaterThanOrEqual(heights[0], 48)
                XCTAssertEqual(heights[0], heights[1], "The parent tile should keep its height when a folder is added.")
                XCTAssertEqual(heights[0], heights[2], "The parent tile should match a regular folder tile.")
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("Could not measure the folder tiles in the app web view.")
    }

    func testMaterialSymbolsRenderIconNamesAsSingleGlyphs() async throws {
        let controller = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { ($0.delegate as? SceneDelegate)?.window?.rootViewController as? AltusController }
            .first)
        let script = """
            const faces = await document.fonts.load('20px "Material Symbols Outlined"');
            if (!faces.length) return false;
            const icon = document.createElement('span');
            icon.className = 'material-symbols-outlined';
            icon.style.cssText = 'position:absolute; visibility:hidden; font-size:20px';
            document.body.append(icon);
            try {
                return ['folder', 'more_vert', 'picture_as_pdf'].every(name => {
                    icon.textContent = name;
                    const width = icon.getBoundingClientRect().width;
                    return width >= 19 && width <= 21;
                });
            } finally { icon.remove(); }
            """
        let rendered: Any = try await withCheckedThrowingContinuation { continuation in
            controller.webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: .page) {
                continuation.resume(with: $0)
            }
        }
        XCTAssertEqual(rendered as? Bool, true)
    }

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

    func testFavoriteErrorsIdentifyCurrentAndHistoricalFiles() throws {
        let library = try OfflineLibrary()
        defer { library.purge() }
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                              appropriateFor: nil, create: false).appendingPathComponent(library.name)
        let manifest = root.appendingPathComponent("library.json")
        let row: LibraryRow = ["ID": 721, "NAME": "Track.mp3", "PATH": "Music/Track.mp3", "SIZE": 4096, "MTIME": 1]
        try JSONSerialization.data(withJSONObject: ["files": [row]]).write(to: manifest)
        library.recordError("Favorite download · #721", "Earlier error")
        let restored = try OfflineLibrary(restoring: library.name)
        XCTAssertEqual(restored.transferLogs.first?["filePath"] as? String, "Music/Track.mp3")
        XCTAssertEqual(restored.transferLogs.first?["currentDetails"] as? Bool, true)
        NotificationCenter.default.post(name: FavoriteDownloads.completed, object: library.name,
            userInfo: ["id": 721, "version": "1-4096", "error": "Transfer failed"])
        try JSONSerialization.data(withJSONObject: ["files": []]).write(to: manifest)
        let logs = try OfflineLibrary(restoring: library.name).transferLogs
        XCTAssertEqual(logs.count, 2)
        XCTAssertEqual(logs[0]["filePath"] as? String, "Music/Track.mp3")
        XCTAssertEqual(logs[0]["fileSize"] as? Int, 4096)
        XCTAssertNil(logs[0]["currentDetails"])
        XCTAssertNil(logs[1]["filePath"])
    }

    func testCapturedPhotoStagesAJPEGForTheOpenFolder() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let sensorImage = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 80), format: format).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
        }
        let photo = UIImage(cgImage: try XCTUnwrap(sensorImage.cgImage), scale: 1, orientation: .right)
        let target = SharedInbox.Destination(library: UUID().uuidString, folder: 19)
        defer { SharedInbox.discardUploads(for: target.library) }
        let id = try CameraCapture.stagePhoto(photo, destination: target)
        let file = try SharedInbox.file(id)
        XCTAssertTrue(file.lastPathComponent.hasPrefix("Photo "))
        XCTAssertEqual(file.pathExtension, "jpg")
        let data = try Data(contentsOf: file)
        XCTAssertTrue(data.starts(with: [0xff, 0xd8]))
        XCTAssertEqual(try XCTUnwrap(UIImage(data: data)).size, photo.size)
        let row = try XCTUnwrap(SharedInbox.list(library: target.library).first { $0["id"] as? String == id })
        XCTAssertEqual(row["folder"] as? Int, 19)
        XCTAssertEqual(row["attempted"] as? Bool, false)
    }

    func testScannedPagesAreStagedAsOnePDF() throws {
        let sizes = [CGSize(width: 100, height: 200), CGSize(width: 180, height: 100)]
        let id = try CameraCapture.stageScan(pageCount: sizes.count) { index in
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

    func testPickedFileKeepsItsDestinationUntilUploaded() throws {
        let library = try OfflineLibrary()
        defer { library.purge() }
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: source) }
        try Data("selected".utf8).write(to: source)
        let target = SharedInbox.Destination(library: library.name, folder: 72)
        let id = try SharedInbox.stage(source, suggestedName: "Notes.txt", destination: target)
        let queued = try XCTUnwrap(SharedInbox.list(library: library.name).first { $0["id"] as? String == id })
        XCTAssertEqual(queued["folder"] as? Int, 72)
        XCTAssertEqual(queued["name"] as? String, "Notes.txt")
        XCTAssertEqual(queued["attempted"] as? Bool, false)
        XCTAssertFalse(try SharedInbox.list(library: "another library").contains { $0["id"] as? String == id })
        XCTAssertEqual(try Data(contentsOf: SharedInbox.file(id)), Data("selected".utf8))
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
