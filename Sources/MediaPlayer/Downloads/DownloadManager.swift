import AppKit
import Foundation

/// Runs yt-dlp downloads, and files being sent to the desktop's library, and tracks both for
/// the toolbar's Downloads popover.
///
/// yt-dlp writes into a scratch folder inside the app's container, not straight into the
/// destination. The app's access to the user's chosen folder is a security-scoped grant
/// held by this process, and there's no guarantee a child process shares it. The
/// container is always writable, and moving finished files out of it happens here, in
/// the process that holds the grant. It also means a cancelled or failed download never
/// leaves partial files in the user's folder.
@MainActor
final class DownloadManager: ObservableObject {
    struct Job: Identifiable {
        enum State {
            /// Waiting for a free slot (see `maxConcurrentDownloads`).
            case queued
            case running
            case finished(mediaFile: URL?, files: [URL])
            /// Everything in the job reached the library.
            case sent
            case failed(String)
            case cancelled
        }

        let id = UUID()
        let title: String
        let thumbnailURL: URL?
        var state: State = .queued
        var stage = "Waiting"
        /// nil while the current stage has no measurable progress.
        var fraction: Double?

        var isRunning: Bool {
            if case .running = state { return true }
            return false
        }

        /// Running or still waiting to: not yet finished, failed, or cancelled.
        var isActive: Bool {
            switch state {
            case .queued, .running: true
            case .finished, .sent, .failed, .cancelled: false
            }
        }
    }

    @Published private(set) var jobs: [Job] = []
    @Published private(set) var destinationFolder: URL?
    /// Whether the installed yt-dlp is behind; checked at launch and about daily.
    let updates = YTDLPUpdateChecker()

    /// Called with a finished download's media file when "Add to playlist" was on.
    var onAddToPlaylist: ((URL) -> Void)?

    private struct PendingDownload {
        let jobID: Job.ID
        let info: RemoteMediaInfo
        let options: DownloadOptions
        let addToPlaylist: Bool
        let sendToLibrary: Bool
        let destination: URL
    }

    /// Two at a time: enough to keep a playlist moving, few enough that a 50-video
    /// playlist doesn't start 50 downloads at once (and trip the site's rate limits).
    private let maxConcurrentDownloads = 2
    private var pending: [PendingDownload] = []
    private var processes: [Job.ID: Process] = [:]
    private var cancelledJobs: Set<Job.ID> = []
    private var uploads: [Job.ID: Task<Void, Never>] = [:]
    private var accessedFolder: URL?

    var hasRunningJobs: Bool { jobs.contains(where: \.isActive) }

    /// Average progress across running downloads, for the toolbar icon.
    var overallFraction: Double? {
        let running = jobs.filter(\.isRunning)
        guard !running.isEmpty else { return nil }
        return running.map { $0.fraction ?? 0 }.reduce(0, +) / Double(running.count)
    }

    /// The app's one manager, for the app delegate's quit confirmation.
    private(set) static weak var current: DownloadManager?

    init() {
        Self.current = self
        restoreDestinationFolder()
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.terminateAll() }
        }
    }

    // MARK: Destination folder

    /// Asks for the folder downloads are saved to. It's remembered (as a security-scoped
    /// bookmark) until changed.
    func chooseDestinationFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose where downloads are saved."
        panel.directoryURL = destinationFolder
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let bookmark = try? url.bookmarkData(
            options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil
        ) else { return }
        UserDefaults.standard.set(bookmark, forKey: AppSettingsKeys.downloadFolderBookmark)
        useFolder(url, alreadyAccessible: true)
    }

    private func restoreDestinationFolder() {
        guard let bookmark = UserDefaults.standard.data(forKey: AppSettingsKeys.downloadFolderBookmark) else { return }
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale
        ) else { return }
        useFolder(url, alreadyAccessible: false)
        if isStale, let refreshed = try? url.bookmarkData(
            options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil
        ) {
            UserDefaults.standard.set(refreshed, forKey: AppSettingsKeys.downloadFolderBookmark)
        }
    }

    /// Access to the folder stays open for the life of the app. Files moved into it are
    /// played and bookmarked into the playlist through that access.
    private func useFolder(_ url: URL, alreadyAccessible: Bool) {
        accessedFolder?.stopAccessingSecurityScopedResource()
        accessedFolder = nil
        // A folder the open panel just returned is accessible without this call, but
        // starting access anyway keeps it open once the panel's own grant lapses.
        if url.startAccessingSecurityScopedResource() {
            accessedFolder = url
        } else if !alreadyAccessible {
            return
        }
        destinationFolder = url
    }

    // MARK: Jobs

    func startDownload(info: RemoteMediaInfo, options: DownloadOptions, addToPlaylist: Bool, sendToLibrary: Bool) {
        startDownloads([info], options: options, addToPlaylist: addToPlaylist, sendToLibrary: sendToLibrary)
    }

    /// Queues one download per video, in order; they start as slots free up.
    func startDownloads(_ videos: [RemoteMediaInfo], options: DownloadOptions, addToPlaylist: Bool, sendToLibrary: Bool) {
        guard let destination = destinationFolder, !videos.isEmpty else { return }
        let newJobs = videos.map { Job(title: $0.title, thumbnailURL: $0.thumbnailURL) }
        jobs.insert(contentsOf: newJobs, at: 0)
        for (job, info) in zip(newJobs, videos) {
            pending.append(PendingDownload(jobID: job.id, info: info, options: options,
                                           addToPlaylist: addToPlaylist, sendToLibrary: sendToLibrary, destination: destination))
        }
        startQueuedDownloads()
    }

    private func startQueuedDownloads() {
        while processes.count < maxConcurrentDownloads, !pending.isEmpty {
            launch(pending.removeFirst())
        }
    }

    private func launch(_ download: PendingDownload) {
        let (info, options) = (download.info, download.options)
        let jobID = download.jobID
        update(jobID) { job in
            job.state = .running
            job.stage = "Starting"
        }

        let workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Downloads", isDirectory: true)
            .appendingPathComponent(jobID.uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        } catch {
            update(jobID) { $0.state = .failed("Couldn't create a working folder: \(error.localizedDescription)") }
            return
        }

        let process = YTDLP.makeProcess(arguments: options.arguments(url: info.sourceURL, outputDirectory: workDirectory))
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        let lines = LineSplitter()
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let newLines = lines.append(handle.availableData)
            guard !newLines.isEmpty else { return }
            Task { @MainActor in self?.handleOutput(newLines, for: jobID) }
        }
        let errorOutput = OutputCollector()
        stderr.fileHandleForReading.readabilityHandler = { errorOutput.appendError($0.availableData) }

        process.terminationHandler = { [weak self] process in
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            errorOutput.appendError(stderr.fileHandleForReading.readDataToEndOfFile())
            let status = process.terminationStatus
            let message = YTDLP.errorMessage(from: String(decoding: errorOutput.contents.1, as: UTF8.self))
            Task { @MainActor in
                self?.finish(download, status: status, errorMessage: message, workDirectory: workDirectory)
            }
        }

        do {
            try process.run()
            processes[jobID] = process
        } catch {
            update(jobID) { $0.state = .failed("Couldn't start yt-dlp: \(error.localizedDescription)") }
            try? FileManager.default.removeItem(at: workDirectory)
        }
    }

    // MARK: Sending to the library

    /// Copies files to the desktop's library, as a job of its own. The files here stay.
    func sendToLibrary(_ files: [URL], title: String, thumbnailURL: URL? = nil) {
        guard !files.isEmpty else { return }
        var job = Job(title: title, thumbnailURL: thumbnailURL)
        job.state = .running
        job.stage = "Sending to library"
        jobs.insert(job, at: 0)
        let id = job.id
        uploads[id] = Task {
            defer { uploads[id] = nil }
            do {
                for (index, file) in files.enumerated() {
                    try await ShelfClient.shared.upload(file) { fraction in
                        Task { @MainActor in
                            self.update(id) { if $0.isRunning { $0.fraction = (Double(index) + fraction) / Double(files.count) } }
                        }
                    }
                }
                update(id) { $0.state = .sent }
            } catch is CancellationError {
                update(id) { $0.state = .cancelled }
            } catch {
                update(id) { $0.state = .failed(error.localizedDescription) }
            }
        }
    }

    func cancel(_ id: Job.ID) {
        if let upload = uploads[id] {
            upload.cancel()
            return
        }
        if let index = pending.firstIndex(where: { $0.jobID == id }) {
            pending.remove(at: index)
            update(id) { $0.state = .cancelled }
            return
        }
        guard let process = processes[id], process.isRunning else { return }
        cancelledJobs.insert(id)
        update(id) { $0.stage = "Cancelling" }
        // SIGINT lets yt-dlp stop its own ffmpeg children and clean up; SIGTERM if it
        // hasn't exited shortly after.
        process.interrupt()
        Task {
            try? await Task.sleep(for: .seconds(3))
            if process.isRunning { process.terminate() }
        }
    }

    func remove(_ id: Job.ID) {
        guard let job = jobs.first(where: { $0.id == id }), !job.isActive else { return }
        jobs.removeAll { $0.id == id }
    }

    func clearFinished() {
        jobs.removeAll { !$0.isActive }
    }

    private func terminateAll() {
        pending.removeAll()
        uploads.values.forEach { $0.cancel() }
        for process in processes.values where process.isRunning {
            process.terminate()
        }
        try? FileManager.default.removeItem(
            at: FileManager.default.temporaryDirectory.appendingPathComponent("Downloads", isDirectory: true)
        )
    }

    private func handleOutput(_ lines: [String], for id: Job.ID) {
        guard !cancelledJobs.contains(id) else { return }
        for line in lines {
            if let progress = DownloadProgressLine(line) {
                update(id) { job in
                    job.fraction = progress.fraction
                    switch progress.stream {
                    case .video: job.stage = "Downloading video"
                    case .audio: job.stage = "Downloading audio"
                    // Subtitle files, which the "Downloading subtitles" stage already covers.
                    case .other: break
                    }
                }
            } else if let stage = DownloadProgressLine.stageDescription(for: line) {
                update(id) { job in
                    job.stage = stage
                    job.fraction = nil
                }
            } else if line.hasPrefix("[info]"), line.contains("Downloading subtitles") {
                update(id) { $0.stage = "Downloading subtitles" }
            }
        }
    }

    private func finish(_ download: PendingDownload, status: Int32, errorMessage: String?, workDirectory: URL) {
        let (id, destination) = (download.jobID, download.destination)
        processes[id] = nil
        defer {
            try? FileManager.default.removeItem(at: workDirectory)
            startQueuedDownloads()
        }

        if cancelledJobs.remove(id) != nil {
            update(id) { $0.state = .cancelled }
            return
        }
        guard status == 0 else {
            update(id) { $0.state = .failed(errorMessage ?? "yt-dlp stopped with an error (exit code \(status)).") }
            return
        }

        do {
            let files = try moveResults(from: workDirectory, to: destination, keepSubtitleFiles: download.options.keepsSubtitleFiles)
            let mediaFile = files.first(where: MediaFormat.isSupportedFile)
            update(id) { job in
                job.state = .finished(mediaFile: mediaFile, files: files)
                job.fraction = 1
            }
            if download.addToPlaylist, let mediaFile {
                onAddToPlaylist?(mediaFile)
            }
            if download.sendToLibrary {
                sendToLibrary(files, title: download.info.title, thumbnailURL: download.info.thumbnailURL)
            }
        } catch {
            update(id) { $0.state = .failed("Downloaded, but couldn't save to \u{201C}\(destination.lastPathComponent)\u{201D}: \(error.localizedDescription)") }
        }
    }

    /// Moves everything yt-dlp left in `source` into `destination` and returns the moved
    /// files' new locations. On a name clash, the whole set is renamed together ("Title
    /// [id] 2.mp4" with "Title [id] 2.en.srt") rather than just the clashing file, so the
    /// subtitles still pair up with their video by name.
    private func moveResults(from source: URL, to destination: URL, keepSubtitleFiles: Bool) throws -> [URL] {
        let subtitleExtensions: Set<String> = ["srt", "vtt", "ass", "ssa", "ttml", "srv1", "srv2", "srv3", "json3"]
        let leftovers: Set<String> = ["part", "ytdl", "temp", "tmp"]
        let files = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
            .filter { file in
                let ext = file.pathExtension.lowercased()
                return !leftovers.contains(ext) && (keepSubtitleFiles || !subtitleExtensions.contains(ext))
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "yt-dlp finished without producing a file."])
        }

        // Every file yt-dlp writes for one video starts with the media file's name.
        let stem = (files.first(where: MediaFormat.isSupportedFile) ?? files[0]).deletingPathExtension().lastPathComponent
        func name(for file: URL, counter: Int) -> String {
            let fileName = file.lastPathComponent
            guard counter > 1, fileName.hasPrefix(stem) else { return fileName }
            return "\(stem) \(counter)" + fileName.dropFirst(stem.count)
        }
        var counter = 1
        while files.contains(where: { FileManager.default.fileExists(atPath: destination.appendingPathComponent(name(for: $0, counter: counter)).path) }) {
            counter += 1
        }

        return try files.map { file in
            // YouTube's automatic captions come out of yt-dlp as stacked, scrolling pairs
            // of lines; fixed here so the saved files play properly in any player.
            RollUpCaptions.fixInPlace(file)
            let target = destination.appendingPathComponent(name(for: file, counter: counter))
            try FileManager.default.moveItem(at: file, to: target)
            return target
        }
    }

    private func update(_ id: Job.ID, _ change: (inout Job) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        change(&jobs[index])
    }
}

/// Splits a pipe's output into lines as chunks arrive, holding back a trailing partial
/// line until the rest of it shows up. Called from the pipe's reading thread.
private final class LineSplitter: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()

    func append(_ data: Data) -> [String] {
        lock.withLock {
            pending.append(data)
            guard let lastNewline = pending.lastIndex(where: { $0 == UInt8(ascii: "\n") || $0 == UInt8(ascii: "\r") }) else {
                return []
            }
            let complete = pending[..<lastNewline]
            pending = Data(pending[pending.index(after: lastNewline)...])
            return String(decoding: complete, as: UTF8.self)
                .split(whereSeparator: \.isNewline)
                .map(String.init)
        }
    }
}
