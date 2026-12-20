import SwiftUI

/// Everything said in the current video, from its subtitles: search it, and click a line to
/// jump there. The line being spoken is highlighted as it plays.
struct TranscriptSidebarView: View {
    @ObservedObject var viewModel: PlayerViewModel
    @StateObject private var transcript = Transcript()
    @State private var searchText = ""
    /// The line at the playback position, by its place in `transcript.lines`. Updated from
    /// the playback clock only when it changes, so the list isn't rebuilt on every tick.
    @State private var currentLine: Int?
    @FocusState private var isSearchFocused: Bool

    private struct Subject: Equatable {
        let item: MediaItem.ID?
        let files: [URL]
        let isReady: Bool
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        if transcript.sources.count > 1 {
                            Menu {
                                ForEach(transcript.sources) { source in
                                    Button { transcript.select(source.id) } label: {
                                        if source.id == transcript.selected { Label(source.name, systemImage: "checkmark") } else { Text(source.name) }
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
                            .help("Switch Subtitles")
                        } else {
                            title
                        }
                        Text(summary).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    SidebarIconButton(systemImage: "sparkle.magnifyingglass", help: "Find Subtitles Online\u{2026}") {
                        NotificationCenter.default.post(name: .findSubtitles, object: nil)
                    }
                    .disabled(viewModel.currentItem == nil)
                }
                .padding(.horizontal, 2)
                SidebarSearchField(prompt: "Search what was said", text: $searchText, focus: $isSearchFocused)
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 6)
            content
        }
        // Streams get their address a moment after the item changes, hence isLoading.
        .task(id: Subject(item: viewModel.currentItemID, files: viewModel.loadedSubtitles, isReady: !viewModel.isLoading)) {
            guard !viewModel.isLoading else { return }
            currentLine = nil
            await transcript.load(media: viewModel.currentItem == nil ? nil : viewModel.playbackURL, files: viewModel.loadedSubtitles)
        }
        // The clock doesn't tick while paused, so a list that loads then finds its place here.
        .onChange(of: transcript.linesVersion) { currentLine = transcript.line(at: viewModel.clock.currentTime) }
        .onReceive(viewModel.clock.$currentTime) { time in
            let line = transcript.line(at: time)
            if line != currentLine { currentLine = line }
        }
        .onReceive(NotificationCenter.default.publisher(for: .searchSubtitles)) { _ in isSearchFocused = true }
    }

    private var title: some View {
        Text(transcript.sources.first { $0.id == transcript.selected }?.name ?? "Subtitles")
            .font(.system(size: 17, weight: .bold)).lineLimit(1)
    }

    private var summary: String {
        if transcript.lines.isEmpty { return "What\u{2019}s said, as text" }
        guard !trimmedSearch.isEmpty else { return transcript.lines.count == 1 ? "1 line" : "\(transcript.lines.count) lines" }
        let count = transcript.matches(for: trimmedSearch).count
        return count == 0 ? "No matches" : "\(count) match\(count == 1 ? "" : "es")"
    }

    private var trimmedSearch: String { searchText.trimmingCharacters(in: .whitespaces) }

    @ViewBuilder
    private var content: some View {
        let matches = transcript.matches(for: trimmedSearch)
        switch transcript.state {
        case .loading:
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            placeholder(message)
        case .ready where transcript.lines.isEmpty:
            placeholder(viewModel.currentItem == nil ? "Play something to see its subtitles here." : "No subtitles with text to search.")
        case .ready:
            ScrollViewReader { proxy in
                List(matches, id: \.self) { index in
                    line(index)
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .onAppear {
                    if let currentLine, trimmedSearch.isEmpty { proxy.scrollTo(currentLine, anchor: .center) }
                }
                // Follows along while reading, but leaves search results where they are.
                .onChange(of: currentLine) { _, line in
                    guard let line, trimmedSearch.isEmpty else { return }
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(line, anchor: .center) }
                }
            }
        }
    }

    private func line(_ index: Int) -> some View {
        let cue = transcript.lines[index]
        return Button {
            viewModel.seek(to: Double(cue.start) / 1000)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(TimeFormatter.string(from: Double(cue.start / 1000)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(index == currentLine ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                Text(Self.highlighted(cue.text, matching: trimmedSearch))
                    .font(.system(size: 13, weight: index == currentLine ? .semibold : .regular))
                    .foregroundStyle(index == currentLine ? AnyShapeStyle(.primary) : AnyShapeStyle(.primary.opacity(0.72)))
                    .lineLimit(nil) // a sidebar list limits its rows to one line
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.accentColor.opacity(index == currentLine ? 0.18 : 0), in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets())
        .id(index)
    }

    static func highlighted(_ text: String, matching search: String) -> AttributedString {
        var result = AttributedString(text)
        guard !search.isEmpty else { return result }
        var start = result.startIndex
        while let range = result[start...].range(of: search, options: [.caseInsensitive, .diacriticInsensitive]) {
            result[range].backgroundColor = .yellow.opacity(0.35)
            start = range.upperBound
        }
        return result
    }

    private func placeholder(_ text: String) -> some View {
        SidebarPlaceholder(systemImage: "captions.bubble", message: text) {
            if viewModel.currentItem != nil {
                Button("Find Subtitles Online\u{2026}") {
                    NotificationCenter.default.post(name: .findSubtitles, object: nil)
                }
            }
        }
    }
}

/// The lines of the current video's subtitles, read whole from a subtitle file or a track
/// inside the video. (The engines only ever report the line on screen.)
@MainActor
final class Transcript: ObservableObject {
    struct Source: Identifiable, Hashable {
        enum Kind: Hashable {
            case file(URL)
            case track(FFmpeg.SubtitleStream, in: URL)
        }
        let id: String
        let name: String
        let kind: Kind
    }

    struct Line {
        let start: Int
        let text: String
    }

    enum State: Equatable {
        case loading, ready
        case failed(String)
    }

    @Published private(set) var sources: [Source] = []
    @Published private(set) var selected: String?
    @Published private(set) var lines: [Line] = [] {
        didSet { linesVersion += 1 }
    }
    /// Changes whenever `lines` does, for views to watch without comparing every line.
    private(set) var linesVersion = 0
    @Published private(set) var state: State = .ready
    private var media: URL?
    private var tracks: [Source] = []
    private var readTask: Task<Void, Never>?

    func load(media: URL?, files: [URL]) async {
        if media != self.media {
            readTask?.cancel()
            (self.media, tracks, sources, selected, lines) = (media, [], [], nil, [])
            // Reading a track out of a stream means downloading the entire film, so only
            // local files' own tracks are offered.
            if let media, media.isFileURL, FFmpeg.isInstalled {
                state = .loading
                let streams = (try? await FFmpeg.textSubtitleStreams(in: media)) ?? []
                guard !Task.isCancelled, media == self.media else { return }
                tracks = streams.map { stream in
                    let language = stream.language.flatMap { Locale.current.localizedString(forLanguageCode: $0) }
                    let name = [language, stream.title].compactMap(\.self).joined(separator: ", ")
                    return Source(id: "track:\(stream.index)", name: name.isEmpty ? "Track \(stream.index + 1)" : name, kind: .track(stream, in: media))
                }
            }
        }
        let fileSources = files.reversed().map { Source(id: "file:\($0.absoluteString)", name: Self.name(of: $0), kind: .file($0)) }
        let isNewFile = fileSources.first.map { new in !sources.contains { $0.id == new.id } } ?? false
        sources = fileSources + tracks
        if isNewFile || !sources.contains(where: { $0.id == selected }) {
            select(sources.first?.id)
        } else if state == .loading, readTask == nil {
            state = .ready
        }
    }

    func select(_ id: String?) {
        readTask?.cancel()
        readTask = nil
        selected = id
        lines = []
        guard let source = sources.first(where: { $0.id == id }) else {
            state = .ready
            return
        }
        state = .loading
        readTask = Task {
            do {
                let cues = try await Self.read(source)
                guard !Task.isCancelled else { return }
                lines = cues
                state = .ready
            } catch {
                guard !Task.isCancelled else { return }
                state = .failed("Couldn\u{2019}t read those subtitles: \(error.localizedDescription)")
            }
        }
    }

    nonisolated private static func read(_ source: Source) async throws -> [Line] {
        let text: String
        switch source.kind {
        case .file(let url):
            let data = url.isFileURL ? try Data(contentsOf: url) : try await URLSession.shared.data(from: url).0
            guard let decoded = SubtitleCue.decode(data) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
            text = decoded
        case .track(let stream, let media):
            text = try await FFmpeg.subtitleText(of: stream, in: media)
        }
        return SubtitleCue.parse(RollUpCaptions.fixed(text) ?? text).map { Line(start: $0.start, text: $0.plainText) }
    }

    private static func name(of url: URL) -> String {
        url.isFileURL && url.path.hasPrefix(FileManager.default.temporaryDirectory.path)
            ? "Loaded file" // a fixed copy, named by fingerprint; see RollUpCaptions
            : url.deletingPathExtension().lastPathComponent
    }

    /// The last line that has started by `time`, or nil before the first.
    func line(at time: Double) -> Int? {
        let milliseconds = Int(time * 1000)
        var (low, high) = (0, lines.count)
        while low < high {
            let middle = (low + high) / 2
            if lines[middle].start <= milliseconds { low = middle + 1 } else { high = middle }
        }
        return low == 0 ? nil : low - 1
    }

    /// The places in `lines` whose text contains `search`; all of them for an empty one.
    func matches(for search: String) -> [Int] {
        guard !search.isEmpty else { return Array(lines.indices) }
        return lines.indices.filter {
            lines[$0].text.range(of: search, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }
}
