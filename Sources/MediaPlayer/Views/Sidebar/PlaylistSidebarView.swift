import SwiftUI
import UniformTypeIdentifiers

/// Playlist list. Reorderable, removable, shows what's currently playing with
/// a live equalizer glyph rather than just a highlighted row.
struct PlaylistSidebarView: View {
    @ObservedObject var viewModel: PlayerViewModel
    /// Closing this on any play action from here isn't conditional on anything actually
    /// changing in the player — clicking a playlist row unconditionally means "show me the
    /// player," independent of whether the click also happened to change `isPlaying` or
    /// `currentItemID` (clicking the already-playing item changes neither).
    @Binding var showingHomeScreen: Bool
    let onOpenFile: () -> Void

    @State private var showingClearConfirmation = false
    @State private var showingSaveAsSheet = false
    @State private var showingRenameSheet = false
    @State private var selection = Set<MediaItem.ID>()
    @State private var searchText = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Menu {
                        Section("Saved Playlists") {
                            if viewModel.savedPlaylists.isEmpty {
                                Text("No saved playlists yet")
                            }
                            ForEach(viewModel.savedPlaylists) { saved in
                                Button {
                                    viewModel.loadSavedPlaylist(id: saved.id)
                                } label: {
                                    if saved.id == viewModel.activeSavedPlaylistID {
                                        Label(saved.name, systemImage: "checkmark")
                                    } else {
                                        Text(saved.name)
                                    }
                                }
                            }
                        }

                        Divider()

                        Button("New Playlist") {
                            viewModel.startNewPlaylist()
                        }
                        Button("Save Playlist As\u{2026}") {
                            showingSaveAsSheet = true
                        }
                        .disabled(viewModel.playlist.isEmpty)

                        if let activeID = viewModel.activeSavedPlaylistID,
                           viewModel.savedPlaylists.contains(where: { $0.id == activeID }) {
                            Button("Rename\u{2026}") {
                                showingRenameSheet = true
                            }
                        }

                        if let activeID = viewModel.activeSavedPlaylistID,
                           let active = viewModel.savedPlaylists.first(where: { $0.id == activeID }) {
                            Button("Delete \u{201C}\(active.name)\u{201D}", role: .destructive) {
                                viewModel.deleteSavedPlaylist(id: activeID)
                            }
                        }

                        Divider()

                        Button(viewModel.duplicateCount > 0
                               ? "Remove \(viewModel.duplicateCount) Duplicate\(viewModel.duplicateCount == 1 ? "" : "s")"
                               : "Remove Duplicates") {
                            viewModel.removeDuplicates()
                            selection.removeAll()
                        }
                        .disabled(viewModel.duplicateCount == 0)

                        Divider()

                        Button(isAllSelected ? "Deselect All" : "Select All", action: toggleSelectAll)
                            .disabled(filteredPlaylist.isEmpty)
                        Button("Clear Playlist\u{2026}", role: .destructive) { showingClearConfirmation = true }
                            .disabled(viewModel.playlist.isEmpty)

                        Divider()

                        Button("Export to M3U\u{2026}") {
                            exportPlaylist()
                        }
                        .disabled(viewModel.playlist.isEmpty)
                        Button("Import M3U\u{2026}") {
                            importPlaylist()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(viewModel.activePlaylistDisplayName)
                                .font(.system(size: 17, weight: .bold))
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .help("Playlists and Options")

                    if !viewModel.playlist.isEmpty {
                        Text(summary).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                SidebarIconButton(systemImage: "plus", help: "Add Files\u{2026}", action: onOpenFile)
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 10)
            .confirmationDialog("Clear the playlist?", isPresented: $showingClearConfirmation, titleVisibility: .visible) {
                Button("Clear Playlist", role: .destructive) {
                    viewModel.clearPlaylist()
                }
            } message: {
                Text("This removes every item from the playlist and stops playback. It doesn't delete the actual files.")
            }

            if !viewModel.playlist.isEmpty {
                SidebarSearchField(prompt: "Filter", text: $searchText)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }

            if viewModel.playlist.isEmpty {
                SidebarPlaceholder(systemImage: "play.rectangle.on.rectangle", message: "Drop videos or music here to start a playlist.") {
                    Button("Add Files\u{2026}", action: onOpenFile)
                }
            } else if filteredPlaylist.isEmpty {
                SidebarPlaceholder(systemImage: "magnifyingglass", message: "No matches for \u{201C}\(searchText)\u{201D}") {}
            } else {
                // `selection:` is what makes single-click actually do something (select,
                // with the usual Cmd-click-to-toggle / Shift-click-to-extend-range), and
                // it's also what makes multi-item drag reordering work for free — dragging
                // any selected row moves the whole selected block together. Reordering is
                // disabled while filtered, since drag offsets are only meaningful against
                // the filtered list's own indices, not the underlying playlist's.
                let positions = viewModel.resumePositions()
                ScrollViewReader { proxy in
                List(selection: $selection) {
                    ForEach(filteredPlaylist) { item in
                        PlaylistRow(
                            item: item,
                            isCurrent: item.id == viewModel.currentItemID,
                            isPlaying: viewModel.isPlaying && item.id == viewModel.currentItemID,
                            resumePosition: positions[item.url.absoluteString],
                            clock: viewModel.clock,
                            thumbnail: viewModel.playlistThumbnail(for:)
                        )
                        .tag(item.id)
                        .moveDisabled(!searchText.isEmpty)
                    }
                    .onMove { source, destination in
                        viewModel.moveItems(fromOffsets: source, toOffset: destination)
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .contextMenu(forSelectionType: MediaItem.ID.self) { selectedIDs in
                    if selectedIDs.count > 1 {
                        Button("Remove \(selectedIDs.count) Items", role: .destructive) {
                            viewModel.removeItems(selectedIDs)
                            selection.subtract(selectedIDs)
                        }
                    } else if let id = selectedIDs.first, let item = viewModel.playlist.first(where: { $0.id == id }) {
                        Button("Play") {
                            viewModel.play(item: item)
                            showingHomeScreen = false
                        }
                        if item.url.isFileURL, ShelfClient.shared.isConfigured {
                            Button("Send to Library") { DownloadManager.current?.sendToLibrary([item.url], title: item.title) }
                        }
                        Button("Remove", role: .destructive) {
                            viewModel.removeItems(selectedIDs)
                            selection.subtract(selectedIDs)
                        }
                    }
                } primaryAction: { selectedIDs in
                    // Look up by id against the full playlist, not filteredPlaylist — the
                    // selection can include a row that's no longer visible if it stayed
                    // selected across a filter change.
                    guard let id = selectedIDs.first, let item = viewModel.playlist.first(where: { $0.id == id }) else { return }
                    viewModel.play(item: item)
                    showingHomeScreen = false
                }
                .onDeleteCommand(perform: removeSelected)
                .onAppear {
                    if let id = viewModel.currentItemID { proxy.scrollTo(id, anchor: .center) }
                }
                .onChange(of: viewModel.currentItemID) { _, id in
                    // Keeps up when the next item starts by itself in a long playlist.
                    if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
                }
                }

                if !selection.isEmpty { selectionBar }
            }
        }
        .animation(.easeOut(duration: 0.15), value: selection.isEmpty)
        .task(id: viewModel.playlist.count) { await viewModel.findMissingDurations() }
        .sheet(isPresented: $showingSaveAsSheet) {
            SavePlaylistNameView { name in
                viewModel.saveCurrentPlaylist(as: name)
            }
        }
        .sheet(isPresented: $showingRenameSheet) {
            if let activeID = viewModel.activeSavedPlaylistID,
               let active = viewModel.savedPlaylists.first(where: { $0.id == activeID }) {
                SavePlaylistNameView(title: "Rename Playlist", initialName: active.name, confirmTitle: "Rename") { newName in
                    viewModel.renameSavedPlaylist(id: activeID, to: newName)
                }
            }
        }
    }

    /// Only there while something's selected, instead of a trash button that's always there.
    private var selectionBar: some View {
        HStack {
            Text("\(selection.count) selected").font(.system(size: 12)).foregroundStyle(.secondary)
            Spacer()
            Button("Remove", role: .destructive, action: removeSelected)
            Button("Deselect") { selection.removeAll() }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func removeSelected() {
        viewModel.removeItems(selection)
        selection.removeAll()
    }

    /// Just the currently-visible (filtered) rows, leaving any selection outside the filter
    /// untouched.
    private func toggleSelectAll() {
        if isAllSelected {
            selection.subtract(filteredPlaylist.map(\.id))
        } else {
            selection.formUnion(filteredPlaylist.map(\.id))
        }
    }

    /// "7 items · 42 min", leaving out the time until every length is known.
    private var summary: String {
        let items = viewModel.playlist
        let count = "\(items.count) item\(items.count == 1 ? "" : "s")"
        let lengths = items.compactMap(\.duration)
        guard lengths.count == items.count else { return count }
        let time = Duration.seconds(lengths.reduce(0, +)).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated, maximumUnitCount: 2))
        return "\(count) \u{00B7} \(time)"
    }

    private var isAllSelected: Bool {
        !filteredPlaylist.isEmpty && filteredPlaylist.allSatisfy { selection.contains($0.id) }
    }

    private var filteredPlaylist: [MediaItem] {
        guard !searchText.isEmpty else { return viewModel.playlist }
        return viewModel.playlist.filter { $0.title.localizedCaseInsensitiveContains(searchText) }
    }

    private func exportPlaylist() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "m3u8")].compactMap { $0 }
        panel.nameFieldStringValue = "\(viewModel.activePlaylistDisplayName).m3u8"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            viewModel.exportPlaylist(to: url)
        }
    }

    private func importPlaylist() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = ["m3u8", "m3u"].compactMap { UTType(filenameExtension: $0) }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            viewModel.importPlaylist(from: url)
        }
    }
}

private struct PlaylistRow: View {
    let item: MediaItem
    let isCurrent: Bool
    let isPlaying: Bool
    let resumePosition: Double?
    let clock: PlaybackClock
    let thumbnail: (MediaItem) async -> CGImage?

    @State private var image: CGImage?

    var body: some View {
        SidebarMediaRow(
            title: item.title, detail: detail, isVideo: item.isVideo, duration: item.duration,
            watched: item.duration.flatMap { length in length > 0 ? resumePosition.map { $0 / length } : nil },
            isCurrent: isCurrent, isPlaying: isPlaying, clock: isCurrent ? clock : nil,
            image: image.map { Image(decorative: $0, scale: 1) }
        )
        .task(id: item.id) { image = await thumbnail(item) }
    }

    private var detail: String? {
        if isCurrent { return isPlaying ? "Now playing" : "Paused" }
        return resumePosition.map { "Resume at \(TimeFormatter.string(from: $0))" }
    }
}
