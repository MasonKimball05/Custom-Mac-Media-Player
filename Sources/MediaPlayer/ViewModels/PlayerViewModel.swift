import AppKit
import AVFoundation
import Combine
import MediaPlayer
import SwiftUI
import UniformTypeIdentifiers

/// The playback state that changes ~10 times a second — split out of PlayerViewModel so
/// those ticks only redraw views that actually display a clock. Published on the view
/// model itself, every tick re-rendered everything observing it: the whole window, the
/// app's menu-bar commands, and every open menu's ancestors, which made open menus
/// (captions, playback speed) visibly flicker for as long as something was playing.
@MainActor
final class PlaybackClock: ObservableObject {
    @Published fileprivate(set) var currentTime: Double = 0
    @Published fileprivate(set) var bufferedFraction: Double = 0
}

/// Drives playback and exposes everything the custom UI needs as published state.
/// This is the single source of truth views bind to — internally it delegates to
/// whichever PlaybackEngine the current item needs (AVFoundation for everything it can
/// open natively, mpv for MKV/AVI/etc.) and republishes that engine's state, so the
/// view layer never has to know or care which engine is actually running.
@MainActor
final class PlayerViewModel: NSObject, ObservableObject, PlaybackEngineDelegate {

    // MARK: Published UI state

    @Published private(set) var playlist: [MediaItem] = []
    @Published private(set) var currentItemID: MediaItem.ID?

    /// The library of named, user-saved playlists you can switch to — separate from
    /// `playlist` above, which is just "whatever's in the queue right now" and
    /// auto-restores every launch on its own regardless of whether it's saved anywhere.
    @Published private(set) var savedPlaylists: [SavedPlaylist] = []
    @Published private(set) var activeSavedPlaylistID: UUID?

    /// File ▸ Open Recent, most-recently-opened first, capped at 10.
    @Published private(set) var recentFiles: [RecentFile] = []

    @Published private(set) var isPlaying = false
    @Published private(set) var duration: Double = 0
    @Published private(set) var isLoading = false

    /// Observe this (not the view model) for anything that needs to redraw as time
    /// passes — see PlaybackClock. The two properties below just forward to it, so
    /// reading the current time from anywhere else is unchanged.
    let clock = PlaybackClock()

    /// The current subtitle line and its translation — see SubtitleTranslationState.
    let subtitleTranslation = SubtitleTranslationState()

    private(set) var currentTime: Double {
        get { clock.currentTime }
        set { clock.currentTime = newValue }
    }

    private(set) var bufferedFraction: Double {
        get { clock.bufferedFraction }
        set { clock.bufferedFraction = newValue }
    }

    /// Republished only when playback crosses into a different chapter, so the chapter
    /// checkmark in the captions menu stays current without the menu watching the clock.
    @Published private(set) var currentChapterID: Chapter.ID?
    private var chapters: [Chapter] = []
    @Published private(set) var isVideoTrackPresent = true

    /// Whether it's a video, for other apps: nil until that's known. `isVideoTrackPresent`
    /// assumes a video until the file loads, and counts a song's cover as one.
    var currentItemIsVideo: Bool? {
        guard let item = currentItem else { return nil }
        if MediaFormat.isVideo(item.url) == false { return false }
        return hasLoadedCurrentItem ? isVideoTrackPresent : nil
    }
    private var hasLoadedCurrentItem = false

    @Published private(set) var tags = MediaTags()

    /// What other apps can see and do.
    private var scripting: ScriptingCommands?
    @Published private(set) var activeEngineKind: PlaybackEngineKind = .avFoundation
    @Published var errorMessage: String?

    @Published var volume: Float = AppSettingsDefaults.volume {
        didSet {
            activeEngine.setVolume(volume, muted: isMuted)
            UserDefaults.standard.set(volume, forKey: AppSettingsKeys.lastVolume)
        }
    }
    @Published var isMuted = false {
        didSet {
            activeEngine.setVolume(volume, muted: isMuted)
            UserDefaults.standard.set(isMuted, forKey: AppSettingsKeys.lastMuted)
        }
    }
    @Published var playbackRate: Float = 1.0 {
        didSet {
            if isPlaying { activeEngine.setRate(playbackRate) }
        }
    }

    // MARK: Video adjustments (mpv-style -100...100, 0 = no change)

    @Published var videoBrightness: Double = AppSettingsDefaults.videoAdjustment {
        didSet {
            applyVideoAdjustments()
            UserDefaults.standard.set(videoBrightness, forKey: AppSettingsKeys.videoBrightness)
        }
    }
    @Published var videoContrast: Double = AppSettingsDefaults.videoAdjustment {
        didSet {
            applyVideoAdjustments()
            UserDefaults.standard.set(videoContrast, forKey: AppSettingsKeys.videoContrast)
        }
    }
    @Published var videoSaturation: Double = AppSettingsDefaults.videoAdjustment {
        didSet {
            applyVideoAdjustments()
            UserDefaults.standard.set(videoSaturation, forKey: AppSettingsKeys.videoSaturation)
        }
    }
    @Published var videoGamma: Double = AppSettingsDefaults.videoAdjustment {
        didSet {
            applyVideoAdjustments()
            UserDefaults.standard.set(videoGamma, forKey: AppSettingsKeys.videoGamma)
        }
    }

    // MARK: Subtitle appearance (only meaningful when currentEngineCapabilities.subtitleAppearance)

    @Published var subtitleFontName: String = AppSettingsDefaults.subtitleFontName {
        didSet {
            applySubtitleAppearance()
            UserDefaults.standard.set(subtitleFontName, forKey: AppSettingsKeys.subtitleFontName)
        }
    }
    @Published var subtitleTextColorHex: String = AppSettingsDefaults.subtitleTextColorHex {
        didSet {
            applySubtitleAppearance()
            UserDefaults.standard.set(subtitleTextColorHex, forKey: AppSettingsKeys.subtitleTextColorHex)
        }
    }
    @Published var subtitleBackgroundColorHex: String = AppSettingsDefaults.subtitleBackgroundColorHex {
        didSet {
            applySubtitleAppearance()
            UserDefaults.standard.set(subtitleBackgroundColorHex, forKey: AppSettingsKeys.subtitleBackgroundColorHex)
        }
    }
    @Published var subtitleBackgroundOpacity: Double = AppSettingsDefaults.subtitleBackgroundOpacity {
        didSet {
            applySubtitleAppearance()
            UserDefaults.standard.set(subtitleBackgroundOpacity, forKey: AppSettingsKeys.subtitleBackgroundOpacity)
        }
    }
    /// Overrides mpv's charset auto-detection for the loaded subtitle file — empty means
    /// "auto." Fixes a legacy-encoded (non-UTF-8) file the auto-detector guessed wrong on.
    @Published var subtitleCodepage: String = AppSettingsDefaults.subtitleCodepage {
        didSet {
            applySubtitleAppearance()
            UserDefaults.standard.set(subtitleCodepage, forKey: AppSettingsKeys.subtitleCodepage)
        }
    }

    // MARK: Subtitle translation

    /// While on, the engine stops drawing subtitles and the player's overlay draws each
    /// line translated into `subtitleTranslationTarget` instead.
    @Published var translateSubtitles: Bool = AppSettingsDefaults.translateSubtitles {
        didSet {
            applySubtitleRenderingMode()
            UserDefaults.standard.set(translateSubtitles, forKey: AppSettingsKeys.translateSubtitles)
        }
    }
    @Published var subtitleTranslationTarget: String = AppSettingsDefaults.subtitleTranslationTarget {
        didSet {
            subtitleTranslation.clearCache()
            UserDefaults.standard.set(subtitleTranslationTarget, forKey: AppSettingsKeys.subtitleTranslationTarget)
        }
    }

    @Published var repeatMode: RepeatMode = .off
    @Published var isShuffled = false {
        didSet { regenerateShuffleOrder() }
    }

    /// True while the user is actively dragging the scrubber — pauses time-label churn
    /// from the engine's periodic updates so the thumb doesn't fight the drag.
    @Published var isScrubbing = false

    var currentItem: MediaItem? {
        playlist.first { $0.id == currentItemID }
    }

    /// True when the current item is playing through mpv rather than AVFoundation —
    /// the view layer uses this to pick which video-rendering surface to show.
    var usesMPVEngine: Bool { activeEngineKind == .mpv }

    /// What the currently active engine can actually do — the UI uses this to show/hide
    /// controls (external subtitles, delay/scale) instead of offering a silent no-op.
    var currentEngineCapabilities: EngineCapabilities { activeEngine.capabilities }

    // MARK: Engines

    /// Exposed for VideoLayerView, which needs the underlying AVPlayer to build its AVPlayerLayer.
    var player: AVPlayer { avEngine.player }
    private let avEngine = AVFoundationEngine()

    /// Created lazily so apps that never open an MKV/AVI/etc. never pay mpv's startup cost.
    /// Exposed for MPVVideoView, which needs it to create/drive its render context.
    private(set) lazy var mpvEngine: MPVEngine = {
        let engine = MPVEngine()
        engine.delegate = self
        return engine
    }()

    private var activeEngine: PlaybackEngine {
        activeEngineKind == .mpv ? mpvEngine : avEngine
    }

    private var lastSessionSaveDate = Date.distantPast

    /// URLs currently holding an active security-scoped bookmark grant — tracked so we
    /// start access at most once per URL (a file can appear in the current queue, a saved
    /// playlist, and Open Recent all at once) and can release it once nothing needs it live.
    private var securityScopedURLs = Set<URL>()

    override init() {
        super.init()
        avEngine.delegate = self

        let defaults = UserDefaults.standard
        if defaults.object(forKey: AppSettingsKeys.lastVolume) != nil {
            volume = defaults.float(forKey: AppSettingsKeys.lastVolume)
        }
        isMuted = defaults.bool(forKey: AppSettingsKeys.lastMuted)

        if defaults.object(forKey: AppSettingsKeys.videoBrightness) != nil {
            videoBrightness = defaults.double(forKey: AppSettingsKeys.videoBrightness)
        }
        if defaults.object(forKey: AppSettingsKeys.videoContrast) != nil {
            videoContrast = defaults.double(forKey: AppSettingsKeys.videoContrast)
        }
        if defaults.object(forKey: AppSettingsKeys.videoSaturation) != nil {
            videoSaturation = defaults.double(forKey: AppSettingsKeys.videoSaturation)
        }
        if defaults.object(forKey: AppSettingsKeys.videoGamma) != nil {
            videoGamma = defaults.double(forKey: AppSettingsKeys.videoGamma)
        }
        if let storedFontName = defaults.string(forKey: AppSettingsKeys.subtitleFontName) {
            subtitleFontName = storedFontName
        }
        if let storedTextColor = defaults.string(forKey: AppSettingsKeys.subtitleTextColorHex) {
            subtitleTextColorHex = storedTextColor
        }
        if let storedBackgroundColor = defaults.string(forKey: AppSettingsKeys.subtitleBackgroundColorHex) {
            subtitleBackgroundColorHex = storedBackgroundColor
        }
        if defaults.object(forKey: AppSettingsKeys.subtitleBackgroundOpacity) != nil {
            subtitleBackgroundOpacity = defaults.double(forKey: AppSettingsKeys.subtitleBackgroundOpacity)
        }
        if let storedCodepage = defaults.string(forKey: AppSettingsKeys.subtitleCodepage) {
            subtitleCodepage = storedCodepage
        }
        translateSubtitles = defaults.bool(forKey: AppSettingsKeys.translateSubtitles)
        if let storedTarget = defaults.string(forKey: AppSettingsKeys.subtitleTranslationTarget) {
            subtitleTranslationTarget = storedTarget
        }

        loadSavedPlaylistsLibrary()
        loadRecentFiles()
        restoreSession()
        setUpNowPlayingCommands()
        scripting = ScriptingCommands(player: self)

        // Best-effort final save on normal quit, on top of the throttled periodic save
        // in engineDidUpdateTime — catches whatever's happened in the last few seconds
        // before Cmd+Q. Won't fire on a crash/force-quit, same as any app's autosave.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // queue: .main guarantees this runs on the main thread, but the compiler
            // can't see that through NotificationCenter's nonisolated closure type —
            // assumeIsolated tells it what's already true instead of hopping to a
            // Task, which could get cut off by process exit before it runs.
            MainActor.assumeIsolated {
                self?.rememberPosition()
                self?.persistSession()
            }
        }
    }

    // MARK: Playlist management

    /// Adding files always starts playing the first newly-added item immediately —
    /// like every other media player. The rest queue up right after it in the
    /// playlist, reachable via Next Track / the sidebar, rather than playing silently
    /// in the background or (worse) never playing until you dig into the sidebar.
    ///
    /// A file that's already in the playlist isn't added again: it plays from its existing
    /// entry, the same as Open Recent.
    func addFiles(_ urls: [URL]) {
        var seen = Set(playlist.map(\.fileIdentity))
        let fileURLs = urls.filter(\.isFileURL)
        let newItems = fileURLs
            .filter { seen.insert($0.standardizedFileURL.path).inserted }
            .map { MediaItem(url: $0) }
        guard let firstURL = fileURLs.first else { return }

        playlist.append(contentsOf: newItems)
        if let first = playlist.first(where: { $0.fileIdentity == firstURL.standardizedFileURL.path }) {
            play(item: first)
        }
        regenerateShuffleOrder()
        persistSession()
        newItems.forEach(recordRecentFile)
    }

    /// How many playlist entries are extra copies of a file that's already in it.
    var duplicateCount: Int {
        playlist.count - Set(playlist.map(\.fileIdentity)).count
    }

    /// Keeps one entry per file: the one that's playing, if it's a copy, otherwise the
    /// first. Copies piled up when the app used to open a hidden window per Finder launch,
    /// each of which added the file again.
    func removeDuplicates() {
        var kept: [String: MediaItem.ID] = [:]
        if let currentItem {
            kept[currentItem.fileIdentity] = currentItem.id
        }
        for item in playlist where kept[item.fileIdentity] == nil {
            kept[item.fileIdentity] = item.id
        }
        let keptIDs = Set(kept.values)
        removeItems(Set(playlist.map(\.id)).subtracting(keptIDs))
    }

    /// Adds files to the end of the queue without interrupting whatever is playing (only
    /// starts playback when nothing is loaded). For files that show up in the background,
    /// like a finished download.
    func enqueueFiles(_ urls: [URL]) {
        let newItems = urls
            .filter { url in url.isFileURL && !playlist.contains { $0.fileIdentity == url.standardizedFileURL.path } }
            .map { MediaItem(url: $0) }
        guard let first = newItems.first else { return }

        playlist.append(contentsOf: newItems)
        if currentItem == nil {
            play(item: first)
        }
        regenerateShuffleOrder()
        persistSession()
        newItems.forEach(recordRecentFile)
    }

    /// Plays a local file, reusing its queue entry if it's already in the playlist.
    func playFile(_ url: URL) {
        addFiles([url])
    }

    /// Adds and immediately plays a direct stream URL (http/https/rtsp/etc.) rather than
    /// a local file — VLC's "Open Network Stream". Requires the network client
    /// entitlement, since this app is otherwise sandboxed to user-selected local files.
    func playNetworkStream(urlString: String) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme != nil else {
            errorMessage = "That doesn't look like a valid URL."
            return
        }
        let item = MediaItem(url: url)
        playlist.append(item)
        play(item: item)
        regenerateShuffleOrder()
        persistSession()
        recordRecentFile(item)
    }

    /// Plays a library file, reusing its playlist entry if it's already queued.
    func playLibraryFile(_ file: ShelfFile) {
        guard let url = ShelfClient.itemURL(for: file) else { return }
        if let existing = playlist.first(where: { $0.fileIdentity == url.absoluteString }) {
            play(item: existing)
            return
        }
        var item = MediaItem(url: url)
        item.isVideo = file.isVideo
        playlist.append(item)
        play(item: item)
        regenerateShuffleOrder()
        persistSession()
        recordRecentFile(item)
    }

    /// Plays a library item handed over as a shelf:// link (from Hop, say), reusing its
    /// playlist entry if it's already queued. Anything that isn't a well-formed shelf
    /// link (an ID of 24 hex characters plus a name) is ignored.
    func playLibraryItem(at url: URL) {
        guard let id = ShelfClient.fileID(of: url), id.count == 24, id.allSatisfy(\.isHexDigit),
              !url.lastPathComponent.isEmpty, url.lastPathComponent != "/" else { return }
        if let existing = playlist.first(where: { $0.fileIdentity == url.absoluteString }) {
            play(item: existing)
            return
        }
        var item = MediaItem(url: url)
        item.isVideo = MediaFormat.isVideo(url) ?? true
        playlist.append(item)
        play(item: item)
        regenerateShuffleOrder()
        persistSession()
        recordRecentFile(item)
    }

    /// Adds library files to the end of the queue without playing them.
    func enqueueLibraryFiles(_ files: [ShelfFile]) {
        let existing = Set(playlist.map(\.fileIdentity))
        for file in files {
            guard let url = ShelfClient.itemURL(for: file), !existing.contains(url.absoluteString) else { continue }
            var item = MediaItem(url: url)
            item.isVideo = file.isVideo
            playlist.append(item)
        }
        regenerateShuffleOrder()
        persistSession()
    }

    func removeItem(_ item: MediaItem) {
        removeItems([item.id])
    }

    func removeItems(_ ids: Set<MediaItem.ID>) {
        guard !ids.isEmpty else { return }
        rememberPosition()
        let removedURLs = playlist.filter { ids.contains($0.id) }.map(\.url)
        playlist.removeAll { ids.contains($0.id) }
        shuffleOrder.removeAll { ids.contains($0) }
        if let currentItemID, ids.contains(currentItemID) {
            resetPlaybackState()
        }
        persistSession()
        releaseSecurityScopedAccessIfUnused(removedURLs)
    }

    func moveItems(fromOffsets source: IndexSet, toOffset destination: Int) {
        playlist.move(fromOffsets: source, toOffset: destination)
        persistSession()
    }

    func clearPlaylist() {
        rememberPosition()
        let removedURLs = playlist.map(\.url)
        playlist.removeAll()
        shuffleOrder.removeAll()
        resetPlaybackState()
        persistSession()
        releaseSecurityScopedAccessIfUnused(removedURLs)
    }

    /// Stops the active engine and clears "what's playing" state — shared by every path
    /// that empties or replaces the current queue, so they can't drift out of sync with
    /// each other (one of them missing the Now Playing refresh, say) the way they used to.
    private func resetPlaybackState() {
        activeEngine.stop()
        currentItemID = nil
        tags = MediaTags()
        hasEnded = false
        isPlaying = false
        currentTime = 0
        duration = 0
        chapters = []
        currentChapterID = nil
        loadedSubtitles = []
        hasSavedSubtitles = false
        subtitleTranslation.reset()
        updateNowPlayingInfo()
    }

    /// `resumeAt: nil` (the default for every caller except session restore, which already
    /// knows exactly where it left off) looks up a remembered per-file position instead —
    /// see "Per-file resume position" below. Pass `0` explicitly to force starting over.
    func play(item: MediaItem, resumeAt: Double? = nil, autoPlay: Bool = true) {
        // Already loaded — e.g. clicking the currently-playing item again in the sidebar,
        // or its own Continue Watching card while it's the current item. Reloading would
        // restart it from the last periodically-saved resume position, which lags real
        // playback by up to the save throttle's few seconds — that reads as a second copy
        // that jumped backward, not as "still playing the one you already had going."
        if item.id == currentItemID, resumeAt == nil {
            if autoPlay, !isPlaying { togglePlayPause() }
            return
        }

        // Last word on the item being left, before currentItemID moves on.
        rememberPosition()

        let startPosition = resumeAt ?? storedResumePosition(for: item.url)
        errorMessage = nil
        isLoading = true
        currentItemID = item.id
        currentTime = startPosition
        duration = 0
        bufferedFraction = 0
        // Assume video until the engine says otherwise: mpv's video view has to be visible
        // and draw once before mpv will load the file (see "Load sequencing" in MPVEngine),
        // and the previous file being audio-only would otherwise leave it hidden.
        isVideoTrackPresent = true
        hasLoadedCurrentItem = false
        hasEnded = false
        didSeekToStart = false
        tags = MediaTags()
        loopPointA = nil
        loopPointB = nil
        chapters = []
        currentChapterID = nil
        loadedSubtitles = []
        hasSavedSubtitles = false
        subtitleTranslation.reset()

        // Library items (shelf://) need a fresh signed stream link first; see ShelfClient.
        if ShelfClient.isShelfURL(item.url) {
            isPlaying = false
            Task { @MainActor [weak self] in
                do {
                    let link = try await ShelfClient.shared.link(forItemURL: item.url)
                    // The user may have picked something else while this was loading.
                    guard let self, self.currentItemID == item.id else { return }
                    guard let streamURL = URL(string: link.url) else { throw ShelfError.badResponse }
                    var subtitles: [URL] = []
                    for subtitle in (link.subtitles ?? []).compactMap({ URL(string: $0.url) }) {
                        subtitles.append(await RollUpCaptions.playableURL(forRemote: subtitle))
                    }
                    guard self.currentItemID == item.id else { return }
                    // The desktop's saved position is shared by every Mac, so it beats
                    // this Mac's own unless the caller asked for a specific spot.
                    let start = resumeAt == nil ? (link.position ?? startPosition) : startPosition
                    self.currentTime = start
                    self.startEngine(item: item, playURL: streamURL, startPosition: start,
                                     autoPlay: autoPlay, subtitles: subtitles)
                } catch {
                    guard let self, self.currentItemID == item.id else { return }
                    self.isLoading = false
                    self.isPlaying = false
                    self.errorMessage = error.localizedDescription
                }
            }
            persistSession()
            updateNowPlayingInfo()
            return
        }

        startEngine(item: item, playURL: item.url, startPosition: startPosition, autoPlay: autoPlay)
    }

    /// The URL the engine is actually playing: the file itself, or a library item's
    /// signed stream link (which differs from `item.url`, the stable shelf:// form).
    private(set) var playbackURL: URL?

    /// Loads `playURL` into the right engine and starts it. `subtitles` are files that go
    /// with it (a library item's own); ones found online for it before are added to them.
    /// Only the mpv engine can show subtitle files, so having any decides the engine.
    private func startEngine(item: MediaItem, playURL: URL, startPosition: Double, autoPlay: Bool, subtitles: [URL] = []) {
        playbackURL = playURL
        let saved = SavedSubtitles.files(for: item)
        loadedSubtitles = subtitles + saved
        hasSavedSubtitles = !saved.isEmpty
        let requiredEngineKind = loadedSubtitles.isEmpty ? MediaFormat.requiredEngine(for: playURL) : .mpv
        if requiredEngineKind != activeEngineKind {
            activeEngine.stop()
        }
        activeEngineKind = requiredEngineKind

        activeEngine.load(url: playURL)
        activeEngine.setVolume(volume, muted: isMuted)
        activeEngine.setRate(playbackRate)
        // Re-synced on every play(), not just when they change — switching from an
        // AVFoundation- to an mpv-backed item (or back) lands on a different engine
        // instance, and that instance has never heard these values before.
        applyVideoAdjustments()
        applySubtitleAppearance()
        applySubtitleRenderingMode()
        if startPosition > 0 { activeEngine.seek(to: startPosition) }
        loadedSubtitles.forEach { mpvEngine.addExternalSubtitle(url: $0) }
        if autoPlay {
            activeEngine.play()
        } else {
            activeEngine.pause()
        }
        isPlaying = autoPlay
        persistSession()
        updateNowPlayingInfo()
    }

    var hasNext: Bool {
        item(after: currentItemID) != nil || (repeatMode == .all && currentItemID != nil)
    }

    /// Does nothing at the end of the playlist, unless it repeats.
    func playNext() {
        if let next = item(after: currentItemID) {
            play(item: next)
        } else if repeatMode == .all, let first = orderedPlaylist.first {
            if first.id == currentItemID {
                // The only one there is, which play(item:) would leave as it is.
                restartCurrentItem()
            } else {
                play(item: first)
            }
        }
    }

    private func restartCurrentItem() {
        seek(to: 0)
        activeEngine.play()
        isPlaying = true
        updateNowPlayingInfo()
    }

    func playPrevious() {
        guard currentItemID != nil else { return }
        // Restart current track if we're more than 3s in, like most players, or if there's
        // nothing before it.
        if currentTime <= 3, let previous = item(before: currentItemID) {
            play(item: previous)
        } else {
            seek(to: 0)
        }
    }

    // MARK: Shuffle

    /// Playback order honoring shuffle — the sidebar's displayed order never changes,
    /// only Next/Previous/repeat-all navigation follows this.
    private var orderedPlaylist: [MediaItem] {
        guard isShuffled else { return playlist }
        return shuffleOrder.compactMap { id in playlist.first { $0.id == id } }
    }

    private var shuffleOrder: [MediaItem.ID] = []

    private func regenerateShuffleOrder() {
        guard isShuffled else { shuffleOrder = []; return }
        var ids = playlist.map(\.id)
        ids.shuffle()
        // Keep whatever's currently playing first, so toggling shuffle on mid-playback
        // doesn't immediately yank you somewhere else.
        if let currentItemID, let idx = ids.firstIndex(of: currentItemID) {
            ids.swapAt(0, idx)
        }
        shuffleOrder = ids
    }

    private func item(after id: MediaItem.ID?) -> MediaItem? {
        let order = orderedPlaylist
        guard let id, let idx = order.firstIndex(where: { $0.id == id }) else { return nil }
        let nextIndex = idx + 1
        return order.indices.contains(nextIndex) ? order[nextIndex] : nil
    }

    private func item(before id: MediaItem.ID?) -> MediaItem? {
        let order = orderedPlaylist
        guard let id, let idx = order.firstIndex(where: { $0.id == id }) else { return nil }
        let previousIndex = idx - 1
        return order.indices.contains(previousIndex) ? order[previousIndex] : nil
    }

    // MARK: Transport controls

    /// It played to the end and stopped there, so playing means from the start.
    private var hasEnded = false

    func togglePlayPause() {
        if hasEnded {
            restartCurrentItem()
            return
        }
        if isPlaying {
            activeEngine.pause()
            rememberPosition()
        } else {
            activeEngine.setRate(playbackRate)
            activeEngine.play()
        }
        isPlaying.toggle()
        updateNowPlayingInfo()
    }

    /// Not while a file is loading, or in a live stream, which have no length to move within.
    var canSeek: Bool { duration > 0 }

    func seek(to seconds: Double) {
        let clamped = max(0, min(seconds, duration))
        activeEngine.seek(to: clamped)
        currentTime = clamped
        hasEnded = false
        didSeekToStart = clamped <= 5
        updateNowPlayingInfo()
        scripting?.playerDidSeek()
    }

    func skip(by seconds: Double) {
        seek(to: currentTime + seconds)
    }

    // MARK: A–B loop

    @Published private(set) var loopPointA: Double?
    @Published private(set) var loopPointB: Double?

    var isLoopActive: Bool { loopPointA != nil && loopPointB != nil }

    /// Marks the loop start at the current position. Clears B if it's no longer after
    /// the new A, same as scrubbing past your own loop-out point would invalidate it.
    func setLoopPointA() {
        loopPointA = currentTime
        if let b = loopPointB, b <= currentTime {
            loopPointB = nil
        }
    }

    /// Marks the loop end and activates looping — needs an A already set and after it,
    /// otherwise there's nothing sensible to loop.
    func setLoopPointB() {
        guard let a = loopPointA, currentTime > a else { return }
        loopPointB = currentTime
    }

    func clearLoop() {
        loopPointA = nil
        loopPointB = nil
    }

    // MARK: PlaybackEngineDelegate

    func engineDidUpdateTime(_ seconds: Double) {
        guard !isScrubbing else { return }

        if let a = loopPointA, let b = loopPointB, seconds >= b {
            seek(to: a)
            return
        }

        currentTime = seconds
        updateCurrentChapter()

        // Throttled: this fires ~10x/sec, but "where you were" only needs second-ish
        // granularity, and writing to UserDefaults (or resyncing Control Center) that
        // often would be wasteful — Control Center interpolates elapsed time on its own
        // between updates anyway, based on the rate we last gave it.
        let now = Date()
        if now.timeIntervalSince(lastSessionSaveDate) > 5 {
            lastSessionSaveDate = now
            persistSession()
            recordFileResumePosition()
            reportLibraryProgress()
            updateNowPlayingInfo()
        }
    }

    func engineDidUpdateDuration(_ seconds: Double) {
        duration = seconds
        if let idx = playlist.firstIndex(where: { $0.id == currentItemID }) {
            playlist[idx].duration = seconds
            rememberDuration(seconds, of: playlist[idx])
        }
        updateNowPlayingInfo()
    }

    func engineDidUpdateBufferedFraction(_ fraction: Double) {
        bufferedFraction = fraction
    }

    func engineDidUpdateSubtitleText(_ text: String?) {
        subtitleTranslation.update(sourceText: text)
    }

    /// Track selection and chapters live in the engine, so views that show them (the CC
    /// button, the settings menu) are told to re-read them.
    func engineDidUpdateTracks() {
        objectWillChange.send()
    }

    func engineDidBecomeReady(hasVideoTrack: Bool) {
        isLoading = false
        isVideoTrackPresent = hasVideoTrack
        hasLoadedCurrentItem = true
        // Local files: once the engine reports ready, treat scrubbing as fully available.
        // AVFoundation will immediately refine this via loadedTimeRanges if it's more precise.
        bufferedFraction = 1
        chapters = activeEngine.availableChapters().sorted { $0.startTime < $1.startTime }
        updateCurrentChapter()
        Task { [engine = activeEngine, id = currentItemID] in
            let found = await engine.tags()
            guard id == currentItemID else { return }
            tags = found
            updateNowPlayingInfo()
        }
    }

    /// Assigns only on an actual change — this runs on every time tick, and publishing
    /// the same value each time would bring back exactly the redraw storm PlaybackClock
    /// exists to avoid.
    private func updateCurrentChapter() {
        let id = chapters.last { $0.startTime <= currentTime }?.id
        if id != currentChapterID {
            currentChapterID = id
        }
    }

    func engineDidReachEndOfMedia() {
        // Watched to the end: the desktop forgets the position, like this Mac does.
        reportLibraryProgress(force: true, position: duration)
        // The last time an engine reports falls a little short.
        currentTime = duration
        recordFileResumePosition()
        if repeatMode == .one {
            restartCurrentItem()
            return
        }
        let autoAdvance = UserDefaults.standard.object(forKey: AppSettingsKeys.autoAdvancePlaylist) as? Bool
            ?? AppSettingsDefaults.autoAdvancePlaylist
        if autoAdvance, hasNext {
            playNext() // handles repeatMode == .all wraparound itself
        } else {
            isPlaying = false
            hasEnded = true
            updateNowPlayingInfo()
        }
    }

    func engineDidFail(message: String) {
        isLoading = false
        isPlaying = false
        errorMessage = message
        updateNowPlayingInfo()
    }

    // MARK: Tracks & subtitles

    func availableAudioTracks() -> [MediaTrack] {
        activeEngine.availableAudioTracks()
    }

    func availableSubtitleTracks() -> [MediaTrack] {
        activeEngine.availableSubtitleTracks()
    }

    func availableChapters() -> [Chapter] {
        activeEngine.availableChapters()
    }

    /// Track selection lives in the engine, not in any published property here, so the
    /// captions menu has to be told explicitly to re-read it — otherwise its checkmark
    /// stays on the old track until something unrelated happens to trigger a redraw.
    func selectAudioTrack(id: String?) {
        activeEngine.selectAudioTrack(id: id)
        objectWillChange.send()
    }

    /// Subtitles on (the first track) or off — the C key and the controls bar's CC button.
    func toggleSubtitles() {
        let tracks = availableSubtitleTracks()
        if tracks.contains(where: \.isSelected) {
            selectSubtitleTrack(id: nil)
        } else if let first = tracks.first {
            selectSubtitleTrack(id: first.id)
        }
    }

    func selectSubtitleTrack(id: String?) {
        UserDefaults.standard.set(id != nil, forKey: AppSettingsKeys.subtitlesOn)
        activeEngine.selectSubtitleTrack(id: id)
        // AVFoundation's legible output just stops calling back when its track is turned off
        // or switched, rather than reporting "no line" — without this, the last translated
        // line would stay on screen after choosing Off.
        subtitleTranslation.update(sourceText: nil)
        objectWillChange.send()
    }

    func setSubtitleDelay(_ seconds: Double) {
        activeEngine.setSubtitleDelay(seconds)
    }

    func setSubtitleScale(_ scale: Double) {
        activeEngine.setSubtitleScale(scale)
    }

    func resetVideoAdjustments() {
        videoBrightness = 0
        videoContrast = 0
        videoSaturation = 0
        videoGamma = 0
    }

    private func applyVideoAdjustments() {
        activeEngine.setVideoAdjustments(
            brightness: videoBrightness, contrast: videoContrast, saturation: videoSaturation, gamma: videoGamma
        )
    }

    /// Whether the player's overlay draws subtitles instead of the engine: always while
    /// translating, and for an engine that can't move its own subtitles above the controls
    /// bar (AVFoundation). Otherwise the engine draws them, which keeps styled subtitles intact.
    var drawsSubtitlesInApp: Bool {
        translateSubtitles || !currentEngineCapabilities.repositionableSubtitles
    }

    private func applySubtitleRenderingMode() {
        activeEngine.setNativeSubtitleRenderingEnabled(!drawsSubtitlesInApp)
        activeEngine.setSubtitleBottomInset(subtitleBottomInset)
    }

    /// Fraction of the video's height the controls bar currently covers (0 while hidden),
    /// kept so it can be reapplied whenever playback moves to a different engine.
    private var subtitleBottomInset: Double = 0

    func setSubtitleBottomInset(_ fraction: Double) {
        guard fraction != subtitleBottomInset else { return }
        subtitleBottomInset = fraction
        activeEngine.setSubtitleBottomInset(fraction)
    }

    private func applySubtitleAppearance() {
        activeEngine.setSubtitleAppearance(
            fontName: subtitleFontName, textColorHex: subtitleTextColorHex,
            backgroundColorHex: subtitleBackgroundColorHex, backgroundOpacity: subtitleBackgroundOpacity,
            codepage: subtitleCodepage
        )
    }

    /// AVFoundation has no real way to composite an external .srt onto an arbitrary
    /// asset, so loading one force-switches the current item onto the mpv engine
    /// (which handles it natively) at the same playback position.
    func loadExternalSubtitle(url: URL) {
        guard let item = currentItem else { return }
        if activeEngineKind != .mpv {
            let resumeTime = currentTime
            let wasPlaying = isPlaying
            activeEngine.stop()
            activeEngineKind = .mpv
            errorMessage = nil
            isLoading = true
            duration = 0
            bufferedFraction = 0
            isVideoTrackPresent = true
            mpvEngine.load(url: playbackURL ?? item.url)
            mpvEngine.setVolume(volume, muted: isMuted)
            mpvEngine.setRate(playbackRate)
            applySubtitleRenderingMode()
            mpvEngine.seek(to: resumeTime)
            currentTime = resumeTime
            if wasPlaying { mpvEngine.play() } else { mpvEngine.pause() }
            isPlaying = wasPlaying
        }
        let playable = url.isFileURL ? RollUpCaptions.playableURL(for: url) : url
        mpvEngine.addExternalSubtitle(url: playable)
        loadedSubtitles.append(playable)
    }

    /// Subtitle files loaded for the current item, latest last. Tracks inside the media file
    /// aren't included.
    @Published private(set) var loadedSubtitles: [URL] = []

    /// Subtitles the user just added to a video, waiting to hear whether to keep them.
    struct NewSubtitles: Identifiable, Equatable {
        let item: MediaItem
        let file: URL
        /// Two-letter code, when known.
        let language: String?
        /// Something the source had to say, like how many downloads are left today.
        var note: String?
        var id: URL { file }
    }

    @Published var newSubtitles: NewSubtitles?

    /// Shows subtitles found online for the current item, then offers to keep them.
    func addFoundSubtitles(_ text: String, named name: String, language: String?, note: String? = nil) throws {
        guard let item = currentItem else { return }
        let file = try SavedSubtitles.write(text, named: name, to: URL.temporaryDirectory.appending(path: "Subtitles/Found"))
        loadExternalSubtitle(url: file)
        newSubtitles = NewSubtitles(item: item, file: file, language: language, note: note)
    }

    /// Shows a subtitle file the user picked, then offers to keep it.
    func addSubtitleFile(_ url: URL) {
        guard let item = currentItem else { return }
        loadExternalSubtitle(url: url)
        guard let file = loadedSubtitles.last else { return }
        // "Film.el.srt" says its language; "Film.srt" doesn't.
        let suffix = url.deletingPathExtension().pathExtension.lowercased()
        newSubtitles = NewSubtitles(item: item, file: file, language: SubtitleLanguage.codes.contains(suffix) ? suffix : nil)
    }

    /// Whether the current item has subtitles that load whenever it plays here.
    @Published private(set) var hasSavedSubtitles = false

    func keepSubtitles(_ subtitles: NewSubtitles) throws {
        let saved = try SavedSubtitles.keep(subtitles.file, for: subtitles.item)
        replaceLoadedSubtitle(subtitles.file, with: saved)
        if currentItemID == subtitles.item.id { hasSavedSubtitles = true }
    }

    /// They stay on screen for now, since the engine has already read them.
    func forgetSubtitles(_ subtitles: NewSubtitles) {
        SavedSubtitles.remove(subtitles.file, for: subtitles.item)
        if currentItemID == subtitles.item.id { hasSavedSubtitles = !SavedSubtitles.files(for: subtitles.item).isEmpty }
    }

    /// The video file now has these subtitles in it, so a separate copy would show up twice.
    func didEmbedSubtitles(_ subtitles: NewSubtitles) {
        UserDefaults.standard.set(true, forKey: AppSettingsKeys.subtitlesOn)
        forgetSubtitles(subtitles)
        // It's a new file at the same place: access saved for the old one has to be renewed.
        persistSession()
        if recentFiles.contains(where: { fileIdentity(of: $0) == subtitles.item.fileIdentity }) {
            recordRecentFile(subtitles.item)
        }
    }

    private func replaceLoadedSubtitle(_ old: URL, with new: URL) {
        guard let index = loadedSubtitles.firstIndex(of: old) else { return }
        loadedSubtitles[index] = new
    }

    /// Asks again about the latest subtitles added to the current item.
    func reviewSubtitles() {
        guard let item = currentItem, let file = loadedSubtitles.last else { return }
        newSubtitles = NewSubtitles(item: item, file: file, language: nil)
    }

    /// Forgets everything kept for the current item. The video keeps playing, with
    /// subtitles off.
    func removeSavedSubtitles() {
        guard let item = currentItem else { return }
        let saved = Set(SavedSubtitles.files(for: item).map(\.standardizedFileURL))
        SavedSubtitles.removeAll(for: item)
        loadedSubtitles.removeAll { saved.contains($0.standardizedFileURL) }
        hasSavedSubtitles = false
        selectSubtitleTrack(id: nil)
    }

    // MARK: Frame step, snapshot, info

    func stepFrame(forward: Bool) {
        guard currentItem != nil else { return }
        if isPlaying {
            activeEngine.pause()
            isPlaying = false
        }
        activeEngine.stepFrame(forward: forward)
    }

    func saveSnapshot(to url: URL) async {
        do {
            try await activeEngine.saveSnapshot(to: url)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func fetchMediaInfo() async -> MediaInfo? {
        guard currentItem != nil else { return nil }
        return await activeEngine.mediaInfo()
    }

    func generateThumbnail(at seconds: Double) async -> CGImage? {
        await activeEngine.generateThumbnail(at: seconds)
    }

    // MARK: Per-file resume position

    /// Separate from session persistence above: that remembers one position for whatever's
    /// currently queued, this remembers one per *file*, keyed by URL, so reopening any
    /// previously-watched file (Open Recent, drag-drop, a different saved playlist) picks
    /// up where you left off even if it's not part of "the current queue" anymore.
    func resumePositions() -> [String: Double] { loadFileResumePositions() }

    private func loadFileResumePositions() -> [String: Double] {
        guard let data = UserDefaults.standard.data(forKey: AppSettingsKeys.perFileResumePositions),
              let decoded = try? JSONDecoder().decode([String: Double].self, from: data) else { return [:] }
        return decoded
    }

    private func storedResumePosition(for url: URL) -> Double {
        loadFileResumePositions()[url.absoluteString] ?? 0
    }

    private func recordFileResumePosition() {
        // Without a length, there's no telling whether it's nearly over.
        guard let item = currentItem, duration > 0 else { return }
        var positions = loadFileResumePositions()
        // Within the last few seconds of the file: treat it as finished and forget the
        // position, same as "continue watching" rows drop something you've actually seen.
        // Barely started: not worth remembering either, and going back to the start means
        // forgetting. Without that seek it isn't a choice: a file reads 0 for a moment while
        // it's on its way to where it left off.
        if duration - currentTime < 5 {
            positions.removeValue(forKey: item.url.absoluteString)
        } else if currentTime > 5 {
            positions[item.url.absoluteString] = currentTime
        } else if didSeekToStart {
            positions.removeValue(forKey: item.url.absoluteString)
        } else {
            return
        }
        guard let data = try? JSONEncoder().encode(positions) else { return }
        UserDefaults.standard.set(data, forKey: AppSettingsKeys.perFileResumePositions)
    }

    private var didSeekToStart = false

    /// Saves exactly where this is, before pausing, moving on, or quitting. While it plays,
    /// that only happens every few seconds.
    private func rememberPosition() {
        recordFileResumePosition()
        reportLibraryProgress(force: true)
    }

    private var lastLibraryProgressReport = Date.distantPast

    /// Library items also save their position on the desktop, so they resume there on
    /// any Mac (see shelf's /api/progress). Throttled to every 10 seconds during playback;
    /// `force` sends right away (pause, switching items, the end of the file). It's
    /// fire-and-forget: if the desktop is off, this Mac's own position still covers it.
    private func reportLibraryProgress(force: Bool = false, position: Double? = nil) {
        guard let item = currentItem, let id = ShelfClient.fileID(of: item.url), duration > 0 else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastLibraryProgressReport) >= 10 else { return }
        lastLibraryProgressReport = now
        let at = position ?? currentTime, length = duration
        Task.detached {
            try? await ShelfClient.shared.saveProgress(id: id, position: at, duration: length)
        }
    }

    /// The raw material for the home screen's "Continue Watching" row: recently-opened
    /// files (so we have a title without re-resolving a bookmark) that still have a
    /// remembered position. Deliberately cross-referenced against `recentFiles` rather
    /// than exposing the position store directly — a file only ever opened by loading a
    /// saved playlist (not through addFiles/openRecentFile) won't have a recent-files
    /// entry to hang a title/thumbnail on, so it's left out rather than shown with no
    /// usable label.
    func continueWatchingEntries() -> [(file: RecentFile, position: Double)] {
        let positions = loadFileResumePositions()
        return recentFiles.compactMap { recent in
            // Whatever's actually loaded right now reports its live position rather than
            // the last throttled save, which lags real playback by up to a few seconds —
            // with Home open over something still playing underneath, a stale row that
            // only updates in visible jumps reads as broken. Same "barely started" /
            // "basically finished" cutoffs recordFileResumePosition uses for the store,
            // so the live row appears and disappears at the same points a saved one would.
            if isCurrentItem(recent) {
                let isNearEnd = duration > 0 && duration - currentTime < 5
                guard currentTime > 5, !isNearEnd else { return nil }
                return (recent, currentTime)
            }
            guard let position = positions[recent.urlString], position > 0 else { return nil }
            return (recent, position)
        }
    }

    /// Matched by URL rather than `MediaItem.id` — a RecentFile resolves to a brand-new
    /// MediaItem with a fresh id every time, so ids never line up with what's in the queue.
    private func isCurrentItem(_ recent: RecentFile) -> Bool {
        currentItem?.fileIdentity == fileIdentity(of: recent)
    }

    /// The same identity MediaItem.fileIdentity gives, so a recent file matches its queue
    /// entry however either URL was spelled.
    private func fileIdentity(of recent: RecentFile) -> String? {
        URL(string: recent.urlString).map { $0.isFileURL ? $0.standardizedFileURL.path : $0.absoluteString }
    }

    /// Drops just the remembered position for one file — pulls it out of Continue
    /// Watching without touching Open Recent or the file itself; reopening it later just
    /// starts over from the beginning. `objectWillChange` is sent explicitly because
    /// `continueWatchingEntries()` reads UserDefaults directly rather than through a
    /// `@Published` property, so nothing would otherwise tell an already-visible home
    /// screen to refresh.
    func removeFromContinueWatching(_ file: RecentFile) {
        var positions = loadFileResumePositions()
        positions.removeValue(forKey: file.urlString)
        guard let data = try? JSONEncoder().encode(positions) else { return }
        objectWillChange.send()
        UserDefaults.standard.set(data, forKey: AppSettingsKeys.perFileResumePositions)
    }

    /// A Continue Watching card's cover image: the frame at the exact position you left
    /// off, generated independently of whatever's actually loaded right now (the card's
    /// file usually isn't the current item). Resolves its own bookmark and builds a
    /// one-off AVAssetImageGenerator rather than going through `activeEngine`, since the
    /// active engine only knows about the currently-playing item. Same AVFoundation-only
    /// limitation as the live scrubber-hover preview: mpv-only formats (MKV/AVI/etc.)
    /// return nil, and the card just falls back to its placeholder icon.
    func generateHomeScreenThumbnail(for file: RecentFile, at seconds: Double) async -> CGImage? {
        guard let item = resolveEntry(file.entry) else { return nil }
        let image = await Self.frame(of: item.url, at: seconds, maxWidth: 320)
        // Resolving started access to the file; keep it only if the file is queued.
        releaseSecurityScopedAccessIfUnused([item.url])
        return image
    }

    /// Sidebar thumbnails, generated once per file and remembered for the session. Files
    /// with no frame to show (audio, or one that can't be read right now) aren't tried
    /// again for a couple of minutes, so scrolling past them doesn't retry every time,
    /// while a failure that was only temporary still gets another chance.
    private var playlistThumbnails: [String: CGImage] = [:]
    private var thumbnailFailures: [String: Date] = [:]
    private let thumbnailRetryInterval: TimeInterval = 120

    func playlistThumbnail(for item: MediaItem) async -> CGImage? {
        guard item.url.isFileURL else { return nil }
        if let failed = thumbnailFailures[item.fileIdentity], Date().timeIntervalSince(failed) < thumbnailRetryInterval {
            return nil
        }
        if let cached = playlistThumbnails[item.fileIdentity] { return cached }
        if let image = await Self.still(of: item, maxWidth: 120) {
            playlistThumbnails[item.fileIdentity] = image
            thumbnailFailures[item.fileIdentity] = nil
        } else {
            thumbnailFailures[item.fileIdentity] = Date()
        }
        return playlistThumbnails[item.fileIdentity]
    }

    /// A frame that stands for the whole video.
    private static func still(of item: MediaItem, maxWidth: CGFloat) async -> CGImage? {
        // A tenth of the way in skips the black frame most videos open on.
        let seconds = item.duration.map { min($0 * 0.1, 30) } ?? 5
        if let image = await frame(of: item.url, at: seconds, maxWidth: maxWidth) { return image }
        // Shorter than the guess, when the duration isn't known yet.
        return seconds > 0 ? await frame(of: item.url, at: 0, maxWidth: maxWidth) : nil
    }

    /// The picture other apps show for what's playing: a song's artwork, or a still. Once
    /// found, it's kept while it's the current item. If not, the next time looks again, since a
    /// library's may only have been slow to arrive.
    func picture(of item: MediaItem) async -> Data? {
        if let picture, picture.item == item.id { return await picture.data.value }
        let data = Task { await Self.findPicture(of: item) }
        picture = (item.id, data)
        let found = await data.value
        if found == nil, picture?.item == item.id { picture = nil }
        return found
    }
    private var picture: (item: MediaItem.ID, data: Task<Data?, Never>)?

    private static func findPicture(of item: MediaItem) async -> Data? {
        if let id = ShelfClient.fileID(of: item.url) {
            return await ShelfThumbnails.shared.image(for: id)?.cgImage(forProposedRect: nil, context: nil, hints: nil)?.jpeg(maxSide: 320)
        }
        guard item.url.isFileURL else { return nil }
        guard MediaFormat.isVideo(item.url) == false else { return await still(of: item, maxWidth: 320)?.jpeg(maxSide: 320) }
        let metadata = (try? await AVURLAsset(url: item.url).load(.commonMetadata)) ?? []
        for artwork in AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierArtwork) {
            if let data = try? await artwork.load(.dataValue), let image = NSBitmapImageRep(data: data)?.cgImage {
                return image.jpeg(maxSide: 320)
            }
        }
        // mpv reads artwork in formats AVFoundation doesn't (Opus, say), as a video of one frame.
        return await MPVThumbnailer.shared.thumbnail(for: item.url, at: 0, maxWidth: 320, isPreview: false)?.jpeg(maxSide: 320)
    }

    /// Fills in the length of every local file that hasn't been played yet (playing one
    /// reports it). Added to the playlist a batch at a time, since each change redraws it.
    func findMissingDurations() async {
        var found: [MediaItem.ID: Double] = [:]
        func apply() {
            for index in playlist.indices where playlist[index].duration == nil {
                playlist[index].duration = found[playlist[index].id]
            }
            found = [:]
        }
        for item in playlist where item.duration == nil && item.url.isFileURL {
            guard !Task.isCancelled else { return }
            let length: Double? = if MediaFormat.requiredEngine(for: item.url) == .mpv {
                await MPVThumbnailer.shared.duration(of: item.url)
            } else {
                try? await AVURLAsset(url: item.url).load(.duration).seconds
            }
            if let length, length.isFinite, length > 0 { found[item.id] = length }
            if found.count == 20 { apply() }
        }
        if !found.isEmpty { apply() }
    }

    /// A still frame from a local file, from whichever engine can read it.
    private static func frame(of url: URL, at seconds: Double, maxWidth: CGFloat) async -> CGImage? {
        if MediaFormat.requiredEngine(for: url) == .mpv {
            return await MPVThumbnailer.shared.thumbnail(for: url, at: seconds, maxWidth: Int(maxWidth), isPreview: false)
        }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxWidth, height: maxWidth)
        let tolerance = CMTime(seconds: 1, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        return try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
    }

    // MARK: Session persistence

    /// Saves the playlist (as security-scoped bookmarks, since a plain path/URL from a
    /// past launch isn't actually accessible again in a sandboxed app) plus which item
    /// was playing and how far into it. Cheap enough to call after every playlist edit
    /// and on a throttle during playback — this is UserDefaults, not disk I/O of the media itself.
    private func persistSession() {
        let entries = playlist.compactMap(makeEntry(for:))
        let currentIndex = playlist.firstIndex { $0.id == currentItemID }
        let session = PersistedSession(
            entries: entries, currentIndex: currentIndex, currentTime: hasEnded ? 0 : currentTime,
            activeSavedPlaylistID: activeSavedPlaylistID
        )
        guard let data = try? JSONEncoder().encode(session) else { return }
        UserDefaults.standard.set(data, forKey: AppSettingsKeys.persistedSession)
    }

    /// Called once at launch. Resolves each saved bookmark (silently dropping any whose
    /// file has since moved/been deleted — the rest still restore fine) and, if there
    /// was something playing, loads it paused at the saved position rather than
    /// surprising you with sound on launch.
    private func restoreSession() {
        guard let data = UserDefaults.standard.data(forKey: AppSettingsKeys.persistedSession),
              let session = try? JSONDecoder().decode(PersistedSession.self, from: data) else { return }

        var restoredItems: [MediaItem] = []
        var resolvedCurrentIndex: Int?

        for (originalIndex, entry) in session.entries.enumerated() {
            guard let item = resolveEntry(entry) else { continue }
            restoredItems.append(item)
            if originalIndex == session.currentIndex {
                resolvedCurrentIndex = restoredItems.count - 1
            }
        }

        guard !restoredItems.isEmpty else { return }
        playlist = restoredItems
        regenerateShuffleOrder()
        activeSavedPlaylistID = session.activeSavedPlaylistID

        if let resolvedCurrentIndex, restoredItems.indices.contains(resolvedCurrentIndex) {
            play(item: restoredItems[resolvedCurrentIndex], resumeAt: session.currentTime, autoPlay: false)
        }
    }

    /// Builds a portable-ish entry for one playlist item: a security-scoped bookmark for
    /// local files (the only thing that survives a relaunch under App Sandbox), or just
    /// the URL string for network streams (which don't need sandbox access at all).
    private func makeEntry(for item: MediaItem) -> PersistedPlaylistEntry? {
        if item.url.isFileURL {
            guard let bookmark = try? item.url.bookmarkData(
                options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil
            ) else { return nil }
            return PersistedPlaylistEntry(bookmarkData: bookmark, remoteURLString: nil)
        } else {
            return PersistedPlaylistEntry(bookmarkData: nil, remoteURLString: item.url.absoluteString)
        }
    }

    /// The inverse of `makeEntry(for:)` — resolves a bookmark (starting security-scoped
    /// access) or parses a stored URL string back into a playable MediaItem.
    private func resolveEntry(_ entry: PersistedPlaylistEntry) -> MediaItem? {
        if let bookmarkData = entry.bookmarkData {
            var isStale = false
            guard let url = try? URL(
                resolvingBookmarkData: bookmarkData, options: .withSecurityScope,
                relativeTo: nil, bookmarkDataIsStale: &isStale
            ) else { return nil }
            if !securityScopedURLs.contains(url) {
                guard url.startAccessingSecurityScopedResource() else { return nil }
                securityScopedURLs.insert(url)
            }
            return MediaItem(url: url)
        } else if let remoteURLString = entry.remoteURLString, let url = URL(string: remoteURLString) {
            return MediaItem(url: url)
        }
        return nil
    }

    /// Releases security-scoped access for any of `urls` that isn't (or is no longer,
    /// after whatever mutation the caller just made) referenced by the live queue — the
    /// only place a resolved URL's access needs to stay open. Safe to call with URLs that
    /// were never scoped (network streams) or are still in use elsewhere; both are skipped.
    private func releaseSecurityScopedAccessIfUnused(_ urls: [URL]) {
        for url in urls {
            guard securityScopedURLs.contains(url), !playlist.contains(where: { $0.url == url }) else { continue }
            url.stopAccessingSecurityScopedResource()
            securityScopedURLs.remove(url)
        }
    }

    // MARK: Saved playlist library

    /// The name shown in the sidebar header: the active saved playlist's name, or a
    /// generic label when the current queue hasn't been saved under one.
    var activePlaylistDisplayName: String {
        guard let activeSavedPlaylistID,
              let active = savedPlaylists.first(where: { $0.id == activeSavedPlaylistID }) else {
            return "Playlist"
        }
        return active.name
    }

    private func loadSavedPlaylistsLibrary() {
        guard let data = UserDefaults.standard.data(forKey: AppSettingsKeys.savedPlaylistsLibrary),
              let decoded = try? JSONDecoder().decode([SavedPlaylist].self, from: data) else { return }
        savedPlaylists = decoded
    }

    private func persistSavedPlaylistsLibrary() {
        guard let data = try? JSONEncoder().encode(savedPlaylists) else { return }
        UserDefaults.standard.set(data, forKey: AppSettingsKeys.savedPlaylistsLibrary)
    }

    /// Saves the current queue as a new named entry in the library. Doesn't touch what's
    /// currently playing — this is a snapshot, not a move.
    func saveCurrentPlaylist(as name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let entries = playlist.compactMap(makeEntry(for:))
        let saved = SavedPlaylist(id: UUID(), name: trimmed, entries: entries)
        savedPlaylists.append(saved)
        activeSavedPlaylistID = saved.id
        persistSavedPlaylistsLibrary()
    }

    /// Replaces the current queue with a saved playlist's contents, loaded (but not
    /// playing) so you can look at what's there before picking something.
    func loadSavedPlaylist(id: UUID) {
        guard let saved = savedPlaylists.first(where: { $0.id == id }) else { return }
        rememberPosition()
        let previousURLs = playlist.map(\.url)
        playlist = saved.entries.compactMap(resolveEntry)
        regenerateShuffleOrder()
        resetPlaybackState()
        activeSavedPlaylistID = id
        persistSession()
        releaseSecurityScopedAccessIfUnused(previousURLs)
    }

    /// Loads it and starts playing. False, leaving the queue alone, if none of it is there.
    func playSavedPlaylist(_ saved: SavedPlaylist, shuffled: Bool?) -> Bool {
        guard saved.entries.contains(where: isAvailable) else { return false }
        if let shuffled { isShuffled = shuffled }
        loadSavedPlaylist(id: saved.id)
        guard let first = orderedPlaylist.first else { return false }
        play(item: first)
        return true
    }

    func deleteSavedPlaylist(id: UUID) {
        savedPlaylists.removeAll { $0.id == id }
        if activeSavedPlaylistID == id {
            activeSavedPlaylistID = nil
        }
        persistSavedPlaylistsLibrary()
    }

    func renameSavedPlaylist(id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = savedPlaylists.firstIndex(where: { $0.id == id }) else { return }
        savedPlaylists[index].name = trimmed
        persistSavedPlaylistsLibrary()
    }

    // MARK: Open Recent

    private func loadRecentFiles() {
        guard let data = UserDefaults.standard.data(forKey: AppSettingsKeys.recentFiles),
              let decoded = try? JSONDecoder().decode([RecentFile].self, from: data) else { return }
        recentFiles = decoded
    }

    private func persistRecentFiles() {
        guard let data = try? JSONEncoder().encode(recentFiles) else { return }
        UserDefaults.standard.set(data, forKey: AppSettingsKeys.recentFiles)
    }

    private func recordRecentFile(_ item: MediaItem) {
        guard let entry = makeEntry(for: item) else { return }
        // Keeps its id, which other apps use to ask for it.
        let known = recentFiles.first { $0.urlString == item.url.absoluteString }
        recentFiles.removeAll { $0.urlString == item.url.absoluteString }
        recentFiles.insert(RecentFile(
            id: known?.id ?? UUID(), title: item.title, urlString: item.url.absoluteString, entry: entry,
            duration: item.duration ?? known?.duration
        ), at: 0)
        if recentFiles.count > 10 {
            recentFiles.removeLast(recentFiles.count - 10)
        }
        persistRecentFiles()
    }

    private func rememberDuration(_ seconds: Double, of item: MediaItem) {
        guard let index = recentFiles.firstIndex(where: { $0.urlString == item.url.absoluteString }),
              abs((recentFiles[index].duration ?? 0) - seconds) > 1 else { return }
        recentFiles[index].duration = seconds
        persistRecentFiles()
    }

    func isAvailable(_ recent: RecentFile) -> Bool { isAvailable(recent.entry) }

    /// Whether a local file is still there, without connecting to the disk it's on or keeping
    /// access to it. Library files and streams count as there: only playing them would tell.
    private func isAvailable(_ entry: PersistedPlaylistEntry) -> Bool {
        guard let bookmark = entry.bookmarkData else { return entry.remoteURLString != nil }
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI, .withoutMounting],
            relativeTo: nil, bookmarkDataIsStale: &isStale
        ) else { return false }
        // Bookmarks follow a file into the Trash.
        return !url.pathComponents.contains(".Trash") && !url.pathComponents.contains(".Trashes")
    }

    /// Adds a recent file back onto the current queue and plays it — reopening it also
    /// bumps it back to the top of the list, like every other app's Open Recent.
    func openRecentFile(_ recent: RecentFile) {
        // Already in the queue (possibly the very thing playing right now): play that
        // entry rather than appending a second copy. For the current item, play(item:)
        // is a no-op that just resumes it if paused — so this reads as "take me back to
        // it," not a reload from the last throttled save.
        if let existing = playlist.first(where: { $0.fileIdentity == fileIdentity(of: recent) }) {
            play(item: existing)
            recordRecentFile(existing)
            return
        }
        guard let item = resolveEntry(recent.entry) else {
            errorMessage = "\u{201C}\(recent.title)\u{201D} isn't available anymore — it may have moved or been deleted."
            recentFiles.removeAll { $0.id == recent.id }
            persistRecentFiles()
            return
        }
        playlist.append(item)
        play(item: item)
        regenerateShuffleOrder()
        persistSession()
        recordRecentFile(item)
    }

    func clearRecentFiles() {
        recentFiles.removeAll()
        persistRecentFiles()
    }

    /// Empties the queue without saving it anywhere first — for starting a fresh list.
    /// (To keep the current one, use "Save Playlist As…" before this.)
    func startNewPlaylist() {
        clearPlaylist()
        activeSavedPlaylistID = nil
    }

    // MARK: M3U export/import

    /// Writes the current queue as a standard M3U8 playlist — plain text, readable by
    /// VLC/iTunes/etc., and the only real way to get a playlist OUT of this app (a saved
    /// playlist in the library above only round-trips within this app, since it's built
    /// on sandbox bookmarks that don't mean anything anywhere else).
    func exportPlaylist(to url: URL) {
        var lines = ["#EXTM3U"]
        for item in playlist {
            let durationSeconds = Int(item.duration ?? -1)
            lines.append("#EXTINF:\(durationSeconds >= 0 ? durationSeconds : -1),\(item.title)")
            lines.append(item.url.isFileURL ? item.url.path : item.url.absoluteString)
        }
        do {
            try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        } catch {
            errorMessage = "Could not export the playlist: \(error.localizedDescription)"
        }
    }

    /// Reads an M3U/M3U8 file and appends whatever it can actually still get to onto the
    /// current queue. Entries whose file has moved, or that this sandboxed app was never
    /// granted access to in the first place (a raw path from an M3U carries no access
    /// grant the way a security-scoped bookmark does), are silently skipped rather than
    /// failing the whole import — the count of skipped items is reported once at the end.
    func importPlaylist(from url: URL) {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            errorMessage = "Could not read that playlist file."
            return
        }
        let baseDirectory = url.deletingLastPathComponent()

        var newItems: [MediaItem] = []
        var skippedCount = 0
        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }

            let itemURL: URL
            if let parsed = URL(string: line), let scheme = parsed.scheme, scheme != "file" {
                itemURL = parsed
            } else if line.hasPrefix("/") {
                itemURL = URL(fileURLWithPath: line)
            } else {
                itemURL = URL(fileURLWithPath: line, relativeTo: baseDirectory)
            }

            if itemURL.isFileURL, !FileManager.default.isReadableFile(atPath: itemURL.path) {
                skippedCount += 1
                continue
            }
            newItems.append(MediaItem(url: itemURL))
        }

        guard !newItems.isEmpty else {
            errorMessage = "None of that playlist's files are accessible from here."
            return
        }
        playlist.append(contentsOf: newItems)
        if skippedCount > 0 {
            errorMessage = "Added \(newItems.count) item(s) — \(skippedCount) couldn't be added (moved, deleted, or not accessible to this app)."
        }
        persistSession()
    }

    // MARK: Now Playing / media keys

    /// Registers with Control Center's Now Playing widget and the system's media-key
    /// handling (keyboard media keys, AirPods double-tap, etc.) — makes this app a real
    /// participant in macOS's shared playback controls instead of only responding to its
    /// own on-screen buttons. Called once at init; the handlers below close over `self`
    /// weakly and just delegate to the same methods the in-app UI already uses.
    private func setUpNowPlayingCommands() {
        let commandCenter = MPRemoteCommandCenter.shared()

        commandCenter.playCommand.addTarget { [weak self] _ in
            guard let self, self.currentItem != nil else { return .noSuchContent }
            if !self.isPlaying { self.togglePlayPause() }
            return .success
        }
        commandCenter.pauseCommand.addTarget { [weak self] _ in
            guard let self, self.currentItem != nil else { return .noSuchContent }
            if self.isPlaying { self.togglePlayPause() }
            return .success
        }
        commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self, self.currentItem != nil else { return .noSuchContent }
            self.togglePlayPause()
            return .success
        }
        commandCenter.nextTrackCommand.addTarget { [weak self] _ in
            self?.playNext()
            return .success
        }
        commandCenter.previousTrackCommand.addTarget { [weak self] _ in
            self?.playPrevious()
            return .success
        }
        commandCenter.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self, let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self.seek(to: event.positionTime)
            return .success
        }
        commandCenter.skipForwardCommand.preferredIntervals = [15]
        commandCenter.skipForwardCommand.addTarget { [weak self] _ in
            self?.skip(by: 15)
            return .success
        }
        commandCenter.skipBackwardCommand.preferredIntervals = [15]
        commandCenter.skipBackwardCommand.addTarget { [weak self] _ in
            self?.skip(by: -15)
            return .success
        }
    }

    private func updateNowPlayingInfo() {
        let center = MPNowPlayingInfoCenter.default()
        guard let currentItem else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            return
        }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: currentItem.title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(playbackRate) : 0.0,
            MPNowPlayingInfoPropertyMediaType: NSNumber(value: isVideoTrackPresent ? MPNowPlayingInfoMediaType.video.rawValue : MPNowPlayingInfoMediaType.audio.rawValue),
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        info[MPMediaItemPropertyArtist] = tags.artist
        info[MPMediaItemPropertyAlbumTitle] = tags.album
        center.nowPlayingInfo = info
        center.playbackState = isPlaying ? .playing : .paused
    }
}

private extension CGImage {
    /// Scaled down to fit, if it's larger.
    func jpeg(maxSide: Int) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, self, [
            kCGImageDestinationImageMaxPixelSize: maxSide, kCGImageDestinationLossyCompressionQuality: 0.8,
        ] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
