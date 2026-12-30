import SwiftUI

struct PlaylistsScreen: View {
    @EnvironmentObject private var library: Library
    @State private var creating = false
    @State private var name = ""

    var body: some View {
        List {
            ForEach(library.playlists) { playlist in
                NavigationLink(value: playlist.id) {
                    HStack(spacing: 12) {
                        Thumb(video: library.videos(in: playlist).first)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(playlist.name).font(.headline).lineLimit(2)
                            Text("\(playlist.videoIDs.count) videos")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .onDelete { library.deletePlaylists(at: $0) }
            .onMove { library.movePlaylists(from: $0, to: $1) }
        }
        .listStyle(.plain)
        .overlay {
            if library.playlists.isEmpty {
                ContentUnavailableView("No playlists yet", systemImage: "list.and.film",
                                       description: Text("Tap + to make one."))
            }
        }
        .navigationTitle("Playlists")
        .navigationDestination(for: UUID.self) { PlaylistScreen(playlistID: $0) }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { EditButton() }
            ToolbarItem(placement: .topBarTrailing) {
                Button("New Playlist", systemImage: "plus") {
                    name = ""
                    creating = true
                }
            }
        }
        .alert("New Playlist", isPresented: $creating) {
            TextField("Name", text: $name)
            Button("Create") { library.createPlaylist(name) }
            Button("Cancel", role: .cancel) {}
        }
    }
}

struct PlaylistScreen: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var player: PlayerModel
    let playlistID: UUID

    @State private var picking = false
    @State private var renaming = false
    @State private var name = ""

    var body: some View {
        if let playlist = library.playlist(playlistID) {
            content(playlist)
        } else {
            ContentUnavailableView("Playlist deleted", systemImage: "trash")
        }
    }

    private func content(_ playlist: Playlist) -> some View {
        List {
            if !playlist.videoIDs.isEmpty {
                HStack(spacing: 12) {
                    Button { player.play(playlist.videoIDs) } label: {
                        Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    Button { player.play(playlist.videoIDs, shuffle: true) } label: {
                        Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                .listRowSeparator(.hidden)
            }
            ForEach(library.videos(in: playlist)) { video in
                Button { player.play(playlist.videoIDs, startingAt: video.id) } label: {
                    VideoRow(video: video)
                }
                .buttonStyle(.plain)
                .contextMenu { GetVideoButton(video: video) }
            }
            .onDelete { library.removeVideos(at: $0, from: playlistID) }
            .onMove { library.moveVideos(from: $0, to: $1, in: playlistID) }
        }
        .listStyle(.plain)
        .overlay {
            if playlist.videoIDs.isEmpty {
                ContentUnavailableView("Empty playlist", systemImage: "film",
                                       description: Text("Tap + to add videos."))
            }
        }
        .navigationTitle(playlist.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("Rename", systemImage: "pencil") {
                    name = playlist.name
                    renaming = true
                }
                EditButton()
                ImportMenu(playlistID: playlistID, addExisting: { picking = true })
            }
        }
        .sheet(isPresented: $picking) { VideoPicker(playlist: playlist) }
        .alert("Rename Playlist", isPresented: $renaming) {
            TextField("Name", text: $name)
            Button("Save") { library.renamePlaylist(playlistID, to: name) }
            Button("Cancel", role: .cancel) {}
        }
    }
}

struct VideoPicker: View {
    @EnvironmentObject private var library: Library
    @Environment(\.dismiss) private var dismiss
    let playlist: Playlist
    @State private var chosen: [UUID] = []
    @State private var search = ""

    private var available: [Video] {
        library.videos.filter {
            !playlist.videoIDs.contains($0.id)
                && (search.isEmpty || $0.title.localizedCaseInsensitiveContains(search))
        }
        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            List(available) { video in
                Button {
                    if let i = chosen.firstIndex(of: video.id) {
                        chosen.remove(at: i)
                    } else {
                        chosen.append(video.id)
                    }
                } label: {
                    HStack {
                        VideoRow(video: video)
                        Image(systemName: chosen.contains(video.id) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(chosen.contains(video.id) ? Color.red : Color.secondary)
                    }
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
            .overlay {
                if available.isEmpty {
                    ContentUnavailableView("Nothing to add", systemImage: "film")
                }
            }
            .searchable(text: $search)
            .navigationTitle("Add Videos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add \(chosen.count)") {
                        library.add(chosen, to: playlist.id)
                        dismiss()
                    }
                    .disabled(chosen.isEmpty)
                }
            }
        }
    }
}
