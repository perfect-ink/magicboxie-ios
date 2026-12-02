import Foundation
import UIKit

/// Keeps chosen MagicBoxie movies on this iPhone or iPad for offline play
/// (in the car, on a plane): the "Downloads" tab.
///
/// - Keeping a movie adds it to a manifest on disk (see OfflineStorage) and
///   starts a download from the media server: the 480p copy by default
///   (GET /Videos/{id}/player), or the full-quality file (/stream).
/// - Downloads run in a background URLSession, so they carry on while the
///   app is in the background or suspended, and resume from where they
///   stopped after a dropped connection (the server supports Range).
/// - Each time the library refreshes, `sync(with:)` starts anything kept but
///   not yet on the phone: a 480p copy the server has finished making since,
///   or a download that failed earlier.
/// - Removing a movie deletes its file and stops any download in progress.
///
/// A singleton because iOS can relaunch the app in the background just to
/// deliver finished downloads (see AppDelegate), before any view exists.
@MainActor
final class OfflineDownloadManager: NSObject, ObservableObject {
    static let shared = OfflineDownloadManager()

    @Published private(set) var movies: [OfflineMovie] = []

    /// The client whose server and sign-in downloads use. Set at launch by
    /// MagicBoxieApp.
    weak var webClient: MagicBoxieWebClient?

    /// Handed over by AppDelegate when iOS wakes the app for this session's
    /// events; called once they've all been delivered.
    var backgroundEventsCompletionHandler: (() -> Void)?

    static let sessionIdentifier = "com.alexv.magicboxie.offline-downloads"

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        // One movie at a time: the Pi serves them over home Wi-Fi, and
        // finishing one before starting the next gets something playable
        // sooner. The rest wait in the session's own queue.
        configuration.httpMaximumConnectionsPerHost = 1
        // Movies are gigabytes; stay off cellular and personal hotspots.
        configuration.allowsCellularAccess = false
        configuration.allowsExpensiveNetworkAccess = false
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    /// Progress arrives many times a second; the UI only needs a few.
    private var lastProgressPublish: [String: Date] = [:]

    override init() {
        super.init()
        var loaded = OfflineStorage.loadManifest()
        if loaded.isEmpty {
            loaded = OfflineStorage.legacyDownloads()
        }
        movies = loaded
        save()
        reconnectToRunningTasks()
    }

    // MARK: - Queries

    var downloadedMovies: [OfflineMovie] {
        movies.filter(\.isDownloaded)
            .sorted { $0.movie.name.localizedStandardCompare($1.movie.name) == .orderedAscending }
    }

    var pendingMovies: [OfflineMovie] {
        movies.filter { !$0.isDownloaded }.sorted { $0.addedAt < $1.addedAt }
    }

    var totalBytesOnPhone: Int64 {
        movies.filter(\.isDownloaded).reduce(0) { $0 + $1.bytesWritten }
    }

    /// Matched by the server's item id rather than the folder key, so the
    /// same movie is found whether the app reaches the server at home
    /// (magicboxie.local) or through its public address.
    func entry(for movie: RemoteMovie) -> OfflineMovie? {
        movies.first { $0.movie.id == movie.id }
    }

    /// For the device's own movie list (MovieLibraryView), which only knows
    /// titles.
    func isDownloaded(title: String) -> Bool {
        movies.contains { $0.isDownloaded && $0.movie.name == title }
    }

    func fileURL(for entry: OfflineMovie) -> URL? {
        guard entry.isDownloaded, let fileName = entry.fileName else { return nil }
        let url = OfflineStorage.directory(for: entry.id).appendingPathComponent(fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - Actions

    /// Keeps a movie on the phone and starts (or queues) its download.
    func keep(_ movie: RemoteMovie, quality: OfflineQuality) {
        guard let newKey = key(for: movie) else { return }
        let key = entry(for: movie)?.id ?? newKey
        if let index = movies.firstIndex(where: { $0.id == key }) {
            guard !movies[index].isDownloaded else { return }
            cancelTask(for: key)
            try? FileManager.default.removeItem(at: OfflineStorage.resumeDataURL(for: key))
            movies[index].quality = quality
            movies[index].movie = movie
            movies[index].state = .waitingForServer
            movies[index].bytesWritten = 0
            movies[index].bytesExpected = 0
        } else {
            movies.append(OfflineMovie(id: key, movie: movie, quality: quality, state: .waitingForServer, addedAt: Date()))
        }
        save()
        apply(OfflineSyncPlanner.action(for: movies.first { $0.id == key }!, remote: movie), to: key)
    }

    /// Deletes the movie from the phone and stops any download of it.
    func remove(_ entry: OfflineMovie) {
        cancelTask(for: entry.id)
        try? FileManager.default.removeItem(at: OfflineStorage.directory(for: entry.id))
        movies.removeAll { $0.id == entry.id }
        save()
    }

    func retry(_ entry: OfflineMovie) {
        guard let index = movies.firstIndex(where: { $0.id == entry.id }) else { return }
        movies[index].state = .waitingForServer
        save()
        let remote = webClient?.movies.first { $0.id == entry.movie.id } ?? entry.movie
        apply(OfflineSyncPlanner.action(for: movies[index], remote: remote), to: entry.id)
    }

    func savePlaybackPosition(_ seconds: Double, for id: String) {
        guard let index = movies.firstIndex(where: { $0.id == id }) else { return }
        movies[index].playbackPosition = seconds
        save()
    }

    /// Starts whatever kept movies can download now, given the server's
    /// freshly fetched library. Called after every library refresh.
    func sync(with library: [RemoteMovie]) {
        guard webClient != nil else { return }
        let byID = Dictionary(library.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in movies where !entry.isDownloaded {
            guard let remote = byID[entry.movie.id],
                  let index = movies.firstIndex(where: { $0.id == entry.id }) else { continue }
            movies[index].movie = remote
            apply(OfflineSyncPlanner.action(for: entry, remote: remote), to: entry.id)
        }
        save()
    }

    // MARK: - Internals

    private func key(for movie: RemoteMovie) -> String? {
        guard let webClient else { return nil }
        return OfflineStorage.key(baseURL: webClient.serverURL, itemID: movie.id)
    }

    private func apply(_ action: OfflineSyncPlanner.Action, to key: String) {
        guard let index = movies.firstIndex(where: { $0.id == key }) else { return }
        switch action {
        case .none:
            return
        case .wait:
            movies[index].state = .waitingForServer
        case .unavailable(let message):
            movies[index].state = .failed(message)
        case .start:
            start(index: index)
        }
        save()
    }

    private func start(index: Int) {
        let entry = movies[index]
        // download=1 makes the server name the file "Title (Year) 480p.mp4".
        guard let request = webClient?.authorizedRequest(
            path: entry.quality.path(for: entry.movie.id),
            query: [URLQueryItem(name: "static", value: "true"), URLQueryItem(name: "download", value: "1")]
        ) else {
            movies[index].state = .failed("Sign in to the media server to download.")
            return
        }
        let task: URLSessionDownloadTask
        let resumeURL = OfflineStorage.resumeDataURL(for: entry.id)
        if let resumeData = try? Data(contentsOf: resumeURL) {
            task = session.downloadTask(withResumeData: resumeData)
            try? FileManager.default.removeItem(at: resumeURL)
        } else {
            task = session.downloadTask(with: request)
        }
        task.taskDescription = entry.id
        task.resume()
        movies[index].state = .downloading
    }

    private func cancelTask(for key: String) {
        session.getAllTasks { tasks in
            tasks.filter { $0.taskDescription == key }.forEach { $0.cancel() }
        }
    }

    /// After a relaunch, entries marked downloading either still have a
    /// task in the background session (keep showing progress) or lost it
    /// (retry at the next sync).
    private func reconnectToRunningTasks() {
        session.getAllTasks { tasks in
            let running = Set(tasks.compactMap(\.taskDescription))
            Task { @MainActor in
                for index in self.movies.indices where self.movies[index].state == .downloading
                    && !running.contains(self.movies[index].id) {
                    self.movies[index].state = .failed("Download stopped. It will pick up again at the next sync.")
                }
                self.save()
            }
        }
    }

    private func save() {
        OfflineStorage.saveManifest(movies)
    }

    fileprivate func updateProgress(key: String, written: Int64, expected: Int64) {
        let now = Date()
        if let last = lastProgressPublish[key], now.timeIntervalSince(last) < 0.5, written < expected { return }
        lastProgressPublish[key] = now
        // Progress can land after the download finished or was removed.
        guard let index = movies.firstIndex(where: { $0.id == key }),
              movies[index].state == .downloading else { return }
        movies[index].bytesWritten = written
        movies[index].bytesExpected = max(expected, 0)
    }

    fileprivate func finish(key: String, result: Result<(fileName: String, size: Int64), OfflineDownloadError>) {
        lastProgressPublish[key] = nil
        guard let index = movies.firstIndex(where: { $0.id == key }) else {
            // Removed while downloading: drop whatever landed.
            try? FileManager.default.removeItem(at: OfflineStorage.directory(for: key))
            return
        }
        switch result {
        case .success(let file):
            movies[index].fileName = file.fileName
            movies[index].bytesWritten = file.size
            movies[index].bytesExpected = file.size
            movies[index].state = .downloaded
        case .failure(.notReadyOnServer):
            movies[index].state = .waitingForServer
        case .failure(.signedOut):
            movies[index].state = .failed("Sign in to the media server again to finish this download.")
        case .failure(.cancelled):
            return
        case .failure(.other(let message)):
            movies[index].state = .failed(message)
        }
        save()
    }
}

enum OfflineDownloadError: Error {
    case notReadyOnServer
    case signedOut
    case cancelled
    case other(String)
}

// MARK: - URLSessionDownloadDelegate

extension OfflineDownloadManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        guard let key = downloadTask.taskDescription else { return }
        Task { @MainActor in
            self.updateProgress(key: key, written: totalBytesWritten, expected: totalBytesExpectedToWrite)
        }
    }

    /// The downloaded file is deleted when this returns, so it's moved into
    /// place here, off the main actor.
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        guard let key = downloadTask.taskDescription else { return }
        let result: Result<(fileName: String, size: Int64), OfflineDownloadError>
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200..<300:
            do {
                let directory = try OfflineStorage.prepareDirectory(for: key)
                let suggested = downloadTask.response?.suggestedFilename
                let fileName = OfflineStorage.fileName(suggested: suggested, title: "Movie", fallbackExtension: "mp4")
                // Replace any earlier copy (a re-download), and the first
                // version's leftovers.
                let existing = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
                for file in existing { try? FileManager.default.removeItem(at: file) }
                let destination = directory.appendingPathComponent(fileName)
                try FileManager.default.moveItem(at: location, to: destination)
                let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                result = .success((fileName: fileName, size: size))
            } catch {
                result = .failure(.other("Couldn\u{2019}t save the movie: \(error.localizedDescription)"))
            }
        case 401:
            result = .failure(.signedOut)
        case 409:
            result = .failure(.notReadyOnServer)
        default:
            result = .failure(.other("The media server answered \(status)."))
        }
        Task { @MainActor in self.finish(key: key, result: result) }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let key = task.taskDescription else { return }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled,
           nsError.userInfo[NSURLSessionDownloadTaskResumeData] == nil {
            Task { @MainActor in self.finish(key: key, result: .failure(.cancelled)) }
            return
        }
        // Keep what's downloaded so far, so the retry resumes from there.
        if let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
           (try? OfflineStorage.prepareDirectory(for: key)) != nil {
            try? resumeData.write(to: OfflineStorage.resumeDataURL(for: key), options: .atomic)
        }
        let message = "Download paused: \(error.localizedDescription) It will resume at the next sync."
        Task { @MainActor in self.finish(key: key, result: .failure(.other(message))) }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            self.backgroundEventsCompletionHandler?()
            self.backgroundEventsCompletionHandler = nil
        }
    }
}

/// Lets iOS relaunch the app in the background to hand over finished
/// downloads.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == OfflineDownloadManager.sessionIdentifier else {
            completionHandler()
            return
        }
        // Touching `shared` recreates the session, which then delivers
        // the pending events to it.
        OfflineDownloadManager.shared.backgroundEventsCompletionHandler = completionHandler
    }
}
