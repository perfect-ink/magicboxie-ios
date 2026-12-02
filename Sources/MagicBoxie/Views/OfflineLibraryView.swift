import SwiftUI

/// The Downloads tab: movies kept on this iPhone or iPad, playable with no
/// network (see OfflineDownloadManager). Works fully offline; when signed in
/// to the media server it also refreshes the library on open and on pull,
/// which starts anything still waiting to download.
struct OfflineLibraryView: View {
    @EnvironmentObject private var downloads: OfflineDownloadManager
    @EnvironmentObject private var webClient: MagicBoxieWebClient

    @State private var missingFile: OfflineMovie?
    @State private var pendingRemoval: OfflineMovie?

    var body: some View {
        List {
            if !downloads.pendingMovies.isEmpty {
                Section("Downloading") {
                    ForEach(downloads.pendingMovies) { entry in
                        PendingRow(entry: entry)
                            .swipeActions {
                                Button(role: .destructive) { downloads.remove(entry) } label: {
                                    Label("Cancel", systemImage: "xmark")
                                }
                            }
                    }
                }
                .listRowBackground(Color.appElevatedSurface)
            }

            Section {
                ForEach(downloads.downloadedMovies) { entry in
                    Button {
                        play(entry)
                    } label: {
                        DownloadedRow(entry: entry)
                    }
                    .buttonStyle(.plain)
                    .swipeActions {
                        Button(role: .destructive) { pendingRemoval = entry } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                    .contextMenu {
                        Button { play(entry) } label: { Label("Play", systemImage: "play.fill") }
                        Button(role: .destructive) { pendingRemoval = entry } label: {
                            Label("Delete from \(ThisDevice.name)", systemImage: "trash")
                        }
                    }
                }
            } header: {
                if !downloads.downloadedMovies.isEmpty { Text("On this \(ThisDevice.name)") }
            } footer: {
                if !downloads.downloadedMovies.isEmpty {
                    Text("\(ByteCountFormatter.string(fromByteCount: downloads.totalBytesOnPhone, countStyle: .file)) used. Downloads use Wi-Fi only.")
                }
            }
            .listRowBackground(Color.appElevatedSurface)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Color.appBackground.ignoresSafeArea())
        .overlay {
            if downloads.movies.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("No downloads yet")
                        .font(.headline)
                    Text("Download movies from the Media Library tab to watch them here without a connection.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(32)
            }
        }
        .navigationTitle("Downloads")
        .refreshable { await refreshLibrary() }
        .task { await refreshLibrary() }
        .alert(
            "Movie file missing",
            isPresented: Binding(get: { missingFile != nil }, set: { if !$0 { missingFile = nil } })
        ) {
            Button("Delete", role: .destructive) {
                if let missingFile { downloads.remove(missingFile) }
                missingFile = nil
            }
            Button("Cancel", role: .cancel) { missingFile = nil }
        } message: {
            Text("Delete it here and download it again from the Media Library.")
        }
        .confirmationDialog(
            "Delete \u{201C}\(pendingRemoval?.movie.name ?? "")\u{201D} from this \(ThisDevice.name)?",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let pendingRemoval { downloads.remove(pendingRemoval) }
                pendingRemoval = nil
            }
        } message: {
            Text("You can download it again from the Media Library.")
        }
    }

    private func play(_ entry: OfflineMovie) {
        if !OfflinePlayback.play(entry, downloads: downloads) {
            missingFile = entry
        }
    }

    /// Picks up anything waiting (a 480p copy the server has finished, a
    /// download that failed) whenever the server is reachable. Silent when
    /// it isn't: this tab is mostly used away from home.
    private func refreshLibrary() async {
        if !webClient.isAuthenticated {
            await webClient.loginOnHomeNetwork()
        }
        guard webClient.isAuthenticated, !downloads.pendingMovies.isEmpty || webClient.movies.isEmpty else { return }
        await webClient.fetchMovies()
    }

    private struct DownloadedRow: View {
        let entry: OfflineMovie

        var body: some View {
            HStack(spacing: 12) {
                ThumbnailImage(primaryURL: entry.movie.posterURL, fallbackURL: nil)
                    .frame(width: 48, height: 72)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.movie.name).font(.headline)
                    HStack(spacing: 4) {
                        if let year = entry.movie.productionYear { Text(String(year)) }
                        if entry.movie.durationMinutes > 0 { Text("\u{00B7} \(entry.movie.durationMinutes) min") }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Text(entry.statusText).font(.caption).foregroundStyle(.secondary)
                    if entry.playbackPosition > 0, entry.movie.durationMinutes > 0 {
                        ProgressView(value: min(1, entry.playbackPosition / Double(entry.movie.durationMinutes * 60)))
                            .tint(.appAccent)
                            .accessibilityLabel("Watched part")
                    }
                }
                Spacer()
                Image(systemName: "play.circle.fill")
                    .font(.title)
                    .foregroundStyle(Color.appAccent)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityHint("Plays the movie")
        }
    }

    private struct PendingRow: View {
        @EnvironmentObject private var downloads: OfflineDownloadManager
        let entry: OfflineMovie

        var body: some View {
            HStack(spacing: 12) {
                ThumbnailImage(primaryURL: entry.movie.posterURL, fallbackURL: nil)
                    .frame(width: 40, height: 60)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.movie.name)
                    if entry.state == .downloading, entry.bytesExpected > 0 {
                        ProgressView(value: entry.progress).tint(.appAccent)
                    }
                    Text(entry.statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if case .failed = entry.state {
                    Button {
                        downloads.retry(entry)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Retry download")
                }
            }
        }
    }
}
