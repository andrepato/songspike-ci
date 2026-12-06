import SwiftUI

/// Build 13 (RenderSpike structure): the Songs tab — My Songs as
/// its own tab, RenderSpike's Gallery analog. Build 12 behaviour
/// relocated unchanged: every created song, newest first, tap to
/// play; per-song share; swipe rename / delete; the storage
/// total in the footer.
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
                    Form {
                        Section {
                            RunStatusBanner()
                        }
                        Section {
                            ForEach(viewModel.createdSongs) { song in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(song.displayTitle)
                                            .lineLimit(1)
                                        if let style = song.styleName {
                                            Text(style)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    ShareLink(item: song.url) {
                                        Image(systemName: "square.and.arrow.up")
                                    }
                                    Button(player.loadedURL == song.url && player.isPlaying ? "Pause" : "Play") {
                                        if player.loadedURL == song.url {
                                            player.togglePlayPause()
                                        } else {
                                            player.load(url: song.url)
                                            player.togglePlayPause()
                                        }
                                    }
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
}
