import CryptoKit
import Foundation

/// Where offline movies live on the phone: one folder per kept movie under
/// Application Support/DownloadedMovies (the same folder the first version
/// of iPhone downloads used, so those copies carry over), plus a manifest
/// listing every kept movie and its state.
///
/// Not actor-isolated on purpose: the background URLSession's delegate has
/// to move a finished file into place before its callback returns, off the
/// main actor.
enum OfflineStorage {
    static var rootDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DownloadedMovies", isDirectory: true)
    }

    static var manifestURL: URL {
        rootDirectory.appendingPathComponent("manifest.json")
    }

    /// Same scheme as the first version of iPhone downloads, so its folders
    /// keep their names.
    static func key(baseURL: URL, itemID: String) -> String {
        SHA256.hash(data: Data("\(baseURL.absoluteString)|\(itemID)".utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    static func directory(for key: String) -> URL {
        rootDirectory.appendingPathComponent(key, isDirectory: true)
    }

    static func resumeDataURL(for key: String) -> URL {
        directory(for: key).appendingPathComponent("resume.data")
    }

    /// Creates the folder, kept out of iCloud and iTunes backups: movies are
    /// large and can always be downloaded again.
    static func prepareDirectory(for key: String) throws -> URL {
        var directory = directory(for: key)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        return directory
    }

    /// A file name safe for the file system, from the server's suggestion
    /// (e.g. "Toy Story (1995) 480p.mp4") or the movie's title.
    static func fileName(suggested: String?, title: String, fallbackExtension: String) -> String {
        var name = (suggested?.isEmpty == false ? suggested! : title)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        if name.hasPrefix(".") { name = "_" + name }
        if (name as NSString).pathExtension.isEmpty {
            name += "." + fallbackExtension
        }
        return name
    }

    static func loadManifest() -> [OfflineMovie] {
        guard let data = try? Data(contentsOf: manifestURL) else { return [] }
        return (try? JSONDecoder().decode([OfflineMovie].self, from: data)) ?? []
    }

    static func saveManifest(_ movies: [OfflineMovie]) {
        do {
            try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
            try JSONEncoder().encode(movies).write(to: manifestURL, options: .atomic)
        } catch {
            // Best effort: the files are still on disk, and the next save
            // writes the whole list again.
        }
    }

    /// Folders from the first version of iPhone downloads (a movie.json
    /// next to the file, and no manifest), adopted as full-quality copies.
    static func legacyDownloads() -> [OfflineMovie] {
        let directories = (try? FileManager.default.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil)) ?? []
        return directories.compactMap { directory in
            guard let data = try? Data(contentsOf: directory.appendingPathComponent("movie.json")),
                  let movie = try? JSONDecoder().decode(RemoteMovie.self, from: data),
                  let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey]),
                  let file = files.first(where: { $0.lastPathComponent != "movie.json" && $0.lastPathComponent != "resume.data" })
            else { return nil }
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            return OfflineMovie(
                id: directory.lastPathComponent,
                movie: movie,
                quality: .original,
                state: .downloaded,
                fileName: file.lastPathComponent,
                bytesWritten: size,
                bytesExpected: size,
                addedAt: Date()
            )
        }
    }
}
