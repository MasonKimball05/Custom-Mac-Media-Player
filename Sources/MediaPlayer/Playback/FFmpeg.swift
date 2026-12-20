import Foundation

/// Runs ffmpeg and ffprobe for the jobs neither playback engine does: reading a whole
/// subtitle track at once, and cutting a clip.
///
/// Local files are opened here and handed over as standard input through ffmpeg's `fd:`
/// protocol, not as a path. The sandbox's permission to read a file the user picked belongs
/// to this process, and an already-open file works in a child process regardless. It's still
/// a real file, so ffmpeg can seek in it.
enum FFmpeg {
    /// Where the tools are. A released app carries its own (scripts/bundle-libraries.py); one
    /// built from source uses Homebrew's, which come with mpv.
    static let folder: URL = {
        let bundled = Bundle.main.bundleURL.appending(path: "Contents/Helpers", directoryHint: .isDirectory)
        return FileManager.default.isExecutableFile(atPath: bundled.appendingPathComponent("ffmpeg").path) ? bundled : YTDLP.homebrewBin
    }()

    static var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: folder.appendingPathComponent("ffmpeg").path) }

    enum Failure: LocalizedError {
        case notInstalled
        case unreadable(String)
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .notInstalled: "This needs ffmpeg. Install it with Homebrew (brew install ffmpeg), then try again."
            case .unreadable(let name): "Couldn\u{2019}t open \u{201C}\(name)\u{201D}."
            case .failed(let message): message
            }
        }
    }

    /// A text subtitle track inside a media file.
    struct SubtitleStream: Hashable {
        /// Position among the file's subtitle tracks, which is what `-map 0:s:N` takes.
        let index: Int
        let language: String?
        let title: String?
    }

    /// The file's subtitle tracks that hold text. Blu-ray and DVD tracks are pictures of
    /// text, with nothing in them to search.
    static func textSubtitleStreams(in url: URL) async throws -> [SubtitleStream] {
        let output = try await run("ffprobe", input: url, before: ["-v", "error", "-select_streams", "s"],
                                   after: ["-show_entries", "stream=codec_name:stream_tags=language,title", "-of", "json"])
        struct Probe: Decodable {
            struct Stream: Decodable {
                let codec_name: String?
                let tags: [String: String]?
            }
            let streams: [Stream]?
        }
        let streams = (try? JSONDecoder().decode(Probe.self, from: output))?.streams ?? []
        let pictures: Set<String> = ["hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle", "xsub"]
        return streams.enumerated().compactMap { index, stream in
            guard let codec = stream.codec_name, !pictures.contains(codec) else { return nil }
            return SubtitleStream(index: index, language: stream.tags?["language"], title: stream.tags?["title"])
        }
    }

    /// Every line of one text subtitle track, as SRT.
    static func subtitleText(of stream: SubtitleStream, in url: URL) async throws -> String {
        let output = try await run("ffmpeg", input: url, before: ["-v", "error", "-nostdin"],
                                   after: ["-map", "0:s:\(stream.index)", "-f", "srt", "pipe:1"])
        return String(decoding: output, as: UTF8.self)
    }

    /// Runs a tool to completion and returns what it wrote to standard output. `before` and
    /// `after` are the arguments on either side of the input. Cancelling the calling task
    /// stops the tool.
    @discardableResult
    static func run(_ tool: String, input: URL, before: [String], after: [String],
                    onOutput: (@Sendable (String) -> Void)? = nil) async throws -> Data {
        let executable = folder.appendingPathComponent(tool)
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw Failure.notInstalled }

        let process = Process()
        process.executableURL = executable
        if input.isFileURL {
            guard let handle = try? FileHandle(forReadingFrom: input) else { throw Failure.unreadable(input.lastPathComponent) }
            process.standardInput = handle
            process.arguments = before + ["-fd", "0", "-i", "fd:"] + after
        } else {
            process.standardInput = FileHandle.nullDevice
            process.arguments = before + ["-i", input.absoluteString] + after
        }

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        let collector = OutputCollector()
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            collector.appendOutput(data)
            if let onOutput, !data.isEmpty { onOutput(String(decoding: data, as: UTF8.self)) }
        }
        stderr.fileHandleForReading.readabilityHandler = { collector.appendError($0.availableData) }

        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { process in
                    stdout.fileHandleForReading.readabilityHandler = nil
                    stderr.fileHandleForReading.readabilityHandler = nil
                    collector.appendOutput(stdout.fileHandleForReading.readDataToEndOfFile())
                    collector.appendError(stderr.fileHandleForReading.readDataToEndOfFile())
                    continuation.resume(returning: process.terminationStatus)
                }
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: Failure.failed("Couldn\u{2019}t start \(tool): \(error.localizedDescription)"))
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        try Task.checkCancellation()
        let (output, errors) = collector.contents
        guard status == 0 else {
            let detail = String(decoding: errors, as: UTF8.self).split(whereSeparator: \.isNewline).last.map(String.init)
            throw Failure.failed(detail ?? "\(tool) stopped with an error (exit code \(status)).")
        }
        return output
    }
}
