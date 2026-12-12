import SwiftUI

/// Build 15 (per-screen redesign): the Songs tab, organised
/// around its one job — a library: find a song, play it, share
/// it. Newest first (the view model's order), actions on the
/// item, nothing else competing: the run banner appears only
/// while a run or a parked request actually exists, and the
/// storage total sits in the footer where library metadata
/// belongs. Presentation adapted from RenderSpike's
/// GalleryView — its list-to-detail shape (tap an item for its
/// detail screen with metadata rows and Share / Delete) — with
/// one deliberate adaptation: RenderSpike's grid of artwork
/// thumbnails becomes rows, because songs have no artwork and
/// a grid of identical tiles would hide the titles the user is
/// scanning for; and Play lives on the row itself, because
/// "play it" is this screen's primary act, not a detail-screen
/// errand. Rename stays a swipe action (Build 12), Delete a
/// swipe action and a detail-screen button with confirmation
/// (RenderSpike's detail idiom).
struct SongsView: View {
    @EnvironmentObject private var viewModel: GenerationViewModel
    @EnvironmentObject private var player: AudioPlayer
    /// Build 12 (P1 My Songs): the song being renamed, if any.
    @State private var renamingSong: GenerationViewModel.CreatedSong?
    @State private var renameText = ""

    var body: some View {
        NavigationStack {
            Group {
                if viewModel.createdSongs.isEmpty {
                    Form {
                        Section {
                            // Build 14: run / parked-intent
                            // status is visible on this tab too
                            // (crash review #1).
                            RunStatusBanner()
                        }
                        Section {
                            ContentUnavailableView("No songs yet",
                                                   systemImage: "music.note.list",
                                                   description: Text("Songs you create appear here — tap Create a song in the Create tab to make the first one."))
                        }
                    }
                } else {
                    List {
                        Section {
                            RunStatusBanner()
                        }
                        Section {
                            ForEach(viewModel.createdSongs) { song in
                                NavigationLink {
                                    SongDetailView(song: song)
                                } label: {
                                    songRow(song)
                                }
                                .swipeActions(edge: .trailing) {
                                    Button("Delete", role: .destructive) {
                                        if player.loadedURL == song.url { player.stop() }
                                        viewModel.deleteSong(song)
                                    }
                                    Button("Rename") {
                                        renameText = song.displayTitle
                                        renamingSong = song
                                    }
                                    .tint(.blue)
                                }
                            }
                        } footer: {
                            Text("Storage used: \(Format.bytes(viewModel.createdSongsTotalBytes))")
                        }
                    }
                }
            }
            .navigationTitle("Songs")
            .alert("Rename song", isPresented: Binding(
                get: { renamingSong != nil },
                set: { if !$0 { renamingSong = nil } }
            )) {
                TextField("Title", text: $renameText)
                Button("Save") {
                    if let song = renamingSong {
                        viewModel.renameSong(song, to: renameText)
                    }
                    renamingSong = nil
                }
                Button("Cancel", role: .cancel) { renamingSong = nil }
            }
        }
    }

    /// One library row (RenderSpike's FileRow shape): the title
    /// the user scans for, a caption line with style and date,
    /// and Play on the row. Share / rename / delete live on the
    /// detail screen and the swipe actions.
    private func songRow(_ song: GenerationViewModel.CreatedSong) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(song.displayTitle)
                    .lineLimit(1)
                Text(caption(for: song))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                if player.loadedURL == song.url {
                    player.togglePlayPause()
                } else {
                    player.load(url: song.url)
                    player.togglePlayPause()
                }
            } label: {
                Image(systemName: player.loadedURL == song.url && player.isPlaying
                        ? "pause.circle.fill" : "play.circle.fill")
                    .font(.title3)
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 2)
    }

    private func caption(for song: GenerationViewModel.CreatedSong) -> String {
        var parts: [String] = []
        if let style = song.styleName { parts.append(style) }
        parts.append(song.createdAt.formatted(date: .abbreviated, time: .shortened))
        return parts.joined(separator: " · ")
    }
}

/// Build 15: one song's detail screen — RenderSpike's
/// GalleryDetailView shape adapted to audio: the player where
/// the artwork would be, metadata rows (label column + value,
/// text-selectable), then Share and Delete. Duration is not a
/// row: the creation sidecar does not record it, and this
/// screen shows only what the library actually knows.
private struct SongDetailView: View {
    @EnvironmentObject private var viewModel: GenerationViewModel
    @EnvironmentObject private var player: AudioPlayer
    @Environment(\.dismiss) private var dismiss
    let song: GenerationViewModel.CreatedSong
    @State private var showDeleteConfirm = false
    /// Build 19: the shared tap-validated share path (the
    /// per-song ShareLink was the same dead bare-URL mechanism
    /// as the Diagnostics one).
    @State private var shareItem: ShareItem?

    var body: some View {
        List {
            Section {
                Button {
                    if player.loadedURL == song.url {
                        player.togglePlayPause()
                    } else {
                        player.load(url: song.url)
                        player.togglePlayPause()
                    }
                } label: {
                    Label(player.loadedURL == song.url && player.isPlaying ? "Pause" : "Play",
                          systemImage: player.loadedURL == song.url && player.isPlaying
                            ? "pause.fill" : "play.fill")
                        .frame(maxWidth: .infinity)
                }
            }
            Section {
                meta("Title", song.displayTitle)
                if let style = song.styleName { meta("Style", style) }
                meta("Created", song.createdAt.formatted(date: .abbreviated, time: .standard))
                meta("File", song.url.lastPathComponent)
            }
            Section {
                Button {
                    if DiagnosticsFileCatalog.isShareable(song.url) {
                        shareItem = ShareItem(url: song.url, subject: song.displayTitle)
                    }
                } label: {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                Button(role: .destructive) {
                    showDeleteConfirm = true
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
        .sheet(item: $shareItem) { item in
            ActivityShareSheet(item: item)
        }
        .navigationTitle(song.displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Delete this song?", isPresented: $showDeleteConfirm) {
            Button("Delete", role: .destructive) {
                if player.loadedURL == song.url { player.stop() }
                viewModel.deleteSong(song)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func meta(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label).foregroundStyle(.secondary).frame(width: 76, alignment: .leading)
            Text(value).textSelection(.enabled)
        }
        .font(.footnote)
    }
}
