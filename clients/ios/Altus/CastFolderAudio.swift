import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// A single seekable audio resource lets a Cast receiver buffer across track boundaries.
final class CastFolderAudio {
    struct Chapter {
        let id: Int
        let start: Double
        let duration: Double
    }

    let chapters: [Chapter]
    let file: URL
    let size: Int
    var duration: Double { chapters.last.map { $0.start + $0.duration } ?? 0 }

    private init(chapters: [Chapter], file: URL, size: Int) {
        self.chapters = chapters
        self.file = file
        self.size = size
    }

    private static let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("AltusCastAudio", isDirectory: true)

    // A terminated sender has no live relay that could still use these files.
    static func cleanPreviousSession() { try? FileManager.default.removeItem(at: scratch) }

    deinit { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    func chapter(at time: Double) -> Chapter {
        chapters.last(where: { $0.start <= time }) ?? chapters[0]
    }

    // Bound speculative downloads and scratch space. The remainder stays in the receiver queue.
    static func bufferablePrefix(_ rows: [LibraryRow]) -> [LibraryRow] {
        var remaining = 16 * 1024 * 1024
        return Array(rows.prefix(12).prefix { row in
            let size = OfflineLibrary.integer(row["SIZE"])
            guard size > 0, size <= remaining else { return false }
            remaining -= size
            return true
        })
    }

    @MainActor
    static func prepareForHandoff(_ rows: [LibraryRow], session: AltusSession) async -> CastFolderAudio? {
        let candidates = bufferablePrefix(rows)
        guard candidates.count >= 2, !Task.isCancelled else { return nil }
        let preparation = Task { try await prepare(candidates, session: session) }
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            preparation.cancel()
        }
        defer { timeout.cancel() }
        return await withTaskCancellationHandler {
            try? await preparation.value
        } onCancel: { preparation.cancel() }
    }

    @MainActor
    static func prepare(_ rows: [LibraryRow], session: AltusSession) async throws -> CastFolderAudio {
        guard rows.count >= 2, let library = session.library else { throw URLError(.resourceUnavailable) }
        let manager = FileManager.default
        let directory = scratch.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let inputs = directory.appendingPathComponent("inputs", isDirectory: true)
        try manager.createDirectory(at: inputs, withIntermediateDirectories: true,
                                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        let output = directory.appendingPathComponent("folder.mp4")
        do {
            let composition = AVMutableComposition()
            guard let audio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw URLError(.cannotCreateFile)
            }
            var chapters: [Chapter] = []
            var offset = CMTime.zero
            for (index, row) in rows.enumerated() {
                try Task.checkCancellation()
                guard session.library === library else { throw CancellationError() }
                do {
                    let track = try CastAudioRelay.Track(row)
                    let suffix = UTType(mimeType: track.type)?.preferredFilenameExtension ?? "audio"
                    let input = inputs.appendingPathComponent(String(index)).appendingPathExtension(suffix)
                    if let cached = library.localURL(for: row) {
                        try manager.linkItem(at: cached, to: input)
                    } else {
                        let downloaded = try await session.download(track.id, expectedSize: track.size)
                        defer { try? manager.removeItem(at: downloaded) }
                        try manager.moveItem(at: downloaded, to: input)
                    }
                    let asset = AVURLAsset(url: input, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                    guard let source = try await asset.loadTracks(withMediaType: .audio).first else { throw URLError(.cannotDecodeContentData) }
                    let range = try await source.load(.timeRange)
                    guard range.duration.seconds.isFinite, range.duration.seconds > 0 else { throw URLError(.cannotDecodeContentData) }
                    try audio.insertTimeRange(range, of: source, at: offset)
                    chapters.append(Chapter(id: track.id, start: offset.seconds, duration: range.duration.seconds))
                    offset = CMTimeAdd(offset, range.duration)
                } catch {
                    try Task.checkCancellation()
                    guard session.library === library, chapters.count >= 2 else { throw error }
                    // Keep the playable prefix. The receiver gets the rest as individual items.
                    break
                }
            }
            try Task.checkCancellation()
            guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetMediumQuality) else {
                throw URLError(.cannotCreateFile)
            }
            // The stereo AAC preset gives a speaker with limited buffer space more playing time.
            export.shouldOptimizeForNetworkUse = true
            if #available(iOS 18, *) {
                try await export.export(to: output, as: .mp4)
            } else {
                export.outputURL = output
                export.outputFileType = .mp4
                await withTaskCancellationHandler {
                    await export.export()
                } onCancel: { export.cancelExport() }
                guard export.status == .completed else { throw export.error ?? URLError(.cannotCreateFile) }
            }
            try Task.checkCancellation()
            guard session.library === library, let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
                throw URLError(.resourceUnavailable)
            }
            try manager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: output.path)
            try manager.removeItem(at: inputs)
            return CastFolderAudio(chapters: chapters, file: output, size: size)
        } catch {
            try? manager.removeItem(at: directory)
            throw error
        }
    }
}
