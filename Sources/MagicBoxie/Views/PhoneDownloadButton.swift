import SwiftUI
import UIKit

/// "iPhone" or "iPad", for labels about keeping movies on this device.
enum ThisDevice {
    static var name: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }
}

/// Download-to-this-phone control for a media server movie, in the Media
/// Library rows (icon only) and the movie's detail screen (with titles).
/// Offers the 480p copy (default, much smaller) or full quality, then shows
/// progress, waiting, failed or downloaded from OfflineDownloadManager.
struct PhoneDownloadButton: View {
    @EnvironmentObject private var downloads: OfflineDownloadManager
    let movie: RemoteMovie
    var showsTitle = false

    var body: some View {
        let entry = downloads.entry(for: movie)
        VStack(alignment: .leading, spacing: 8) {
            switch entry?.state {
            case .downloaded:
                label("On this \(ThisDevice.name)", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .downloading:
                HStack(spacing: 8) {
                    if let entry, entry.bytesExpected > 0 {
                        ProgressView(value: entry.progress)
                            .progressViewStyle(.circular)
                    } else {
                        ProgressView()
                    }
                    if showsTitle, let entry { Text(entry.statusText).font(.subheadline) }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Downloading to \(ThisDevice.name)")
            case .waitingForServer:
                // Waiting can take a while (the Pi makes 480p copies one at
                // a time), so full quality is one tap away.
                Menu {
                    fullQualityButton
                    cancelButton
                } label: {
                    label("Waiting for the 480p copy", systemImage: "clock")
                }
                .tint(.secondary)
            case .failed:
                Menu {
                    Button {
                        if let entry { downloads.retry(entry) }
                    } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                    }
                    if entry?.quality == .compact { fullQualityButton }
                    cancelButton
                } label: {
                    label("Retry download", systemImage: "exclamationmark.arrow.circlepath")
                } primaryAction: {
                    if let entry { downloads.retry(entry) }
                }
                .tint(.orange)
            case nil:
                if movie.isReady {
                    menu
                }
            }
            if showsTitle, let entry, case .failed(let message) = entry.state {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var menu: some View {
        Menu {
            Button {
                downloads.keep(movie, quality: .compact)
            } label: {
                Label(movie.isCompactCopyReady ? "Download 480p (smaller)" : "Download 480p when it\u{2019}s ready",
                      systemImage: "arrow.down.circle")
            }
            Button {
                downloads.keep(movie, quality: .original)
            } label: {
                Label("Download full quality", systemImage: "arrow.down.circle.fill")
            }
        } label: {
            label("Download to \(ThisDevice.name)", systemImage: "arrow.down.circle")
        } primaryAction: {
            downloads.keep(movie, quality: .compact)
        }
        .tint(.appAccent)
        .accessibilityHint("Tap for the 480p copy, or hold to choose full quality")
    }

    private var fullQualityButton: some View {
        Button {
            downloads.keep(movie, quality: .original)
        } label: {
            Label("Download full quality instead", systemImage: "arrow.down.circle.fill")
        }
    }

    private var cancelButton: some View {
        Button(role: .destructive) {
            if let entry = downloads.entry(for: movie) { downloads.remove(entry) }
        } label: {
            Label("Cancel download", systemImage: "xmark")
        }
    }

    private func label(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
            if showsTitle { Text(title) }
        }
        .font(showsTitle ? .headline : .body)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
    }
}
