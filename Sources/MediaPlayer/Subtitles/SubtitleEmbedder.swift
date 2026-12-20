import Foundation

/// Adds a subtitle file to a video as a track of its own, so it goes wherever the video does
/// and any player can show it. The picture and sound are copied untouched, not converted.
///
/// This replaces the user's original, so the new version is written somewhere else first,
/// checked to have everything the original had, and only then swapped in, in one step. If
/// anything goes wrong before that, the original hasn't been touched.
enum SubtitleEmbedder {
    enum Failure: LocalizedError {
        case unsupported(String)
        case noSpace
        case incomplete

        var errorDescription: String? {
            switch self {
            case .unsupported(let reason): reason
            case .noSpace: "There isn\u{2019}t enough free space to make the new version of this video."
            case .incomplete: "The new version didn\u{2019}t come out complete, so the video was left as it was."
            }
        }
    }

    /// Why subtitles can't be added to this file, or nil if they can.
    static func obstacle(for video: URL) -> String? {
        if !video.isFileURL { return "This is streaming from somewhere else, so the file can\u{2019}t be changed from here." }
        if codec(for: video, subtitles: nil) == nil { return "\(video.pathExtension.uppercased()) files can\u{2019}t hold subtitles. MP4, MOV, MKV and WebM can." }
        if !FFmpeg.isInstalled { return FFmpeg.Failure.notInstalled.errorDescription }
        return nil
    }

    /// The kind of subtitle track a container holds.
    private static func codec(for video: URL, subtitles: URL?) -> String? {
        switch video.pathExtension.lowercased() {
        case "mp4", "m4v", "mov": "mov_text"
        // MKV can keep a styled file's fonts and positions; the others only hold plain text.
        case "mkv": ["ass", "ssa"].contains(subtitles?.pathExtension.lowercased()) ? "ass" : "srt"
        case "webm": "webvtt"
        default: nil
        }
    }

    /// `language` is a two-letter code, when known; players show it in their track menus.
    static func embed(_ subtitles: URL, into video: URL, language: String?, onProgress: @escaping @Sendable (Double) -> Void) async throws {
        if let obstacle = obstacle(for: video) { throw Failure.unsupported(obstacle) }
        guard let codec = codec(for: video, subtitles: subtitles) else { return }

        let original = try await contents(of: video)
        // Camera footage can carry tracks ffmpeg can't copy (location, timecode). Chapter
        // titles in an MP4 also show up as data, but those are rebuilt from the chapters.
        guard !original.hasUncopyableData else {
            throw Failure.unsupported("This video has extra camera data that would be lost, so it was left as it was.")
        }
        let size = try video.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let free = try URL.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        if let free, free < Int64(size) + 200_000_000 { throw Failure.noSpace }

        let folder = URL.temporaryDirectory.appending(path: "Embed-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        // ffmpeg takes subtitles to be UTF-8, which older files often aren't.
        let data = subtitles.isFileURL ? try Data(contentsOf: subtitles) : try await URLSession.shared.data(from: subtitles).0
        guard let text = SubtitleCue.decode(data) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        let source = folder.appendingPathComponent("subtitles").appendingPathExtension(subtitles.pathExtension)
        try text.write(to: source, atomically: true, encoding: .utf8)

        let output = folder.appendingPathComponent("video").appendingPathExtension(video.pathExtension)
        let track = original.subtitles // the new one goes after any already there
        var arguments = ["-i", source.path, "-map", "0", "-map", "-0:d", "-map", "1:0", "-c", "copy", "-c:s:\(track)", codec]
        if let language, let code = Locale.Language(identifier: language).languageCode?.identifier(.alpha3) {
            arguments += ["-metadata:s:s:\(track)", "language=\(code)"]
        }
        if codec == "mov_text" { arguments += ["-movflags", "+faststart"] }
        arguments += ["-progress", "pipe:1", "-nostats", output.path]

        try await FFmpeg.run("ffmpeg", input: video, before: ["-v", "error", "-nostdin", "-y"], after: arguments) { progress in
            let done = progress.split(whereSeparator: \.isNewline).last { $0.hasPrefix("out_time_us=") }
            if let done, let microseconds = Double(done.dropFirst("out_time_us=".count)), original.duration > 0 {
                onProgress(min(1, max(0, microseconds / 1_000_000 / original.duration)))
            }
        }

        let new = try await contents(of: output)
        guard new.video == original.video, new.audio == original.audio, new.subtitles == original.subtitles + 1,
              new.attachments == original.attachments, new.chapters == original.chapters,
              abs(new.duration - original.duration) < max(1, original.duration * 0.005) else { throw Failure.incomplete }
        try Task.checkCancellation()

        // The swap has to happen on the video's own disk, which can be an external one.
        let staging = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: video, create: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let staged = staging.appendingPathComponent(video.lastPathComponent)
        try FileManager.default.moveItem(at: output, to: staged)
        _ = try FileManager.default.replaceItemAt(video, withItemAt: staged)
    }

    // MARK: What's in a file

    private struct Contents {
        var video = 0, audio = 0, subtitles = 0, attachments = 0, chapters = 0
        var hasUncopyableData = false
        var duration = 0.0
    }

    private static func contents(of url: URL) async throws -> Contents {
        struct Probe: Decodable {
            struct Stream: Decodable { let codec_type: String?; let codec_name: String? }
            struct Format: Decodable { let duration: String? }
            struct Chapter: Decodable {}
            let streams: [Stream]
            let format: Format
            let chapters: [Chapter]?
        }
        let output = try await FFmpeg.run("ffprobe", input: url, before: ["-v", "error"],
                                          after: ["-show_entries", "stream=codec_type,codec_name:format=duration", "-show_chapters", "-of", "json"])
        let probe = try JSONDecoder().decode(Probe.self, from: output)
        var contents = Contents()
        for stream in probe.streams {
            switch stream.codec_type {
            case "video": contents.video += 1
            case "audio": contents.audio += 1
            case "subtitle": contents.subtitles += 1
            case "attachment": contents.attachments += 1
            default: if stream.codec_name != "bin_data" { contents.hasUncopyableData = true }
            }
        }
        contents.chapters = probe.chapters?.count ?? 0
        contents.duration = probe.format.duration.flatMap(Double.init) ?? 0
        return contents
    }
}
