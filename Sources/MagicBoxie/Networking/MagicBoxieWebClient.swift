import Foundation

private struct AuthResponse: Decodable {
    let accessToken: String
    enum CodingKeys: String, CodingKey {
        case accessToken = "AccessToken"
    }
}

/// Talks to MagicBoxie-web (the home media server), speaking its
/// Jellyfin-compatible REST API: login, list movies, and download a movie's
/// bytes to disk so it can be handed off to DeviceHTTPClient.uploadMovie
/// for the push-to-device leg. Distinct from DeviceHTTPClient, which talks
/// to the Raspberry Pi device itself.
@MainActor
final class MagicBoxieWebClient: ObservableObject {
    @Published private(set) var isAuthenticated: Bool
    @Published private(set) var movies: [RemoteMovie] = []
    @Published private(set) var devices: [RemoteDevice] = []
    @Published var lastError: String?

    private var baseURL: URL
    private let session: URLSession
    private static let tokenKey = "magicboxie_web_token"

    private var token: String? {
        didSet {
            if let token {
                KeychainStore.set(token, forKey: Self.tokenKey)
            } else {
                KeychainStore.remove(Self.tokenKey)
            }
        }
    }

    init(baseURL: URL = AppConfig.magicBoxWebBaseURL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
        let storedToken = KeychainStore.get(Self.tokenKey)
        self.token = storedToken
        self.isAuthenticated = storedToken != nil
    }

    /// The server this client talks to, for OfflineDownloadManager's
    /// per-server download keys.
    var serverURL: URL { baseURL }

    /// A signed-in request for a path on the server, or nil when signed out.
    /// Used for offline downloads (see OfflineDownloadManager), which run in
    /// a background URLSession rather than through this client's session.
    func authorizedRequest(path: String, query: [URLQueryItem] = []) -> URLRequest? {
        guard let token,
              var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        else { return nil }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// On the home network the server hands out a token with no password
    /// (POST /api/auth/lan, the same thing its web UI does). Elsewhere it
    /// answers 403 and the password form shows as usual. Returns whether it
    /// signed in. The token only works at home, so away from home the next
    /// request gets a 401 and the app asks for the password.
    @discardableResult
    func loginOnHomeNetwork() async -> Bool {
        var request = URLRequest(url: baseURL.appendingPathComponent("api/auth/lan"))
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return false }
            let auth = try JSONDecoder().decode(AuthResponse.self, from: data)
            token = auth.accessToken
            isAuthenticated = true
            lastError = nil
            return true
        } catch {
            return false
        }
    }

    /// Lets RemoteLibraryView point this client at a user-edited server URL
    /// (see AppConfig.magicBoxWebBaseURL) without tearing down and
    /// recreating the @StateObject that owns it - called right before
    /// `login`, whenever the field may have changed since this instance
    /// was created.
    func updateBaseURL(_ url: URL) {
        baseURL = url
    }

    func login(password: String) async {
        do {
            var request = URLRequest(url: baseURL.appendingPathComponent("Users/AuthenticateByName"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "Username": "magicboxie-ios",
                "Pw": password,
            ])

            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                lastError = "Incorrect password"
                return
            }
            let auth = try JSONDecoder().decode(AuthResponse.self, from: data)
            token = auth.accessToken
            isAuthenticated = true
            lastError = nil
        } catch {
            lastError = "Couldn't reach MagicBoxie-web at \(baseURL.absoluteString)"
        }
    }

    func logout() {
        token = nil
        isAuthenticated = false
        movies = []
        devices = []
    }

    func fetchMovies() async {
        guard let token else { return }

        var components = URLComponents(url: baseURL.appendingPathComponent("Users/1/Items"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "IncludeItemTypes", value: "Movie"),
            URLQueryItem(name: "Recursive", value: "true"),
        ]

        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode == 401 {
                logout()
                return
            }
            let decoded = try JSONDecoder().decode(RemoteItemsResponse.self, from: data)
            movies = decoded.items
            lastError = nil
        } catch {
            lastError = "Couldn't load movies from MagicBoxie-web"
        }
    }

    /// Flags (or unflags) a movie as wanted on a magicboxie-device Pi - see
    /// SetDeviceSync on the server. Used when a movie is deleted from the
    /// device (see BLEManager.deleteMovie/MovieLibraryView), so home-sync
    /// doesn't just download it straight back on the next check-in.
    /// Returns whether it actually happened; @discardableResult since some
    /// callers (e.g. best-effort cleanup after a device-side delete) don't
    /// need to react to failure specially - RemoteLibraryView.syncEnabled
    /// itself stays authoritative on `movies` either way after the next fetch.
    @discardableResult
    func setSyncEnabled(itemID: String, enabled: Bool) async -> Bool {
        guard let token else { return false }

        var request = URLRequest(url: baseURL.appendingPathComponent("api/items/\(itemID)/sync"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["enabled": enabled])

        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return false
            }
            if let index = movies.firstIndex(where: { $0.id == itemID }) {
                movies[index].syncEnabled = enabled
            }
            return true
        } catch {
            return false
        }
    }

    /// Every magicboxie-device Pi that has ever checked in, and when it last
    /// did - see DeviceStatusView, and ListDevices on the server.
    func fetchDevices() async {
        guard let token else { return }

        var request = URLRequest(url: baseURL.appendingPathComponent("api/devices"))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode == 401 {
                logout()
                return
            }
            let decoded = try JSONDecoder().decode(RemoteDevicesResponse.self, from: data)
            devices = decoded.devices
        } catch {
            // Best-effort and silent (unlike fetchMovies, doesn't set
            // lastError): this is a secondary status fetch DeviceStatusView
            // shows alongside movies, not something the login form's error
            // footer should get clobbered by.
        }
    }

    /// Downloads a movie to a local temp file, streaming to disk rather than
    /// buffering in memory -- these can be multi-gigabyte files. The caller
    /// (see RemoteLibraryView) hands the resulting URL to
    /// BLEManager.uploadMovieIfNeeded to push it onward to the device.
    func downloadMovie(_ movie: RemoteMovie) async throws -> URL {
        guard let token else { throw URLError(.userAuthenticationRequired) }

        var components = URLComponents(url: baseURL.appendingPathComponent("Videos/\(movie.id)/stream"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "static", value: "true")]

        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (tempURL, response) = try await session.download(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }

        let ext = (movie.originalFilename as NSString).pathExtension
        let filename = movie.name.replacingOccurrences(of: "/", with: "-") + (ext.isEmpty ? ".mp4" : ".\(ext)")
        let temporaryDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        let destination = temporaryDirectory.appendingPathComponent(filename)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: tempURL, to: destination)
        return destination
    }
}
