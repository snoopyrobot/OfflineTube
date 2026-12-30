import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

@MainActor
enum ThumbCache {
    private static let cache = NSCache<NSString, UIImage>()

    static func image(for video: Video) -> UIImage? {
        let key = video.id.uuidString as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let image = UIImage(contentsOfFile: video.thumbURL.path) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }
}

func timeText(_ seconds: Double) -> String {
    let s = Int(seconds)
    return s >= 3600
        ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
        : String(format: "%d:%02d", s / 60, s % 60)
}

struct Thumb: View {
    let video: Video?
    var width: CGFloat = 120

    var body: some View {
        ZStack {
            Color.gray.opacity(0.25)
            if let video, let image = ThumbCache.image(for: video) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "film").foregroundStyle(.secondary)
            }
        }
        .frame(width: width, height: width * 9 / 16)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// Swaps a song for its original video, downloaded by the PC.
struct GetVideoButton: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var importer: YouTubeImporter
    let video: Video

    var body: some View {
        if video.canGetVideo {
            let waiting = library.gettingVideo.contains(video.id)
            Button(waiting ? "Getting Video…" : "Get Video", systemImage: "film") { importer.getVideo(for: video) }
                .disabled(waiting)
        }
    }
}

struct VideoRow: View {
    @EnvironmentObject private var library: Library
    let video: Video
    var highlighted = false

    var body: some View {
        HStack(spacing: 12) {
            Thumb(video: video)
                .overlay(alignment: .bottomTrailing) {
                    if video.duration > 0 {
                        Text(timeText(video.duration))
                            .font(.caption2.bold()).foregroundStyle(.white)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4))
                            .padding(4)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if video.duration > 0 && video.position > 0 {
                        Color.red.frame(width: 120 * min(1, video.position / video.duration), height: 3)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) {
                Text(video.title)
                    .font(highlighted ? .subheadline.bold() : .subheadline)
                    .lineLimit(3)
                if library.gettingVideo.contains(video.id) {
                    Label("Getting video…", systemImage: "arrow.down.circle")
                        .font(.caption).foregroundStyle(.secondary)
                } else if video.isAudio {
                    Label("Audio", systemImage: "music.note")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }
}

/// "+" menu that imports from Files or Photos, optionally straight into a playlist.
struct ImportMenu: View {
    @EnvironmentObject private var library: Library
    var playlistID: UUID?
    var addExisting: (() -> Void)?

    @State private var showFiles = false
    @State private var showPhotos = false
    @State private var picked: [PhotosPickerItem] = []

    var body: some View {
        Menu {
            if let addExisting {
                Button("From Library", systemImage: "square.stack", action: addExisting)
            }
            Button("Import from Files", systemImage: "folder") { showFiles = true }
            Button("Import from Photos", systemImage: "photo") { showPhotos = true }
        } label: {
            if library.importing { ProgressView() } else { Image(systemName: "plus") }
        }
        .disabled(library.importing)
        .accessibilityLabel("Add videos")
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.movie, .video, .mp3],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                Task { await library.importFiles(urls, into: playlistID) }
            case .failure(let error):
                library.message = error.localizedDescription
            }
        }
        .photosPicker(isPresented: $showPhotos, selection: $picked, matching: .videos)
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            Task { await importPhotos(items) }
        }
    }

    private func importPhotos(_ items: [PhotosPickerItem]) async {
        library.importing = true
        var failures = 0
        for item in items {
            if let movie = try? await item.loadTransferable(type: PickedMovie.self) {
                await library.importFiles([movie.url], into: playlistID)
                try? FileManager.default.removeItem(at: movie.url.deletingLastPathComponent())
                library.importing = true
            } else {
                failures += 1
            }
        }
        library.importing = false
        if failures > 0 { library.message = "\(failures) video(s) couldn't be read from Photos." }
    }
}

struct LibraryScreen: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var player: PlayerModel
    @AppStorage("sortByName") private var sortByName = false

    @State private var search = ""
    @State private var renaming: Video?
    @State private var deleting: Video?
    @State private var newPlaylistFor: Video?
    @State private var text = ""

    private var shown: [Video] {
        let matches = search.isEmpty
            ? library.videos
            : library.videos.filter { $0.title.localizedCaseInsensitiveContains(search) }
        return matches.sorted {
            sortByName
                ? $0.title.localizedStandardCompare($1.title) == .orderedAscending
                : $0.added > $1.added
        }
    }

    var body: some View {
        let videos = shown
        List(videos) { video in
            Button { player.play(videos.map { $0.id }, startingAt: video.id) } label: {
                VideoRow(video: video)
            }
            .buttonStyle(.plain)
            .contextMenu { actions(for: video) }
            .swipeActions {
                Button("Delete", systemImage: "trash") { deleting = video }.tint(.red)
            }
        }
        .listStyle(.plain)
        .overlay {
            if library.videos.isEmpty {
                ContentUnavailableView("No videos yet", systemImage: "film.stack",
                                       description: Text("Tap + to import, or drop files into On My iPhone › OfflineTube in the Files app."))
            }
        }
        .navigationTitle("Library")
        .searchable(text: $search)
        .refreshable { library.scan() }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(sortByName ? "Name" : "Newest", systemImage: "arrow.up.arrow.down") { sortByName.toggle() }
                    .labelStyle(.titleAndIcon)
            }
            ToolbarItem(placement: .topBarTrailing) { ImportMenu() }
        }
        .alert("Rename", isPresented: isPresent($renaming), presenting: renaming) { video in
            TextField("Title", text: $text)
            Button("Save") { library.rename(video.id, to: text) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("New Playlist", isPresented: isPresent($newPlaylistFor), presenting: newPlaylistFor) { video in
            TextField("Name", text: $text)
            Button("Create") { library.createPlaylist(text, with: [video.id]) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Delete this video?", isPresented: isPresent($deleting), presenting: deleting) { video in
            Button("Delete", role: .destructive) {
                player.remove(video.id)
                library.delete(video)
            }
            Button("Cancel", role: .cancel) {}
        } message: { video in
            Text("“\(video.title)” will be removed from this phone and all playlists.")
        }
    }

    @ViewBuilder
    private func actions(for video: Video) -> some View {
        GetVideoButton(video: video)
        Menu("Add to Playlist", systemImage: "text.badge.plus") {
            ForEach(library.playlists) { playlist in
                Button(playlist.name) { library.add([video.id], to: playlist.id) }
            }
            Button("New Playlist…", systemImage: "plus") {
                text = ""
                newPlaylistFor = video
            }
        }
        Button("Rename", systemImage: "pencil") {
            text = video.title
            renaming = video
        }
        Button("Delete", systemImage: "trash", role: .destructive) { deleting = video }
    }
}

/// Bridges an optional item to the Bool that alerts want.
func isPresent<T>(_ item: Binding<T?>) -> Binding<Bool> {
    Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
}
