import SwiftUI

/// Finds subtitles online for whatever's playing. The file's name (and, for films and TV, a
/// fingerprint of the file) says what to look for: OpenSubtitles for films and TV, and
/// YouTube's own subtitles for a video that was downloaded from there.
struct SubtitleFinderView: View {
    @ObservedObject var viewModel: PlayerViewModel
    @Environment(\.dismiss) private var dismiss

    @AppStorage(AppSettingsKeys.subtitleSearchLanguage) private var language = AppSettingsDefaults.subtitleSearchLanguage
    @State private var query = ""
    @State private var youTubeID: String?
    @State private var films = Source<OpenSubtitlesClient.Result>()
    @State private var site = Source<RemoteMediaInfo.Subtitle>()
    @State private var searchTask: Task<Void, Never>?
    /// The row being downloaded.
    @State private var downloading: String?
    @State private var error: String?
    @State private var hash: String?

    /// One place results come from, and how looking there went.
    private struct Source<Item> {
        var items: [Item] = []
        var isLoading = false
        var error: String?
        var hasSearched = false
    }

    /// Downloaded subtitles, ready to show.
    private struct Found {
        let text: String
        let name: String
        let language: String?
        var note: String?
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Find Subtitles").font(.headline)
                HStack {
                    TextField("Title", text: $query, prompt: Text("The Matrix 1999, or Breaking Bad S02E05"))
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(search)
                    SubtitleLanguagePicker(selection: $language)
                        .labelsHidden()
                        .frame(width: 130)
                    Button("Search", action: search).disabled(trimmedQuery.isEmpty)
                }
            }
            .padding(20)

            Divider()
            List {
                if youTubeID != nil { siteSection }
                filmSection
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            Divider()

            HStack {
                if let error {
                    Text(error).font(.callout).foregroundStyle(.red).lineLimit(3)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
        }
        .frame(width: 560, height: 480)
        .onAppear(perform: start)
        .onChange(of: language) { search() }
        .onDisappear { searchTask?.cancel() }
    }

    // MARK: Results

    private var siteSection: some View {
        Section("From YouTube") {
            state(of: site, empty: "This video has no \(SubtitleLanguage.name(language)) subtitles on YouTube.")
            ForEach(site.items) { subtitle in
                row(id: subtitle.id, title: subtitle.name,
                    detail: !subtitle.isAutomatic ? "Uploaded with the video"
                        : subtitle.isOriginalLanguage ? "Auto-generated, in the language spoken" : "Auto-translated",
                    isExact: !subtitle.isAutomatic) {
                    let text = try await YTDLP.subtitleText(subtitle, from: youTubeURL)
                    return Found(text: text, name: "\(subtitle.name) (YouTube)",
                                 language: subtitle.code.split(separator: "-").first.map(String.init))
                }
            }
        }
    }

    private var filmSection: some View {
        Section {
            if OpenSubtitlesClient.isConfigured {
                state(of: films, empty: "Nothing found. Try a shorter title, or another language.")
            } else {
                Text("This copy of Media Player was built without an OpenSubtitles key, so it can\u{2019}t search films and TV.")
                    .foregroundStyle(.secondary)
            }
            ForEach(films.items) { result in
                row(id: "film:\(result.id)", title: result.release,
                    detail: Self.detail(of: result),
                    isExact: result.matchesFile) {
                    let download = try await OpenSubtitlesClient().download(result)
                    return Found(text: download.text, name: "\(SubtitleLanguage.name(result.language)) (OpenSubtitles \(result.id))",
                                 language: result.language,
                                 note: download.remaining.map { "You have \($0) OpenSubtitles download\($0 == 1 ? "" : "s") left today." })
                }
            }
        } header: {
            // Their terms ask for this credit, worded and linked this way, wherever
            // subtitles are picked.
            HStack(spacing: 4) {
                Text("Films and TV")
                Spacer()
                if OpenSubtitlesClient.isConfigured {
                    Text("Subtitles provided by").fontWeight(.regular)
                    Link("OpenSubtitles.com", destination: OpenSubtitlesClient.siteURL).fontWeight(.regular)
                }
            }
        }
    }

    private static func detail(of result: OpenSubtitlesClient.Result) -> String {
        var parts = [result.title, "\(result.downloads.formatted()) downloads"]
        if result.isHearingImpaired { parts.append("for hard of hearing") }
        if result.isMachineTranslated { parts.append("machine translated") }
        return parts.filter { !$0.isEmpty }.joined(separator: " \u{00B7} ")
    }

    @ViewBuilder
    private func state<Item>(of source: Source<Item>, empty: String) -> some View {
        if source.isLoading {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Searching\u{2026}").foregroundStyle(.secondary)
            }
        } else if let error = source.error {
            Text(error).foregroundStyle(.red)
        } else if source.items.isEmpty, source.hasSearched {
            Text(empty).foregroundStyle(.secondary)
        }
    }

    private func row(id: String, title: String, detail: String, isExact: Bool, get: @escaping () async throws -> Found) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).lineLimit(1).truncationMode(.middle).help(title)
                HStack(spacing: 6) {
                    if isExact {
                        Label("Made for this video", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                    }
                    Text(detail).foregroundStyle(.secondary).lineLimit(1)
                }
                .font(.caption)
            }
            Spacer(minLength: 8)
            if downloading == id {
                ProgressView().controlSize(.small)
            } else {
                Button("Use") { download(id: id, get: get) }.disabled(downloading != nil)
            }
        }
        .padding(.vertical, 2)
    }

    private func download(id: String, get: @escaping () async throws -> Found) {
        let item = viewModel.currentItemID
        downloading = id
        error = nil
        Task {
            defer { downloading = nil }
            do {
                let found = try await get()
                // The next playlist item can start while this downloads; the subtitles are
                // for the one the search was about.
                if viewModel.currentItemID == item {
                    try viewModel.addFoundSubtitles(found.text, named: found.name, language: found.language, note: found.note)
                }
                dismiss()
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    // MARK: Searching

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var youTubeURL: String { "https://www.youtube.com/watch?v=\(youTubeID ?? "")" }

    private func start() {
        guard let item = viewModel.currentItem else { return dismiss() }
        let guess = MediaGuess(fileName: item.title)
        youTubeID = guess.youTubeID
        query = [guess.title, guess.year.map(String.init),
                 guess.season.flatMap { season in guess.episode.map { String(format: "S%02dE%02d", season, $0) } }]
            .compactMap(\.self).joined(separator: " ")
        search()
    }

    private func search() {
        guard !trimmedQuery.isEmpty else { return }
        searchTask?.cancel()
        error = nil
        // Read like a file name, so "Show S02E05" or "Film 1999" work when typed.
        let guess = MediaGuess(fileName: trimmedQuery)
        let language = language
        searchTask = Task {
            async let site: Void = searchSite(language: language)
            async let films: Void = searchFilms(guess, language: language)
            _ = await (site, films)
        }
    }

    private func searchFilms(_ guess: MediaGuess, language: String) async {
        guard OpenSubtitlesClient.isConfigured else { return }
        films = Source(isLoading: true)
        // A YouTube download isn't a film release, so there'd be no exact match to find.
        if hash == nil, youTubeID == nil, let url = viewModel.playbackURL { hash = await MovieHash.of(url) }
        do {
            let items = try await OpenSubtitlesClient().search(guess, hash: hash, languages: [language])
            guard !Task.isCancelled else { return }
            films = Source(items: items, hasSearched: true)
        } catch {
            guard !Task.isCancelled else { return }
            films = Source(error: error.localizedDescription, hasSearched: true)
        }
    }

    private func searchSite(language: String) async {
        guard youTubeID != nil else { return }
        site = Source(isLoading: true)
        do {
            guard case .video(let info) = try await YTDLP.fetchInfo(for: youTubeURL), !Task.isCancelled else { return }
            // What's spoken is worth offering in any language, since it can be translated
            // on this Mac afterwards.
            let items = info.subtitles.filter { SubtitleLanguage.matches($0.code, language) }
                + info.automaticCaptions.filter(\.isOriginalLanguage)
                + info.automaticCaptions.filter { !$0.isOriginalLanguage && $0.code.lowercased() == language }
                + info.subtitles.filter { !SubtitleLanguage.matches($0.code, language) }
            site = Source(items: items, hasSearched: true)
        } catch {
            guard !Task.isCancelled else { return }
            site = Source(error: error.localizedDescription, hasSearched: true)
        }
    }
}
