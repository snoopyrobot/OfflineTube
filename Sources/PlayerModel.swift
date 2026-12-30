import AVKit
import Combine
import MediaPlayer
import SwiftUI

enum RepeatMode: Int {
    case off, all, one
    var next: RepeatMode { RepeatMode(rawValue: rawValue + 1) ?? .off }
}

@MainActor
final class PlayerModel: ObservableObject {
    @Published private(set) var queue: [UUID] = []
    @Published private(set) var index = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var shuffled = false
    @Published var repeatMode: RepeatMode = .off
    @Published var isExpanded = false

    let player = AVPlayer()
    // Owned here so picture in picture survives closing the player screen.
    let controller = AVPlayerViewController()

    private let library: Library
    private var originalQueue: [UUID] = []
    private var subscriptions: Set<AnyCancellable> = []
    private var timeObserver: Any?
    private let artworkView = UIImageView()

    init(library: Library) {
        self.library = library
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        controller.player = player
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.updatesNowPlayingInfoCenter = false
        setUpArtwork()
        observe()
        setUpRemoteCommands()
    }

    var currentID: UUID? { queue.indices.contains(index) ? queue[index] : nil }
    var current: Video? { currentID.flatMap { library.video($0) } }
    var hasNext: Bool { index + 1 < queue.count || (repeatMode == .all && !queue.isEmpty) }

    // MARK: Queue

    func play(_ ids: [UUID], startingAt id: UUID? = nil, shuffle: Bool = false) {
        guard !ids.isEmpty else { return }
        savePosition()
        originalQueue = ids
        shuffled = shuffle
        queue = shuffle ? ids.shuffled() : ids
        index = id.flatMap { queue.firstIndex(of: $0) } ?? 0
        isExpanded = true
        load()
    }

    func jump(to newIndex: Int) {
        guard queue.indices.contains(newIndex) else { return }
        savePosition()
        index = newIndex
        load()
    }

    func next() {
        if index + 1 < queue.count {
            jump(to: index + 1)
        } else if repeatMode == .all {
            jump(to: 0)
        }
    }

    func previous() {
        if player.currentTime().seconds > 3 || index == 0 {
            player.seek(to: .zero)
            updateNowPlaying()
        } else {
            jump(to: index - 1)
        }
    }

    func toggleShuffle() {
        guard let id = currentID else { return }
        shuffled.toggle()
        if shuffled {
            queue = [id] + queue.filter { $0 != id }.shuffled()
            index = 0
        } else {
            queue = originalQueue
            index = queue.firstIndex(of: id) ?? 0
        }
    }

    /// Call before deleting a video.
    func remove(_ id: UUID) {
        originalQueue.removeAll { $0 == id }
        guard let removed = queue.firstIndex(of: id) else { return }
        let wasCurrent = removed == index
        queue.remove(at: removed)
        if removed < index { index -= 1 }
        guard wasCurrent else { return }
        if queue.isEmpty {
            stop()
        } else {
            index = min(index, queue.count - 1)
            load()
        }
    }

    func stop() {
        savePosition()
        player.pause()
        player.replaceCurrentItem(with: nil)
        queue = []
        originalQueue = []
        index = 0
        isExpanded = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: Playback

    func togglePlay() {
        if isPlaying { player.pause() } else { resume() }
    }

    private func resume() {
        if let item = player.currentItem, item.duration.isNumeric, item.currentTime() >= item.duration {
            player.seek(to: .zero)
        }
        player.play()
    }

    /// Call after a song's file was swapped for its video.
    func reload(_ id: UUID) {
        if currentID == id { load(autoplay: isPlaying) }
    }

    /// Cover art sits between the video and the controls, and is only filled for songs.
    private func setUpArtwork() {
        controller.loadViewIfNeeded()
        guard let overlay = controller.contentOverlayView else { return }
        artworkView.contentMode = .scaleAspectFit
        artworkView.frame = overlay.bounds
        artworkView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.addSubview(artworkView)
    }

    private func load(autoplay: Bool = true) {
        guard let video = current else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        player.replaceCurrentItem(with: AVPlayerItem(url: video.url))
        if video.position > 0 {
            player.seek(to: CMTime(seconds: video.position, preferredTimescale: 600))
        }
        if autoplay { player.play() }
        updateNowPlaying()
    }

    /// Remembers where we are; barely started or nearly finished videos restart from the top.
    func savePosition() {
        guard let id = currentID, let item = player.currentItem, item.duration.isNumeric else { return }
        let time = item.currentTime().seconds
        let nearEdge = time < 5 || time > item.duration.seconds - 10
        library.setPosition(id, nearEdge ? 0 : time)
    }

    private func finished() {
        savePosition()
        if repeatMode == .one {
            player.seek(to: .zero)
            player.play()
        } else {
            next()
        }
    }

    private func observe() {
        player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self else { return }
                self.isPlaying = status != .paused
                if status == .paused { self.savePosition() }
                self.updateNowPlaying()
            }
            .store(in: &subscriptions)

        NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self, let item = note.object as? AVPlayerItem,
                      item === self.player.currentItem else { return }
                self.finished()
            }
            .store(in: &subscriptions)

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 10, preferredTimescale: 1), queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying else { return }
                self.savePosition()
                self.updateNowPlaying()
            }
        }
    }

    // MARK: Lock screen

    private func setUpRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        on(center.playCommand) { $0.resume() }
        on(center.pauseCommand) { $0.player.pause() }
        on(center.togglePlayPauseCommand) { $0.togglePlay() }
        on(center.nextTrackCommand) { $0.next() }
        on(center.previousTrackCommand) { $0.previous() }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let time = CMTime(seconds: event.positionTime, preferredTimescale: 600)
            Task { @MainActor [weak self] in
                guard let self else { return }
                _ = await self.player.seek(to: time)
                self.updateNowPlaying()
            }
            return .success
        }
    }

    private func on(_ command: MPRemoteCommand, _ action: @escaping @MainActor (PlayerModel) -> Void) {
        command.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                if let self { action(self) }
            }
            return .success
        }
    }

    private func updateNowPlaying() {
        guard let video = current else { return }
        artworkView.image = video.isAudio ? ThumbCache.image(for: video) : nil
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: video.title,
            MPMediaItemPropertyPlaybackDuration: video.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0, player.currentTime().seconds),
            MPNowPlayingInfoPropertyPlaybackRate: Double(player.rate)
        ]
        if let image = ThumbCache.image(for: video) {
            info[MPMediaItemPropertyArtwork] = Self.artwork(image)
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // Nonisolated because the system calls the artwork closure off the main thread.
    nonisolated private static func artwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
}
