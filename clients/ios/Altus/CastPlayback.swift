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
    private var observedID: Int?
    private var lastTrackID: Int?
    private var receiverPaused = false
    private var pending: GCKRequest?
    private var reply: CheckedContinuation<Void, Error>?
    private var timer: Timer?
    var connected: (() -> Void)?
    var connectionFailed: (() -> Void)?
    var transferExpired: (() -> Void)?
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
        relay?.stop()
        relay = nil
        let tag = UUID().uuidString
        queueID = tag
        preparing = true
        pendingPlay = nil
        pendingSeek = nil
        observedID = nil
        lastTrackID = loop ? nil : rows.last.map { OfflineLibrary.integer($0["ID"]) }
        receiverPaused = !playing
        if let peer = context.sessionManager.currentCastSession?.device.networkAddress.ipAddress {
            do {
                let local = try CastAudioRelay(peer: peer, rows: rows, session: session)
                relay = local
                local.prepareTransfer(to: deviceName) { [weak self] in
                    guard let self, queueID == tag else { return }
                    clear()
                    transferExpired?()
                }
                if playing { local.transfer?.begin() }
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
        for start in stride(from: 0, to: rows.count, by: 24) {
            let batch = rows[start..<min(start + 24, rows.count)]
            let tickets = relay == nil ? try await session.castTickets(batch.map { OfflineLibrary.integer($0["ID"]) }) : [:]
            try Task.checkCancellation()
            guard queueID == tag, self.client === client else { throw CancellationError() }
            let items = try batch.map { row -> GCKMediaQueueItem in
                let id = OfflineLibrary.integer(row["ID"])
                let url: URL, type: String
                if let relay {
                    (url, type) = try relay.media(id)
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
                return Self.queueItem(id: id, title: row["NAME"] as? String ?? "", url: url, type: type, tag: tag)
            }
            if start == 0 {
                submittedID = tag
                submittingLoad = true
                defer { if submittedID == tag { submittingLoad = false } }
                try await wait(for: client.loadMedia(with: Self.queueLoad(items, loop: loop, position: position, playing: playing)))
                guard queueID == tag else { throw CancellationError() }
                preparing = false
                if let pendingSeek { control("seek", position: pendingSeek) }
                if let pendingPlay { control(pendingPlay ? "resume" : "pause", position: nil) }
                report()
            } else {
                try await wait(for: client.queueInsert(items, beforeItemWithID: kGCKMediaQueueInvalidItemID))
            }
        }
    }

    static func queueItem(id: Int, title: String, url: URL, type: String, tag: String) -> GCKMediaQueueItem {
        let media = GCKMediaInformationBuilder(contentURL: url)
        media.contentID = url.absoluteString
        media.contentType = type
        media.streamType = .buffered
        let metadata = GCKMediaMetadata(metadataType: .musicTrack)
        metadata.setString(title, forKey: kGCKMetadataKeyTitle)
        media.metadata = metadata
        media.customData = ["altusQueue": tag, "id": id]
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
        finish(request, error: MobileError.message("The Cast device could not load the queue. Check that it can reach your Altus server."))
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
            if let observedID, observedID == lastTrackID, client.mediaStatus == nil {
                relay?.transfer?.end(success: true)
                updated?(observedID, 0, 0, false, true, false)
                self.observedID = nil
            }
            return
        }
        let id = OfflineLibrary.integer(data["id"])
        observedID = id
        let ended = status.playerState == .idle && status.idleReason == .finished
        if ended && (id != lastTrackID || status.loadingItemID != kGCKMediaQueueInvalidItemID) { return }
        let paused = status.playerState == .paused
        if ended || status.playerState == .idle && status.idleReason == .error {
            relay?.transfer?.end(success: ended)
        } else if paused && !receiverPaused {
            relay?.transfer?.end()
        } else if receiverPaused && status.playerState == .playing {
            relay?.transfer?.begin()
        }
        if paused || status.playerState == .playing { receiverPaused = paused }
        let position = client.approximateStreamPosition()
        updated?(id, position.isFinite ? max(0, position) : 0,
                 info.streamDuration.isFinite ? max(0, info.streamDuration) : 0,
                 [.playing, .buffering, .loading].contains(status.playerState),
                 ended,
                 status.playerState == .idle && status.idleReason == .error)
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
        case "resume":
            relay?.transfer?.begin()
            client.play()
        case "seek":
            guard let position, position.isFinite else { return }
            let options = GCKMediaSeekOptions()
            options.interval = max(0, position)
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
        observedID = nil
        if disconnect && isConnected { context.sessionManager.endSessionAndStopCasting(stopMedia) }
        else if stopMedia { client?.stop() }
        submittedID = nil
        submittingLoad = false
        cancelRequest()
        timer?.invalidate()
        timer = nil
    }
}
