import XCTest
@testable import MagicBoxie

final class OfflineSyncPlannerTests: XCTestCase {
    private func movie(status: String = "ready", playerStatus: String? = "ready") throws -> RemoteMovie {
        var json: [String: Any] = [
            "Id": "movie-1", "Name": "Toy Story", "ProductionYear": 1995,
            "MagicBoxieStatus": status, "MagicBoxieOriginalFilename": "toy.mp4",
            "MagicBoxieSyncEnabled": false,
        ]
        if let playerStatus { json["MagicBoxiePlayerStatus"] = playerStatus }
        return try JSONDecoder().decode(RemoteMovie.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func entry(_ movie: RemoteMovie, quality: OfflineQuality, state: OfflineState) -> OfflineMovie {
        OfflineMovie(id: "key", movie: movie, quality: quality, state: state, addedAt: Date())
    }

    func testCompactDownloadWaitsForTheServerCopy() throws {
        let pending = try movie(playerStatus: "pending")
        XCTAssertEqual(OfflineSyncPlanner.action(for: entry(pending, quality: .compact, state: .waitingForServer), remote: pending), .wait)
        let notAsked = try movie(playerStatus: nil)
        XCTAssertEqual(OfflineSyncPlanner.action(for: entry(notAsked, quality: .compact, state: .waitingForServer), remote: notAsked), .wait)
    }

    func testCompactDownloadStartsOnceTheCopyIsReady() throws {
        let ready = try movie()
        XCTAssertEqual(OfflineSyncPlanner.action(for: entry(ready, quality: .compact, state: .waitingForServer), remote: ready), .start)
    }

    func testFailedDownloadIsRetried() throws {
        let ready = try movie()
        XCTAssertEqual(OfflineSyncPlanner.action(for: entry(ready, quality: .compact, state: .failed("dropped")), remote: ready), .start)
    }

    func testFullQualityDoesNotNeedTheCompactCopy() throws {
        let pending = try movie(playerStatus: "pending")
        XCTAssertEqual(OfflineSyncPlanner.action(for: entry(pending, quality: .original, state: .waitingForServer), remote: pending), .start)
    }

    func testMovieStillProcessingOnTheServerWaits() throws {
        let importing = try movie(status: "transcoding", playerStatus: nil)
        XCTAssertEqual(OfflineSyncPlanner.action(for: entry(importing, quality: .original, state: .waitingForServer), remote: importing), .wait)
    }

    func testFailedServerCopyAsksForFullQuality() throws {
        let broken = try movie(playerStatus: "error")
        guard case .unavailable = OfflineSyncPlanner.action(for: entry(broken, quality: .compact, state: .waitingForServer), remote: broken) else {
            return XCTFail("expected unavailable")
        }
    }

    func testDownloadedAndRunningAreLeftAlone() throws {
        let ready = try movie()
        XCTAssertEqual(OfflineSyncPlanner.action(for: entry(ready, quality: .compact, state: .downloaded), remote: ready), .none)
        XCTAssertEqual(OfflineSyncPlanner.action(for: entry(ready, quality: .compact, state: .downloading), remote: ready), .none)
    }

    func testMovieGoneFromServerKeepsThePhoneCopy() throws {
        let ready = try movie()
        XCTAssertEqual(OfflineSyncPlanner.action(for: entry(ready, quality: .compact, state: .waitingForServer), remote: nil), .none)
    }

    func testQualityPaths() {
        XCTAssertEqual(OfflineQuality.compact.path(for: "movie-7"), "Videos/movie-7/player")
        XCTAssertEqual(OfflineQuality.original.path(for: "movie-7"), "Videos/movie-7/stream")
    }

    func testManifestEntryRoundTrips() throws {
        let original = entry(try movie(), quality: .compact, state: .failed("Download paused"))
        let decoded = try JSONDecoder().decode(OfflineMovie.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(decoded, original)
    }
}

final class OfflineStorageTests: XCTestCase {
    func testFileNameUsesTheServerSuggestion() {
        XCTAssertEqual(OfflineStorage.fileName(suggested: "Toy Story (1995) 480p.mp4", title: "Movie", fallbackExtension: "mp4"),
                       "Toy Story (1995) 480p.mp4")
    }

    func testFileNameIsSafeForTheFileSystem() {
        XCTAssertEqual(OfflineStorage.fileName(suggested: "AC/DC: Live", title: "Movie", fallbackExtension: "mp4"), "AC-DC- Live.mp4")
        XCTAssertEqual(OfflineStorage.fileName(suggested: ".hidden.mp4", title: "Movie", fallbackExtension: "mp4"), "_.hidden.mp4")
        XCTAssertEqual(OfflineStorage.fileName(suggested: nil, title: "Movie", fallbackExtension: "mp4"), "Movie.mp4")
    }

    func testKeysDifferPerServerAndMovie() {
        let home = URL(string: "http://magicboxie.local")!
        let away = URL(string: "https://magicboxie.homecloud.one")!
        XCTAssertEqual(OfflineStorage.key(baseURL: home, itemID: "movie-1"), OfflineStorage.key(baseURL: home, itemID: "movie-1"))
        XCTAssertNotEqual(OfflineStorage.key(baseURL: home, itemID: "movie-1"), OfflineStorage.key(baseURL: home, itemID: "movie-2"))
        XCTAssertNotEqual(OfflineStorage.key(baseURL: home, itemID: "movie-1"), OfflineStorage.key(baseURL: away, itemID: "movie-1"))
    }
}
