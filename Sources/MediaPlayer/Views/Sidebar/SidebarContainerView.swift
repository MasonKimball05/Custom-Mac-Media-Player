import SwiftUI

/// The sidebar: the local playlist, the desktop media library, or the current video's
/// subtitles as searchable text.
struct SidebarContainerView: View {
    @ObservedObject var viewModel: PlayerViewModel
    @Binding var showingHomeScreen: Bool
    let onOpenFile: () -> Void

    enum Tab: String, CaseIterable {
        case playlist, library, transcript

        var title: String {
            switch self {
            case .playlist: "Playlist"
            case .library: "Library"
            case .transcript: "Subtitles"
            }
        }

        var systemImage: String {
            switch self {
            case .playlist: "list.and.film"
            case .library: "externaldrive.connected.to.line.below"
            case .transcript: "captions.bubble"
            }
        }
    }

    static let tabKey = "sidebarTab"
    @AppStorage(Self.tabKey) private var tab: Tab = .playlist
    @State private var glow: CGImage?

    var body: some View {
        VStack(spacing: 0) {
            SidebarTabBar(selection: $tab)
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 4)

            switch tab {
            case .playlist:
                PlaylistSidebarView(viewModel: viewModel, showingHomeScreen: $showingHomeScreen, onOpenFile: onOpenFile)
            case .library:
                LibrarySidebarView(viewModel: viewModel, showingHomeScreen: $showingHomeScreen)
            case .transcript:
                TranscriptSidebarView(viewModel: viewModel)
            }
        }
        // Both run up behind the toolbar, so the color doesn't stop at a line under it.
        .background { SidebarGlow(image: glow).ignoresSafeArea(edges: .top) }
        .background(.ultraThinMaterial, ignoresSafeAreaEdges: .top)
        .task(id: viewModel.currentItemID) {
            let image: CGImage? = if let item = viewModel.currentItem { await viewModel.playlistThumbnail(for: item) } else { nil }
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.8)) { glow = image }
        }
    }
}
