import Foundation
import UIKit
@preconcurrency import GoogleCastDynamic

@MainActor
final class CastPlayback: NSObject, @preconcurrency GCKSessionManagerListener, @preconcurrency GCKRemoteMediaClientListener, @preconcurrency GCKRequestDelegate {
    private let context = GCKCastContext.sharedInstance()
    private var client: GCKRemoteMediaClient?
    private var relay: CastAudioRelay?
    private var queueID: String?
    private var submittedID: String?
    private var submittingLoad = false
    private var preparing = false
    private var pendingPlay: Bool?
    private var pendingSeek: Double?
    private var observedLastID: Int?
    private var lastTrackID: Int?
    private var pending: GCKRequest?
    private var reply: CheckedContinuation<Void, Error>?
    private var timer: Timer?
    var connected: (() -> Void)?
    var connectionFailed: (() -> Void)?
    var disconnected: (() -> Void)?
    var updated: ((Int, Double, Double, Bool, Bool, Bool) -> Void)?

    override init() {
        super.init()
        context.sessionManager.add(self)
        attach(context.sessionManager.currentCastSession?.remoteMediaClient)
    }

    var isConnected: Bool { context.sessionManager.currentCastSession?.connectionState == .connected && client != nil }
    var deviceName: String { context.sessionManager.currentCastSession?.device.friendlyName ?? "Cast device" }

    func showDevices() {
        context.discoveryManager.startDiscovery()
        context.presentCastDialog()
    }

    private func attach(_ next: GCKRemoteMediaClient?) {
        client?.remove(self)
        client = next
        client?.add(self)
    }

    func sessionManager(_ sessionManager: GCKSessionManager, didStart session: GCKCastSession) {
        attach(session.remoteMediaClient)
        connected?()
    }

    func sessionManager(_ sessionManager: GCKSessionManager, didResumeSession session: GCKSession) {
        attach(session.remoteMediaClient)
        if client != nil { connected?() }
        report()
    }

    func sessionManager(_ sessionManager: GCKSessionManager, didFailToStart session: GCKCastSession, withError error: Error) {
        connectionFailed?()
    }

    func sessionManager(_ sessionManager: GCKSessionManager, didEnd session: GCKCastSession, withError error: Error?) {
        attach(nil)
        clear()
        disconnected?()
    }

    // Each message stays well inside Cast's 64 KB limit, including long filenames and URLs.
    func load(_ rows: [LibraryRow], loop: Bool, position: Double, playing: Bool, session: AltusSession) async throws {
        guard let client, let server = session.server else { throw MobileError.message("Select a Cast device.") }
        var setup = UIBackgroundTaskIdentifier.invalid
        func finishSetup() {
            if setup != .invalid { UIApplication.shared.endBackgroundTask(setup); setup = .invalid }
        }
        setup = UIApplication.shared.beginBackgroundTask(withName: "Send Cast queue") { finishSetup() }
        defer { finishSetup() }
        cancelRequest()
        if let submittedID, let data = client.mediaStatus?.mediaInformation?.customData as? LibraryRow,
           data["altusQueue"] as? String == submittedID { client.pause() }
        relay?.stop()
        relay = nil
        let tag = UUID().uuidString
        queueID = tag
        preparing = true
        pendingPlay = nil
        pendingSeek = nil
        observedLastID = nil
        lastTrackID = loop ? nil : rows.last.map { OfflineLibrary.integer($0["ID"]) }
        if let peer = context.sessionManager.currentCastSession?.device.networkAddress.ipAddress {
            do {
                let local = try CastAudioRelay(peer: peer, rows: rows, session: session)
                relay = local
                try await local.start()
            } catch {
                guard queueID == tag else { throw CancellationError() }
                relay?.stop()
                relay = nil
            }
        }
        try Task.checkCancellation()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.report() }
        }
        let local = relay
        func sendQueue(_ tracks: ArraySlice<LibraryRow>, startingWith folderItem: GCKMediaQueueItem? = nil) async throws {
            var remaining = tracks
            var first = true
            repeat {
                try Task.checkCancellation()
                var items = first ? folderItem.map { [$0] } ?? [] : []
                let batch = remaining.prefix(24 - items.count)
                let tickets = local == nil ? try await session.castTickets(batch.map { OfflineLibrary.integer($0["ID"]) }) : [:]
                try Task.checkCancellation()
                guard queueID == tag, self.client === client else { throw CancellationError() }
                for row in batch {
                    let id = OfflineLibrary.integer(row["ID"])
                    let url: URL, type: String
                    if let local {
                        (url, type) = try local.media(id)
                    } else {
                        guard let ticket = tickets[String(id)], let query = ticket["query"] as? String,
                              let contentType = ticket["type"] as? String,
                              var parts = URLComponents(url: server.appendingPathComponent("api/v1/cast/media"), resolvingAgainstBaseURL: false) else {
                            throw MobileError.message("A queued track is unavailable. Reopen the folder and try again.")
                        }
                        parts.percentEncodedQuery = query
                        guard let direct = parts.url else { throw URLError(.badURL) }
                        url = direct
                        type = contentType
                    }
                    items.append(Self.queueItem(id: id, title: row["NAME"] as? String ?? "", url: url, type: type, tag: tag))
                }
                if first {
                    submittedID = tag
                    submittingLoad = true
                    defer { if queueID == tag { submittingLoad = false } }
                    let start = pendingSeek ?? position, autoplay = pendingPlay ?? playing
                    try await wait(for: client.loadMedia(with: Self.queueLoad(items, loop: loop, position: start, playing: autoplay)))
                    guard queueID == tag else { throw CancellationError() }
                    preparing = false
                    if let pendingSeek, pendingSeek != start { control("seek", position: pendingSeek) }
                    if let pendingPlay, pendingPlay != autoplay { control(pendingPlay ? "resume" : "pause", position: nil) }
                    pendingSeek = nil
                    pendingPlay = nil
                    report()
                    first = false
                } else {
                    try await wait(for: client.queueInsert(items, beforeItemWithID: kGCKMediaQueueInvalidItemID))
                }
                remaining = remaining.dropFirst(batch.count)
            } while !remaining.isEmpty
        }

        // Give the receiver one bufferable resource before playback starts. A suspended
        // sender may never see the transition at which the receiver requests a second URL.
        if let local, let folder = await CastFolderAudio.prepareForHandoff(rows, session: session),
           let url = try? local.publish(folder) {
            let item = Self.queueItem(id: folder.chapters[0].id, title: "Altus music folder", url: url,
                                      type: "audio/mp4", tag: tag, folderDuration: folder.duration)
            do {
                try await sendQueue(rows.dropFirst(folder.chapters.count), startingWith: item)
                return
            } catch {
                try Task.checkCancellation()
                guard preparing, queueID == tag, self.client === client, isConnected else { throw error }
                // If this receiver rejects the initial load, play the original files.
                local.discardFolder()
            }
        }
        try await sendQueue(rows[...])
    }

    static func queueItem(id: Int, title: String, url: URL, type: String, tag: String, folderDuration: Double? = nil) -> GCKMediaQueueItem {
        let media = GCKMediaInformationBuilder(contentURL: url)
        media.contentID = url.absoluteString
        media.contentType = type
        media.streamType = .buffered
        let metadata = GCKMediaMetadata(metadataType: .musicTrack)
        metadata.setString(title, forKey: kGCKMetadataKeyTitle)
        media.metadata = metadata
        var data: LibraryRow = ["altusQueue": tag, "id": id]
        if let folderDuration {
            data["folderAudio"] = true
            media.streamDuration = folderDuration
        }
        media.customData = data
        let item = GCKMediaQueueItemBuilder()
        item.mediaInformation = media.build()
        item.autoplay = true
        item.preloadTime = 30
        return item.build()
    }

    static func queueLoad(_ items: [GCKMediaQueueItem], loop: Bool, position: Double, playing: Bool) -> GCKMediaLoadRequestData {
        let queue = GCKMediaQueueDataBuilder(queueType: .playlist)
        queue.items = items
        queue.startIndex = 0
        queue.startTime = position
        queue.repeatMode = loop ? .all : .off
        let load = GCKMediaLoadRequestDataBuilder()
        load.queueData = queue.build()
        load.autoplay = NSNumber(value: playing)
        load.startTime = position
        return load.build()
    }

    private func wait(for request: GCKRequest) async throws {
        if !request.inProgress {
            if let error = request.error { throw error }
            return
        }
        try await withCheckedThrowingContinuation { continuation in
            pending = request
            reply = continuation
            request.delegate = self
        }
    }

    private func cancelRequest() {
        pending?.delegate = nil
        pending?.cancel()
        pending = nil
        reply?.resume(throwing: CancellationError())
        reply = nil
    }

    func requestDidComplete(_ request: GCKRequest) { finish(request, error: nil) }
    func request(_ request: GCKRequest, didFailWithError error: GCKError) {
        finish(request, error: MobileError.message("The Cast device could not load the audio. Check its Wi-Fi connection and try again."))
    }
    func request(_ request: GCKRequest, didAbortWith abortReason: GCKRequestAbortReason) {
        finish(request, error: MobileError.message("The Cast request was interrupted."))
    }
    private func finish(_ request: GCKRequest, error: Error?) {
        guard request === pending else { return }
        pending = nil
        if let error { reply?.resume(throwing: error) } else { reply?.resume() }
        reply = nil
    }

    func remoteMediaClient(_ client: GCKRemoteMediaClient, didUpdate mediaStatus: GCKMediaStatus?) { report() }

    private func report() {
        guard !preparing, let queueID, let client else { return }
        guard let status = client.mediaStatus, let info = status.mediaInformation,
              let data = info.customData as? LibraryRow, data["altusQueue"] as? String == queueID else {
            // A receiver can briefly omit the current item while loading its successor.
            let idle = client.mediaStatus
            if let observedLastID, idle == nil || (idle?.playerState == .idle && idle?.idleReason == .finished) {
                updated?(observedLastID, 0, 0, false, true, false)
                self.observedLastID = nil
            }
            return
        }
        let ended = status.playerState == .idle && status.idleReason == .finished
        let raw = client.approximateStreamPosition()
        var position = raw.isFinite ? max(0, raw) : 0
        var duration = info.streamDuration.isFinite ? max(0, info.streamDuration) : 0
        var id = OfflineLibrary.integer(data["id"])
        var lastIDInItem = id
        if data["folderAudio"] as? Bool == true, let folder = relay?.folderAudio {
            lastIDInItem = folder.chapters.last?.id ?? id
            let chapter = folder.chapter(at: ended ? folder.duration : position)
            id = chapter.id
            duration = chapter.duration
            position = ended ? duration : min(duration, max(0, position - chapter.start))
        }
        observedLastID = lastIDInItem == lastTrackID ? lastIDInItem : nil
        if ended && (id != lastTrackID || status.loadingItemID != kGCKMediaQueueInvalidItemID) { return }
        updated?(id, position, duration, [.playing, .buffering, .loading].contains(status.playerState), ended,
                 status.playerState == .idle && status.idleReason == .error)
    }

    func playTrack(_ id: Int) -> Bool {
        guard !preparing, let client, let queueID, let status = client.mediaStatus,
              [.playing, .paused, .buffering].contains(status.playerState),
              let data = status.mediaInformation?.customData as? LibraryRow,
              data["altusQueue"] as? String == queueID, data["folderAudio"] as? Bool == true,
              let chapter = relay?.folderAudio?.chapters.first(where: { $0.id == id }) else { return false }
        let options = GCKMediaSeekOptions()
        options.interval = chapter.start
        options.resumeState = .play
        client.seek(with: options)
        return true
    }

    func control(_ action: String, position: Double?) {
        guard let client, let queueID else { return }
        if preparing {
            if action == "seek" { pendingSeek = position }
            else { pendingPlay = action == "resume" }
            return
        }
        guard queueID == submittedID else { return }
        let data = client.mediaStatus?.mediaInformation?.customData as? LibraryRow
        guard submittingLoad || data?["altusQueue"] as? String == queueID else { return }
        switch action {
        case "pause": client.pause()
        case "resume": client.play()
        case "seek":
            guard let position, position.isFinite else { return }
            let options = GCKMediaSeekOptions()
            if data?["folderAudio"] as? Bool == true, let folder = relay?.folderAudio {
                let chapter = folder.chapter(at: client.approximateStreamPosition())
                options.interval = chapter.start + min(chapter.duration, max(0, position))
            } else { options.interval = max(0, position) }
            client.seek(with: options)
        default: break
        }
    }

    func clear(disconnect: Bool = false) {
        relay?.stop()
        relay = nil
        let data = client?.mediaStatus?.mediaInformation?.customData as? LibraryRow
        let ownsMedia = submittedID != nil && data?["altusQueue"] as? String == submittedID
        let stopMedia = submittingLoad || ownsMedia
        queueID = nil
        preparing = false
        observedLastID = nil
        if disconnect && isConnected { context.sessionManager.endSessionAndStopCasting(stopMedia) }
        else if stopMedia { client?.stop() }
        submittedID = nil
        submittingLoad = false
        cancelRequest()
        timer?.invalidate()
        timer = nil
    }
}
