import AVKit
import SwiftUI

struct PlayerSurface: UIViewControllerRepresentable {
    let controller: AVPlayerViewController
    func makeUIViewController(context: Context) -> AVPlayerViewController { controller }
    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {}
}

struct PlayerScreen: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var player: PlayerModel
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        let landscape = verticalSizeClass == .compact
        GeometryReader { geo in
            VStack(spacing: 0) {
                if !landscape { topBar }
                PlayerSurface(controller: player.controller)
                    .frame(height: landscape ? geo.size.height : min(geo.size.width * 9 / 16, geo.size.height * 0.6))
                    .background(Color.black)
                if !landscape {
                    details
                    upNext
                }
            }
        }
        .background(landscape ? Color.black : Color(.systemBackground))
        .statusBarHidden(landscape)
    }

    private var topBar: some View {
        HStack {
            Button { player.isExpanded = false } label: {
                Image(systemName: "chevron.down").font(.title3.bold()).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Minimize player")
            Spacer()
            Text("\(player.index + 1) of \(player.queue.count)")
                .font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            Color.clear.frame(width: 44, height: 44)
        }
        .padding(.horizontal, 8)
    }

    /// Swipe left or right here to flip videos, down to minimize.
    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(player.current?.title ?? "")
                .font(.headline).lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let video = player.current {
                GetVideoButton(video: video).font(.subheadline).buttonStyle(.bordered)
            }
            HStack {
                control("shuffle", "Shuffle", active: player.shuffled) { player.toggleShuffle() }
                Spacer()
                control("backward.end.fill", "Previous") { player.previous() }
                Spacer()
                control(player.isPlaying ? "pause.fill" : "play.fill", "Play or pause") { player.togglePlay() }
                    .font(.title)
                Spacer()
                control("forward.end.fill", "Next") { player.next() }
                    .disabled(!player.hasNext)
                Spacer()
                control(player.repeatMode == .one ? "repeat.1" : "repeat", "Repeat",
                        active: player.repeatMode != .off) { player.repeatMode = player.repeatMode.next }
            }
            .font(.title3)
        }
        .padding()
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 30).onEnded { drag in
                let x = drag.translation.width
                let y = drag.translation.height
                if abs(x) > abs(y) {
                    if x < -50 { player.next() }
                    if x > 50 {
                        if player.index > 0 { player.jump(to: player.index - 1) } else { player.previous() }
                    }
                } else if y > 60 {
                    player.isExpanded = false
                }
            }
        )
    }

    private func control(_ icon: String, _ label: String, active: Bool = false,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).frame(width: 44, height: 44)
        }
        .tint(active ? Color.red : Color.primary)
        .accessibilityLabel(label)
    }

    private var upNext: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(Array(player.queue.enumerated()), id: \.element) { position, id in
                    if let video = library.video(id) {
                        Button { player.jump(to: position) } label: {
                            VideoRow(video: video, highlighted: position == player.index)
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(position == player.index ? Color.red.opacity(0.12) : Color.clear)
                    }
                }
            }
            .listStyle(.plain)
            .onAppear { if let id = player.currentID { proxy.scrollTo(id, anchor: .top) } }
            .onChange(of: player.currentID) { _, id in
                if let id { withAnimation { proxy.scrollTo(id, anchor: .top) } }
            }
        }
    }
}

struct MiniPlayer: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var player: PlayerModel

    var body: some View {
        if let video = player.current {
            HStack(spacing: 12) {
                Button { player.isExpanded = true } label: {
                    HStack(spacing: 12) {
                        Thumb(video: video, width: 72)
                        Text(video.title).font(.subheadline).lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button { player.togglePlay() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").frame(width: 36, height: 44)
                }
                .accessibilityLabel("Play or pause")
                Button { player.next() } label: {
                    Image(systemName: "forward.end.fill").frame(width: 36, height: 44)
                }
                .disabled(!player.hasNext)
                .accessibilityLabel("Next")
                Button { player.stop() } label: {
                    Image(systemName: "xmark").frame(width: 36, height: 44)
                }
                .accessibilityLabel("Close player")
            }
            .tint(.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.bar)
        }
    }
}
