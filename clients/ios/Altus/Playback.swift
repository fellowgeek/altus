import AVFoundation
import MediaPlayer

@MainActor
final class Playback: NSObject {
    private let player = AVPlayer()
    private let sessionQueue = DispatchQueue(label: "app.altus.audio-session", qos: .userInitiated)
    private var pendingOpen: UUID?
    private var sessionActive = false
    private var metadata: [String: Any] = [:]
    private var metadataTask: Task<Void, Never>?
    private var observation: NSKeyValueObservation?
    private var observer: Any?
    private var title = ""
    private var fileSize = 0
    private var trackID = 0
    private var resumeAfterInterruption = false
    var changed: ((LibraryRow) -> Void)?
    var ended: (() -> Void)?
    var transport: ((String, Double?) -> Void)?

    override init() {
        super.init()
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget(self, action: #selector(remotePlay(_:)))
        center.pauseCommand.addTarget(self, action: #selector(remotePause(_:)))
        center.changePlaybackPositionCommand.addTarget(self, action: #selector(remoteSeek(_:)))
        let notifications = NotificationCenter.default
        notifications.addObserver(self, selector: #selector(itemEnded(_:)), name: .AVPlayerItemDidPlayToEndTime, object: nil)
        notifications.addObserver(self, selector: #selector(interrupted(_:)), name: AVAudioSession.interruptionNotification, object: nil)
        notifications.addObserver(self, selector: #selector(routeChanged(_:)), name: AVAudioSession.routeChangeNotification, object: nil)
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] _ in
            Task { @MainActor in self?.publish() }
        }
    }

    func open(id: Int, name: String, size: Int, asset: AVURLAsset, at start: Double? = nil, playing: Bool = true) async throws {
        let request = UUID()
        pendingOpen = request
        sessionActive = true
        defer { if pendingOpen == request { pendingOpen = nil } }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            sessionQueue.async {
                do {
                    let session = AVAudioSession.sharedInstance()
                    try session.setCategory(.playback, mode: .default)
                    try session.setActive(true)
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
        // A stop, sign-out, or newer track may arrive while the audio route is activating.
        guard pendingOpen == request else { throw CancellationError() }
        if id != trackID {
            let item = AVPlayerItem(asset: asset)
            player.replaceCurrentItem(with: item)
            observation = item.observe(\.status, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.publish() }
            }
            trackID = id
            fileSize = size
            title = name
            metadata = [MPMediaItemPropertyTitle: name]
            metadataTask?.cancel()
            metadataTask = Task {
                guard let entries = try? await asset.load(.commonMetadata) else { return }
                var info = [String: Any]()
                for entry in entries {
                    switch entry.commonKey {
                    case .commonKeyTitle: info[MPMediaItemPropertyTitle] = try? await entry.load(.stringValue)
                    case .commonKeyArtist: info[MPMediaItemPropertyArtist] = try? await entry.load(.stringValue)
                    case .commonKeyAlbumName: info[MPMediaItemPropertyAlbumTitle] = try? await entry.load(.stringValue)
                    case .commonKeyArtwork:
                        if let bytes = try? await entry.load(.dataValue), bytes.count <= 4_000_000, let cover = UIImage(data: bytes) {
                            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: cover.size) { _ in cover }
                        }
                    default: break
                    }
                }
                guard !Task.isCancelled, trackID == id else { return }
                metadata.merge(info) { _, new in new }
                publish()
            }
        }
        if let start { seek(start) }
        if playing { _ = resume() } else { _ = pause() }
    }

    @objc private func itemEnded(_ notification: Notification) {
        guard let item = notification.object as? AVPlayerItem, item === player.currentItem else { return }
        ended?()
    }

    @objc private func remotePlay(_ event: MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        if let transport { transport("resume", nil); return .success }
        return resume()
    }
    @objc private func remotePause(_ event: MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        if let transport { transport("pause", nil); return .success }
        return pause()
    }

    private func resume() -> MPRemoteCommandHandlerStatus {
        guard player.currentItem != nil else { return .noSuchContent }
        if duration > 0 && position >= duration { player.seek(to: .zero) }
        player.play()
        publish()
        return .success
    }

    private func pause() -> MPRemoteCommandHandlerStatus {
        player.pause()
        publish()
        return .success
    }

    @objc private func remoteSeek(_ event: MPChangePlaybackPositionCommandEvent) -> MPRemoteCommandHandlerStatus {
        if let transport { transport("seek", event.positionTime) } else { seek(event.positionTime) }
        return .success
    }

    private func seek(_ seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
    }

    func control(_ action: String, position: Double?) throws {
        switch action {
        case "resume": _ = resume()
        case "pause": _ = pause()
        case "seek": if let position { seek(position) }
        case "stop": stop()
        case "state": break
        default: throw MobileError.message("Unknown playback control.")
        }
    }

    func stop(deactivate: Bool = true) {
        guard trackID != 0 || pendingOpen != nil || sessionActive else { return }
        pendingOpen = nil
        metadataTask?.cancel()
        observation = nil
        metadata = [:]
        player.pause()
        player.replaceCurrentItem(with: nil)
        trackID = 0
        title = ""
        resumeAfterInterruption = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        if deactivate {
            sessionActive = false
            sessionQueue.async {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
        changed?(state)
    }

    private var position: Double { player.currentTime().seconds.isFinite ? player.currentTime().seconds : 0 }
    private var duration: Double {
        let value = player.currentItem?.duration.seconds ?? 0
        return value.isFinite ? value : 0
    }
    var state: LibraryRow {
        ["id": trackID, "title": title, "size": fileSize, "playing": player.rate != 0, "position": position,
         "duration": duration, "error": player.currentItem?.error?.localizedDescription ?? ""]
    }
    private func publish() {
        guard trackID != 0 else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = metadata.merging([
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position, MPNowPlayingInfoPropertyPlaybackRate: player.rate
        ]) { _, new in new }
        changed?(state)
    }

    @objc private func interrupted(_ notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
        if raw == AVAudioSession.InterruptionType.began.rawValue {
            resumeAfterInterruption = player.rate != 0
            _ = pause()
        } else {
            let options = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            if resumeAfterInterruption && AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) { _ = resume() }
            resumeAfterInterruption = false
        }
    }

    @objc private func routeChanged(_ notification: Notification) {
        if notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
            _ = pause()
        }
    }
}

/// The native player owns the folder snapshot so navigation and a sleeping web view do not interrupt it.
@MainActor
final class FolderPlayback {
    private let local = Playback()
    private let cast = CastPlayback()
    private let session: AltusSession
    private var folder: [LibraryRow] = []
    private var tracks: [LibraryRow] = []
    private var selectedID = 0
    private var index = 0
    private var mode = "folder"
    private var loading: Task<Void, Never>?
    private var generation = UUID()
    private var useCast = false
    private var finished = false
    private var wantsPlay = false
    private var position = 0.0
    private var duration = 0.0
    private var error = ""
    var changed: ((LibraryRow) -> Void)?

    init(session: AltusSession) {
        self.session = session
        local.changed = { [weak self] _ in self?.publish() }
        local.transport = { [weak self] action, seconds in
            self?.control(action, position: seconds)
        }
        local.ended = { [weak self] in
            guard let self, !useCast, loading == nil else { return }
            if let next = neighbor(1) { select(next) }
            else { finished = true; wantsPlay = false; publish() }
        }
        cast.connected = { [weak self] in
            guard let self, !tracks.isEmpty, !useCast else { return }
            let current = state
            useCast = true
            // Connecting a receiver can interrupt AVPlayer before the SDK reports the connection.
            start(at: current["position"] as? Double ?? 0, playing: wantsPlay)
        }
        cast.connectionFailed = { [weak self] in
            self?.error = "Could not connect to the Cast device."
            self?.publish()
        }
        cast.transferExpired = { [weak self] in
            guard let self, useCast else { return }
            wantsPlay = false
            error = "The background transfer ended. Tap Play to continue casting."
            publish()
        }
        cast.disconnected = { [weak self] in self?.returnToPhone(playing: false) }
        cast.updated = { [weak self] id, seconds, length, playing, ended, failed in
            guard let self, useCast, tracks.indices.contains(index) else { return }
            if Self.id(tracks[index]) != id {
                guard let current = tracks.firstIndex(where: { Self.id($0) == id }) else { return }
                index = current
            }
            position = seconds
            duration = length
            wantsPlay = playing
            finished = ended
            if failed { error = "The Cast device could not play this track. Check the format and its connection to Altus." }
            publish()
        }
    }

    private static func id(_ row: LibraryRow) -> Int { OfflineLibrary.integer(row["ID"]) }
    private func neighbor(_ offset: Int) -> Int? {
        guard !tracks.isEmpty else { return nil }
        let next = index + offset
        if tracks.indices.contains(next) { return next }
        return mode == "loop" ? (next + tracks.count) % tracks.count : nil
    }

    private func configure(mode requested: String, currentID: Int) {
        mode = ["single", "shuffle", "loop"].contains(requested) ? requested : "folder"
        let first = mode == "single" ? selectedID : currentID
        let pivot = folder.firstIndex { Self.id($0) == first } ?? 0
        tracks = Array(folder[pivot...]) + Array(folder[..<pivot])
        if mode == "single" { tracks = [tracks[0]] }
        if mode == "shuffle" { tracks = [tracks[0]] + tracks.dropFirst().shuffled() }
        index = 0
    }

    func command(_ fields: LibraryRow) throws {
        let action = fields["command"] as? String ?? ""
        switch action {
        case "open":
            let id = Self.id(fields)
            guard id > 0, let rows = fields["tracks"] as? [LibraryRow], rows.contains(where: { Self.id($0) == id }) else {
                throw MobileError.message("Select a track to play.")
            }
            folder = rows
            selectedID = id
            configure(mode: fields["mode"] as? String ?? "folder", currentID: id)
            useCast = cast.isConnected
            start(at: 0, playing: true)
        case "mode":
            guard tracks.indices.contains(index) else { return }
            let id = Self.id(tracks[index]), current = state
            configure(mode: fields["mode"] as? String ?? "folder", currentID: id)
            if useCast || id != Self.id(tracks[0]) {
                start(at: id == Self.id(tracks[0]) ? current["position"] as? Double ?? 0 : 0,
                      playing: current["playing"] as? Bool ?? false)
            } else { publish() }
        case "cast": cast.showDevices()
        case "previous", "next", "pause", "resume", "seek", "stop", "state":
            control(action, position: fields["position"] as? Double)
        default: throw MobileError.message("Unknown playback control.")
        }
    }

    private func control(_ action: String, position seconds: Double?) {
        switch action {
        case "previous": if let previous = neighbor(-1) { select(previous) }
        case "next": if let next = neighbor(1) { select(next) }
        case "stop": stop()
        case "resume" where finished: select(0)
        case "resume", "pause", "seek":
            guard !tracks.isEmpty else { return }
            if action == "resume", let message = state["error"] as? String, !message.isEmpty {
                start(at: state["position"] as? Double ?? 0, playing: true)
                return
            }
            if action == "seek", let seconds, seconds.isFinite { position = max(0, seconds) }
            if action != "seek" { wantsPlay = action == "resume" }
            if useCast { cast.control(action, position: seconds) }
            else { try? local.control(action, position: seconds) }
        default: break
        }
        publish()
    }

    private func select(_ next: Int) {
        index = next
        start(at: 0, playing: true)
    }

    private func start(at seconds: Double, playing: Bool) {
        loading?.cancel()
        generation = UUID()
        let request = generation, row = tracks[index]
        local.stop(deactivate: useCast)
        error = ""
        finished = false
        wantsPlay = playing
        position = seconds
        duration = 0
        loading = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                if useCast {
                    let loop = mode == "loop"
                    let remoteRows = Array(tracks[index...]) + (loop ? Array(tracks[..<index]) : [])
                    try await cast.load(remoteRows, loop: loop, position: position, playing: wantsPlay, session: session)
                } else {
                    let asset = try await session.audioAsset(Self.id(row), file: row)
                    try Task.checkCancellation()
                    let requestedPosition = position
                    try await local.open(id: Self.id(row), name: row["NAME"] as? String ?? "", size: OfflineLibrary.integer(row["SIZE"]),
                                         asset: asset, at: requestedPosition, playing: wantsPlay)
                    guard generation == request else { return }
                    if position != requestedPosition { try local.control("seek", position: position) }
                    if !wantsPlay { try local.control("pause", position: nil) }
                }
            } catch {
                guard generation == request else { return }
                let message = error.localizedDescription
                if useCast {
                    wantsPlay = false
                    cast.clear()
                    self.error = "\(cast.deviceName) could not play this track. \(message)"
                } else {
                    local.stop()
                    self.error = message
                }
            }
            if generation == request { loading = nil }
            publish()
        }
        publish()
    }

    private func returnToPhone(playing: Bool) {
        guard useCast, !tracks.isEmpty else { return }
        useCast = false
        cast.clear()
        start(at: position, playing: playing)
    }

    func stop() {
        generation = UUID()
        loading?.cancel()
        loading = nil
        folder = []
        tracks = []
        selectedID = 0
        useCast = false
        cast.clear(disconnect: true)
        local.stop()
        error = ""
        publish()
    }

    var state: LibraryRow {
        let row = tracks.indices.contains(index) ? tracks[index] : [:]
        let id = Self.id(row)
        var result: LibraryRow = ["id": id, "title": row["NAME"] as? String ?? "", "size": OfflineLibrary.integer(row["SIZE"]),
            "position": position, "duration": duration, "playing": wantsPlay, "error": error, "mode": mode,
            "device": useCast ? cast.deviceName : "", "hasPrevious": neighbor(-1) != nil, "hasNext": neighbor(1) != nil]
        let status = local.state
        if !useCast && id != 0, status["id"] as? Int == id {
            for key in ["position", "duration", "playing"] { result[key] = status[key] }
            if error.isEmpty { result["error"] = status["error"] }
        }
        if !useCast && !error.isEmpty && status["id"] as? Int != id { result["playing"] = false }
        return result
    }

    private func publish() { changed?(state) }
}
