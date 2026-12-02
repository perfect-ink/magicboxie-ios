import AVFoundation
import AVKit
import UIKit

/// Plays a downloaded movie from the phone's own storage in the system
/// player, presented full screen (with its close button, AirPlay and
/// scrubbing). No Picture in Picture: closing the player stops the movie. Starts where the movie last stopped and saves the
/// position every few seconds and when the player closes.
@MainActor
final class OfflinePlayback: NSObject, AVPlayerViewControllerDelegate {
    /// The one playing now, kept alive while its player is on screen.
    private static var current: OfflinePlayback?

    private let entryID: String
    private let downloads: OfflineDownloadManager
    private let player: AVPlayer
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?

    /// Returns false when the file is missing, so the caller can say so.
    @discardableResult
    static func play(_ entry: OfflineMovie, downloads: OfflineDownloadManager) -> Bool {
        guard let url = downloads.fileURL(for: entry), let presenter = topViewController() else { return false }
        current?.stop()

        // Plays with the silent switch on.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)

        let playback = OfflinePlayback(entryID: entry.id, downloads: downloads, player: AVPlayer(url: url))
        current = playback

        // Back off a few seconds so the scene is recognizable.
        if entry.playbackPosition > 10 {
            playback.player.seek(to: CMTime(seconds: entry.playbackPosition - 3, preferredTimescale: 600))
        }
        let controller = AVPlayerViewController()
        controller.player = playback.player
        controller.allowsPictureInPicturePlayback = false
        controller.delegate = playback
        controller.modalPresentationStyle = .fullScreen
        presenter.present(controller, animated: true) {
            playback.player.play()
        }
        return true
    }

    private init(entryID: String, downloads: OfflineDownloadManager, player: AVPlayer) {
        self.entryID = entryID
        self.downloads = downloads
        self.player = player
        super.init()
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 5, preferredTimescale: 1), queue: .main) { [weak self] _ in
            Task { @MainActor in self?.savePosition() }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                // A finished movie starts from the top next time.
                guard let self else { return }
                self.downloads.savePlaybackPosition(0, for: self.entryID)
                Self.topViewController()?.dismiss(animated: true)
                self.stop(saving: false)
            }
        }
    }

    private func savePosition() {
        let seconds = player.currentTime().seconds
        guard seconds.isFinite, seconds > 0 else { return }
        let duration = player.currentItem?.duration.seconds ?? 0
        // Within the last two minutes counts as watched.
        let finished = duration.isFinite && duration > 0 && seconds > duration - 120
        downloads.savePlaybackPosition(finished ? 0 : seconds, for: entryID)
    }

    private func stop(saving: Bool = true) {
        if saving { savePosition() }
        player.pause()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        timeObserver = nil
        endObserver = nil
        if Self.current === self { Self.current = nil }
    }

    // The player's close button, or swiping it down.
    nonisolated func playerViewController(_ playerViewController: AVPlayerViewController,
                                          willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
        coordinator.animate(alongsideTransition: nil) { context in
            guard !context.isCancelled else { return }
            Task { @MainActor in self.stop() }
        }
    }

    private static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive } ?? UIApplication.shared.connectedScenes.first as? UIWindowScene
        var top = scene?.windows.first(where: \.isKeyWindow)?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}
