import SwiftUI

@main
struct OfflineTubeApp: App {
    @StateObject private var library: Library
    @StateObject private var player: PlayerModel
    @StateObject private var importer: YouTubeImporter
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let library = Library()
        _library = StateObject(wrappedValue: library)
        _player = StateObject(wrappedValue: PlayerModel(library: library))
        _importer = StateObject(wrappedValue: YouTubeImporter(library: library))
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(library)
                .environmentObject(player)
                .environmentObject(importer)
                .tint(.red)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { library.scan() }
            if phase == .background { player.savePosition() }
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var player: PlayerModel

    var body: some View {
        TabView {
            NavigationStack { PlaylistsScreen() }
                .safeAreaInset(edge: .bottom, spacing: 0) { MiniPlayer() }
                .tabItem { Label("Playlists", systemImage: "list.and.film") }
            NavigationStack { LibraryScreen() }
                .safeAreaInset(edge: .bottom, spacing: 0) { MiniPlayer() }
                .tabItem { Label("Library", systemImage: "film.stack") }
            NavigationStack { YouTubeScreen() }
                .safeAreaInset(edge: .bottom, spacing: 0) { MiniPlayer() }
                .tabItem { Label("YouTube", systemImage: "arrow.down.circle") }
        }
        .fullScreenCover(isPresented: $player.isExpanded) {
            PlayerScreen()
                .environmentObject(library)
                .environmentObject(player)
        }
        .alert("OfflineTube", isPresented: isPresent($library.message)) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(library.message ?? "")
        }
    }
}
