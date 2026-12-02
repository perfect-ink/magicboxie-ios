import Foundation

/// Which file a phone download fetches from the media server.
enum OfflineQuality: String, Codable, CaseIterable, Identifiable {
    /// The server's 480p copy (GET /Videos/{id}/player): a fraction of the
    /// size, and plenty for an iPhone or iPad screen in the car.
    case compact
    /// The full-quality file (GET /Videos/{id}/stream).
    case original

    var id: String { rawValue }

    var label: String {
        switch self {
        case .compact: return "480p (smaller)"
        case .original: return "Full quality"
        }
    }

    /// Path on the media server, relative to its base URL.
    func path(for itemID: String) -> String {
        switch self {
        case .compact: return "Videos/\(itemID)/player"
        case .original: return "Videos/\(itemID)/stream"
        }
    }
}

/// Where a kept movie is in its journey onto the phone.
enum OfflineState: Codable, Equatable {
    /// Kept, but the server's 480p copy isn't made yet. Starts on its own
    /// the next time the library refreshes and the copy is ready.
    case waitingForServer
    /// Handed to the background download session.
    case downloading
    /// Stopped by an error. Retried at the next sync (resuming where it
    /// stopped when the server allowed it).
    case failed(String)
    /// On the phone and playable offline.
    case downloaded
}

/// A movie the user chose to keep on this phone, persisted in the offline
/// manifest (see OfflineStorage). `movie` is the server's metadata at the
/// time it was kept, so the Downloads tab can show title, year and overview
/// with no network at all.
struct OfflineMovie: Codable, Identifiable, Equatable {
    /// Server + item id, hashed: see OfflineStorage.key.
    let id: String
    var movie: RemoteMovie
    var quality: OfflineQuality
    var state: OfflineState
    /// File name inside this movie's folder, once downloaded.
    var fileName: String?
    var bytesWritten: Int64 = 0
    var bytesExpected: Int64 = 0
    /// Where playback stopped, so the next play picks up from there.
    var playbackPosition: Double = 0
    var addedAt: Date

    var isDownloaded: Bool { state == .downloaded }

    var progress: Double {
        guard bytesExpected > 0 else { return 0 }
        return min(1, Double(bytesWritten) / Double(bytesExpected))
    }

    var statusText: String {
        switch state {
        case .waitingForServer: return "Waiting for the server's 480p copy"
        case .downloading:
            if bytesWritten == 0 { return "Queued" }
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file
            let written = formatter.string(fromByteCount: bytesWritten)
            guard bytesExpected > 0 else { return "Downloading \u{2014} \(written)" }
            return "Downloading \u{2014} \(written) of \(formatter.string(fromByteCount: bytesExpected))"
        case .failed(let message): return message
        case .downloaded:
            guard bytesWritten > 0 else { return quality.label }
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file
            return "\(quality.label) \u{00B7} \(formatter.string(fromByteCount: bytesWritten))"
        }
    }
}

/// Decides what to do with each kept movie when the library refreshes.
/// Pure, so it's unit tested (OfflineSyncPlannerTests).
enum OfflineSyncPlanner {
    enum Action: Equatable {
        /// Nothing to do (downloaded, already running, or server gone).
        case none
        /// The server's 480p copy isn't ready yet.
        case wait
        /// Start (or resume) the download.
        case start
        /// The 480p copy failed on the server: nothing to fetch unless the
        /// user switches to full quality.
        case unavailable(String)
    }

    /// - Parameters:
    ///   - entry: the kept movie as the phone last saw it.
    ///   - remote: the same movie in the freshly fetched library, or nil if
    ///     the server no longer lists it (the phone keeps its copy).
    static func action(for entry: OfflineMovie, remote: RemoteMovie?) -> Action {
        guard let remote else { return .none }
        switch entry.state {
        case .downloading, .downloaded:
            return .none
        case .waitingForServer, .failed:
            guard remote.isReady else { return .wait }
            guard entry.quality == .compact else { return .start }
            switch remote.playerStatus {
            case "ready": return .start
            case "error": return .unavailable("The server couldn\u{2019}t make a 480p copy. Download full quality instead.")
            default: return .wait
            }
        }
    }
}
