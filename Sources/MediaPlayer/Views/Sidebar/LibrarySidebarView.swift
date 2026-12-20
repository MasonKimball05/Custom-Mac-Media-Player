import SwiftUI

/// Browse and search the desktop's media library (shelf) and play from it.
struct LibrarySidebarView: View {
    @ObservedObject var viewModel: PlayerViewModel
    @Binding var showingHomeScreen: Bool

    private enum LoadState: Equatable {
        case idle, loading, ready
        case failed(String)
    }

    @State private var roots: [String] = []
    @State private var root = ""
    @State private var path: [String] = []        // folder stack under the root
    @State private var listing: ShelfListing?
    @State private var searchText = ""
    @State private var searchResults: [ShelfFile] = []
    @State private var state: LoadState = .idle
    @State private var selection: String?

    private var isSearching: Bool { !searchText.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            header
            content
        }
        .task { await loadRoots() }
        .task(id: searchText) { await runSearch() }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    if roots.count > 1 {
                        Menu {
                            ForEach(roots, id: \.self) { name in
                                Button { switchRoot(to: name) } label: {
                                    if name == root { Label(name, systemImage: "checkmark") } else { Text(name) }
                                }
                            }
                        } label: {
                            HStack(spacing: 5) {
                                title
                                Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .help("Switch Library")
                    } else {
                        title
                    }
                    Text("On your desktop").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                SidebarIconButton(systemImage: "arrow.clockwise", help: "Refresh") {
                    Task { roots.isEmpty ? await loadRoots() : await browse() }
                }
            }
            .padding(.horizontal, 2)

            SidebarSearchField(prompt: "Search library", text: $searchText)
                .disabled(roots.isEmpty)

            if !path.isEmpty && !isSearching {
                Button {
                    path.removeLast()
                    Task { await browse() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.left").font(.system(size: 10, weight: .bold))
                        Text(path.joined(separator: " \u{203A} ")).lineLimit(1).truncationMode(.head)
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Back")
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private var title: some View {
        Text(root.isEmpty ? "Library" : root).font(.system(size: 17, weight: .bold)).lineLimit(1)
    }

    private func switchRoot(to name: String) {
        root = name
        path = []
        Task { await browse() }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        switch state {
        case .failed(let message):
            unavailable(message)
        case .loading where listing == nil && searchResults.isEmpty:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        default:
            List(selection: $selection) {
                if isSearching {
                    if searchResults.isEmpty && state == .ready {
                        Text("No matches").foregroundStyle(.secondary)
                    }
                    ForEach(searchResults) { fileRow($0, showPath: true) }
                } else if let listing {
                    ForEach(listing.dirs, id: \.self) { dir in
                        HStack(spacing: 10) {
                            Image(systemName: "folder.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 34, height: 30)
                                .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
                            Text(dir).font(.system(size: 12.5, weight: .medium)).lineLimit(2)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold)).foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 2)
                            .tag("dir:" + dir)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { open(dir) }
                            .contextMenu { Button("Open") { open(dir) } }
                    }
                    ForEach(listing.files) { fileRow($0, showPath: false) }
                    if listing.dirs.isEmpty && listing.files.isEmpty {
                        Text("This folder is empty").foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
        }
    }

    private func fileRow(_ file: ShelfFile, showPath: Bool) -> some View {
        ShelfFileRow(file: file, detail: caption(for: file, showPath: showPath),
                     isCurrent: isCurrent(file), isPlaying: isCurrent(file) && viewModel.isPlaying, clock: viewModel.clock)
        .tag("file:" + file.id)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { play(file) }
        .contextMenu {
            Button("Play") { play(file) }
            Button("Add to Playlist") { viewModel.enqueueLibraryFiles([file]) }
        }
        .help(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
    }

    private func isCurrent(_ file: ShelfFile) -> Bool {
        viewModel.currentItem.flatMap { ShelfClient.fileID(of: $0.url) } == file.id
    }

    private func caption(for file: ShelfFile, showPath: Bool) -> String {
        if isCurrent(file) { return viewModel.isPlaying ? "Now playing" : "Paused" }
        if showPath { return "\(file.root)/\(file.path)" }
        if let position = file.position, position > 0 { return "Resume at \(TimeFormatter.string(from: position))" }
        return ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)
    }

    private func unavailable(_ message: String) -> some View {
        SidebarPlaceholder(
            systemImage: ShelfClient.shared.isConfigured ? "desktopcomputer.trianglebadge.exclamationmark" : "externaldrive.connected.to.line.below",
            message: message
        ) {
            if ShelfClient.shared.isConfigured {
                Button("Try Again") { Task { await loadRoots() } }
            } else {
                SettingsLink { Text("Open Settings") }
            }
        }
    }

    // MARK: Actions

    private func play(_ file: ShelfFile) {
        viewModel.playLibraryFile(file)
        showingHomeScreen = false
    }

    private func open(_ dir: String) {
        path.append(dir)
        Task { await browse() }
    }

    private func loadRoots() async {
        state = .loading
        do {
            let r = try await ShelfClient.shared.roots()
            roots = r.roots
            if !roots.contains(root) { root = roots.first ?? "" }
            await browse()
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func browse() async {
        guard !root.isEmpty else { return }
        state = .loading
        do {
            listing = try await ShelfClient.shared.browse(root: root, path: path.joined(separator: "/"))
            state = .ready
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func runSearch() async {
        guard isSearching else {
            searchResults = []
            return
        }
        // .task(id:) cancels the previous search on each keystroke, so this
        // short pause debounces typing before hitting the server.
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        do {
            searchResults = try await ShelfClient.shared.search(searchText)
            state = .ready
        } catch is CancellationError {
        } catch {
            state = .failed(error.localizedDescription)
        }
    }
}

/// A library file, with its poster frame from the desktop once there is one.
private struct ShelfFileRow: View {
    let file: ShelfFile
    let detail: String
    let isCurrent: Bool
    let isPlaying: Bool
    let clock: PlaybackClock
    @State private var image: NSImage?

    var body: some View {
        SidebarMediaRow(
            title: (file.name as NSString).deletingPathExtension, detail: detail, isVideo: file.isVideo, duration: file.duration,
            watched: file.watchedFraction, isCurrent: isCurrent, isPlaying: isPlaying, clock: isCurrent ? clock : nil,
            image: image.map { Image(nsImage: $0) }
        )
        .task(id: file.id) {
            guard file.isVideo else { return }
            image = ShelfThumbnails.shared.cached(file.id)
            if image == nil {
                image = await ShelfThumbnails.shared.image(for: file.id)
            }
        }
    }
}
