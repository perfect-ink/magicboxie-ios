import SwiftUI

@main
struct MagicBoxieApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var bleManager = BLEManager()
    @StateObject private var artworkStore = MovieArtworkStore()
    // Shared so ContentView can show/hide the Media Library tab based on
    // the same login state RemoteLibraryView uses - a second, independent
    // MagicBoxieWebClient (as MovieArtworkStore keeps internally) would work
    // too (Keychain keeps their tokens in sync) but would double up on
    // fetchMovies() calls and lag a beat behind on isAuthenticated.
    @StateObject private var webClient = MagicBoxieWebClient()
    // A singleton: iOS can relaunch the app in the background to hand over
    // finished downloads before any view exists (see AppDelegate).
    @StateObject private var downloads = OfflineDownloadManager.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(bleManager)
                .environmentObject(artworkStore)
                .environmentObject(webClient)
                .environmentObject(downloads)
                .onAppear { downloads.webClient = webClient }
                // Every library refresh starts any kept movie that's ready
                // to download (see OfflineDownloadManager.sync).
                .onReceive(webClient.$movies) { movies in
                    downloads.webClient = webClient
                    if !movies.isEmpty { downloads.sync(with: movies) }
                }
                .preferredColorScheme(.dark)
                .tint(.appAccent)
                .onOpenURL { url in
                    guard url == SharedUploadStore.importURL else { return }
                    Task {
                        for fileURL in SharedUploadStore.pendingUploadURLs() {
                            await bleManager.uploadMovieIfNeeded(fileURL: fileURL)
                            SharedUploadStore.remove(fileURL)
                        }
                    }
                }
        }
    }
}
