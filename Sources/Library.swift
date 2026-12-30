import AVFoundation
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

struct Video: Identifiable, Codable, Hashable {
    var id = UUID()
    var title: String
    var fileName: String
    var duration: Double = 0
    var position: Double = 0
    var added = Date()
    var sourceID: String? // YouTube id. Optional so libraries saved by older versions still load.

    // Only the file name is stored: iOS changes the container path between installs.
    var url: URL { Paths.documents.appendingPathComponent(fileName) }
    var isAudio: Bool { url.pathExtension.lowercased() == "mp3" }
    /// Songs that came from YouTube can be swapped for the original video.
    var canGetVideo: Bool { isAudio && sourceID != nil }
    var thumbURL: URL { Paths.thumbs.appendingPathComponent("\(id.uuidString).jpg") }
}

struct Playlist: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var videoIDs: [UUID] = []
    var sourceID: String?
}

enum Paths {
    static let documents = URL.documentsDirectory
    static let support = URL.applicationSupportDirectory
    static let thumbs = support.appendingPathComponent("Thumbs", isDirectory: true)
    static let database = support.appendingPathComponent("library.json")
    static let playableExtensions: Set<String> = ["mp4", "m4v", "mov", "mp3"]

    static func isPlayable(_ url: URL) -> Bool {
        playableExtensions.contains(url.pathExtension.lowercased())
    }
}

/// A video handed over by the Photos picker, copied to a temp folder we own.
struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appendingPathComponent(received.file.lastPathComponent)
            try FileManager.default.copyItem(at: received.file, to: target)
            return PickedMovie(url: target)
        }
    }
}

@MainActor
final class Library: ObservableObject {
    private struct Snapshot: Codable {
        var videos: [Video]
        var playlists: [Playlist]
    }

    @Published private(set) var videos: [Video] = []
    @Published private(set) var playlists: [Playlist] = []
    @Published var importing = false
    @Published var message: String?
    /// Songs waiting for their video from the PC.
    @Published var gettingVideo: Set<UUID> = []

    private var loadingMetadata: Set<UUID> = []

    init() {
        try? FileManager.default.createDirectory(at: Paths.thumbs, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: Paths.database) {
            if let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) {
                videos = snapshot.videos
                playlists = snapshot.playlists
            } else {
                // Keep an unreadable database around instead of overwriting it.
                let backup = Paths.support.appendingPathComponent("library-\(Int(Date().timeIntervalSince1970)).bad.json")
                try? FileManager.default.moveItem(at: Paths.database, to: backup)
            }
        }
        scan()
    }

    func save() {
        do {
            let data = try JSONEncoder().encode(Snapshot(videos: videos, playlists: playlists))
            try data.write(to: Paths.database, options: .atomic)
        } catch {
            message = "Couldn't save library: \(error.localizedDescription)"
        }
    }

    func video(_ id: UUID) -> Video? { videos.first { $0.id == id } }
    func playlist(_ id: UUID) -> Playlist? { playlists.first { $0.id == id } }
    func videos(in playlist: Playlist) -> [Video] { playlist.videoIDs.compactMap { video($0) } }

    // MARK: Files

    /// Syncs with the Documents folder, which is also visible in the Files app.
    func scan() {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: Paths.documents, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return }

        let names = Set(files.filter { Paths.isPlayable($0) }.map { $0.lastPathComponent })
        let gone = Set(videos.filter { !names.contains($0.fileName) }.map { $0.id })
        if !gone.isEmpty { forget(gone) }

        let known = Set(videos.map { $0.fileName })
        for name in names.subtracting(known).sorted() {
            videos.append(Video(title: (name as NSString).deletingPathExtension, fileName: name))
        }
        save()

        // Zero duration means not read yet, or still being copied last time we looked.
        for video in videos where video.duration == 0 && !loadingMetadata.contains(video.id) {
            loadingMetadata.insert(video.id)
            Task { await loadMetadata(video) }
        }
    }

    private func loadMetadata(_ video: Video) async {
        let duration = await Self.readMetadata(url: video.url, thumbURL: video.thumbURL)
        loadingMetadata.remove(video.id)
        guard duration > 0, let i = videos.firstIndex(where: { $0.id == video.id }) else { return }
        videos[i].duration = duration
        save()
    }

    nonisolated private static func readMetadata(url: URL, thumbURL: URL) async -> Double {
        let asset = AVURLAsset(url: url)
        guard let time = try? await asset.load(.duration), time.seconds.isFinite else { return 0 }
        if url.pathExtension.lowercased() == "mp3" {
            await saveArtwork(of: asset, to: thumbURL)
            return time.seconds
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        let moment = CMTime(seconds: min(time.seconds * 0.1, 30), preferredTimescale: 600)
        if let result = try? await generator.image(at: moment) {
            try? UIImage(cgImage: result.image).jpegData(compressionQuality: 0.8)?.write(to: thumbURL)
        }
        return time.seconds
    }

    /// The PC helper embeds the YouTube thumbnail as cover art.
    nonisolated private static func saveArtwork(of asset: AVURLAsset, to thumbURL: URL) async {
        guard let metadata = try? await asset.load(.commonMetadata),
              let item = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierArtwork).first,
              let loaded = try? await item.load(.dataValue),
              let image = UIImage(data: loaded), image.size.width > 0 else { return }
        let scale = min(1, 640 / image.size.width)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let small = image.preparingThumbnail(of: size) ?? image
        try? small.jpegData(compressionQuality: 0.85)?.write(to: thumbURL)
    }

    func importFiles(_ urls: [URL], into playlistID: UUID? = nil) async {
        guard !urls.isEmpty else { return }
        importing = true
        let result = await Task.detached(priority: .userInitiated) { Self.copyIn(urls) }.value
        importing = false
        scan()
        if let playlistID {
            let names = Set(result.added)
            add(videos.filter { names.contains($0.fileName) }.map { $0.id }, to: playlistID)
        }
        if !result.failed.isEmpty {
            message = "Couldn't import (only mp4, mov, m4v and mp3 work):\n" + result.failed.joined(separator: "\n")
        }
    }

    nonisolated private static func copyIn(_ urls: [URL]) -> (added: [String], failed: [String]) {
        let fm = FileManager.default
        var added: [String] = []
        var failed: [String] = []
        for url in urls {
            guard Paths.isPlayable(url) else {
                failed.append(url.lastPathComponent)
                continue
            }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }

            // Copy to temp, then move, so a scan never sees a half-copied file.
            let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            var copied = false
            var coordinationError: NSError?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readable in
                copied = (try? fm.copyItem(at: readable, to: temp)) != nil
            }
            let target = freeURL(for: url.lastPathComponent)
            if copied, (try? fm.moveItem(at: temp, to: target)) != nil {
                added.append(target.lastPathComponent)
            } else {
                try? fm.removeItem(at: temp)
                failed.append(url.lastPathComponent)
            }
        }
        return (added, failed)
    }

    nonisolated private static func freeURL(for name: String) -> URL {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var url = Paths.documents.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = Paths.documents.appendingPathComponent("\(base) \(n).\(ext)")
            n += 1
        }
        return url
    }

    /// Takes over a finished download. The file name uses the YouTube id, so it is always valid.
    /// If we already have it as a song, the file is swapped and playlists, title and cover stay.
    func addDownloaded(_ file: URL, title: String, sourceID: String, fileExtension: String) throws {
        let target = Self.freeURL(for: "\(sourceID).\(fileExtension)")
        try FileManager.default.moveItem(at: file, to: target)
        if let i = videos.firstIndex(where: { $0.sourceID == sourceID }) {
            let old = videos[i].url
            videos[i].fileName = target.lastPathComponent
            save()
            try? FileManager.default.removeItem(at: old)
            return
        }
        videos.append(Video(title: title, fileName: target.lastPathComponent, sourceID: sourceID))
        scan()
    }

    /// Creates or updates the playlist made from a YouTube playlist, in YouTube's order.
    /// Videos the user added by hand stay at the end.
    func syncPlaylist(name: String, sourceID: String, order: [String]) {
        var byName: [String: UUID] = [:]
        for video in videos {
            if let source = video.sourceID { byName[source] = video.id }
        }
        let ids = order.compactMap { byName[$0] }
        if let i = playlists.firstIndex(where: { $0.sourceID == sourceID }) {
            let updated = ids + playlists[i].videoIDs.filter { !ids.contains($0) }
            guard updated != playlists[i].videoIDs else { return }
            playlists[i].videoIDs = updated
        } else {
            guard !ids.isEmpty else { return }
            playlists.append(Playlist(name: name, videoIDs: ids, sourceID: sourceID))
        }
        save()
    }

    // MARK: Videos

    func rename(_ id: UUID, to title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let i = videos.firstIndex(where: { $0.id == id }) else { return }
        videos[i].title = title
        save()
    }

    func setPosition(_ id: UUID, _ seconds: Double) {
        guard let i = videos.firstIndex(where: { $0.id == id }), videos[i].position != seconds else { return }
        videos[i].position = seconds
        save()
    }

    func delete(_ video: Video) {
        do {
            try FileManager.default.removeItem(at: video.url)
            forget([video.id])
            save()
        } catch {
            message = "Couldn't delete: \(error.localizedDescription)"
        }
    }

    private func forget(_ ids: Set<UUID>) {
        for video in videos where ids.contains(video.id) {
            try? FileManager.default.removeItem(at: video.thumbURL)
        }
        videos.removeAll { ids.contains($0.id) }
        for i in playlists.indices {
            playlists[i].videoIDs.removeAll { ids.contains($0) }
        }
    }

    // MARK: Playlists

    func createPlaylist(_ name: String, with ids: [UUID] = []) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        playlists.append(Playlist(name: name, videoIDs: ids))
        save()
    }

    func renamePlaylist(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        edit(id) { $0.name = name }
    }

    func add(_ ids: [UUID], to playlistID: UUID) {
        edit(playlistID) { playlist in
            for id in ids where !playlist.videoIDs.contains(id) { playlist.videoIDs.append(id) }
        }
    }

    func removeVideos(at offsets: IndexSet, from playlistID: UUID) {
        edit(playlistID) { $0.videoIDs.remove(atOffsets: offsets) }
    }

    func moveVideos(from source: IndexSet, to destination: Int, in playlistID: UUID) {
        edit(playlistID) { $0.videoIDs.move(fromOffsets: source, toOffset: destination) }
    }

    func deletePlaylists(at offsets: IndexSet) {
        playlists.remove(atOffsets: offsets)
        save()
    }

    func movePlaylists(from source: IndexSet, to destination: Int) {
        playlists.move(fromOffsets: source, toOffset: destination)
        save()
    }

    private func edit(_ id: UUID, _ change: (inout Playlist) -> Void) {
        guard let i = playlists.firstIndex(where: { $0.id == id }) else { return }
        change(&playlists[i])
        save()
    }
}
