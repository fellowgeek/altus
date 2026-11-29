import AVFoundation
import MediaPlayer

@MainActor
final class Playback: NSObject {
    private let player = AVPlayer()
    private let sessionQueue = DispatchQueue(label: "app.altus.audio-session", qos: .userInitiated)
    private var pendingOpen: UUID?
    private var metadata: [String: Any] = [:]
    private var metadataTask: Task<Void, Never>?
    private var observation: NSKeyValueObservation?
    private var observer: Any?
    private var title = ""
    private var fileSize = 0
    private var trackID = 0
    private var resumeAfterInterruption = false
    var changed: ((LibraryRow) -> Void)?

    override init() {
        super.init()
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget(self, action: #selector(remotePlay(_:)))
        center.pauseCommand.addTarget(self, action: #selector(remotePause(_:)))
        center.changePlaybackPositionCommand.addTarget(self, action: #selector(remoteSeek(_:)))
        let notifications = NotificationCenter.default
        notifications.addObserver(self, selector: #selector(interrupted(_:)), name: AVAudioSession.interruptionNotification, object: nil)
        notifications.addObserver(self, selector: #selector(routeChanged(_:)), name: AVAudioSession.routeChangeNotification, object: nil)
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] _ in
            Task { @MainActor in self?.publish() }
        }
    }

    func open(id: Int, name: String, size: Int, asset: AVURLAsset) async throws {
        let request = UUID()
        pendingOpen = request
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
        _ = resume()
    }

    @objc private func remotePlay(_ event: MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus { resume() }
    @objc private func remotePause(_ event: MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus { pause() }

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
        seek(event.positionTime)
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

    func stop() {
        guard trackID != 0 || pendingOpen != nil else { return }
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
        sessionQueue.async {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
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
