import CryptoKit
import Foundation

/// Fixes SRT files made from YouTube's automatic captions. Those captions scroll: each line
/// stays up until the line after next begins, so every cue overlaps the next one and a
/// player that follows the timing shows two stacked lines, the current one and the one
/// before it. Ending each cue where the next one starts shows one line at a time.
///
/// Only files where most cues overlap the next are changed. Ordinary subtitles overlap now
/// and then on purpose (two people talking at once), and those are left as they are.
enum RollUpCaptions {
    /// The fixed file's text, or nil if `srt` isn't roll-up captions (or can't be parsed,
    /// in which case it's better played as-is than rewritten).
    static func fixed(_ srt: String) -> String? {
        var cues: [SubtitleCue] = []
        for block in SubtitleCue.blocks(in: srt) {
            guard let cue = SubtitleCue(block: block) else { return nil }
            cues.append(cue)
        }
        guard cues.count >= 4 else { return nil }

        let overlapping = zip(cues, cues.dropFirst()).filter { $0.end > $1.start }.count
        guard overlapping * 2 >= cues.count - 1 else { return nil }

        for index in cues.indices.dropLast() where cues[index + 1].start > cues[index].start {
            cues[index].end = min(cues[index].end, cues[index + 1].start)
        }
        return cues.enumerated().map { index, cue in
            "\(index + 1)\n\(SubtitleCue.timestamp(cue.start)) --> \(SubtitleCue.timestamp(cue.end))\(cue.timingSuffix)\n\(cue.text)"
        }
        .joined(separator: "\n\n") + "\n"
    }

    /// For playback: a fixed copy in the app's temporary folder if `url` is a roll-up SRT,
    /// otherwise `url` unchanged. Files that aren't UTF-8 are left alone, since rewriting
    /// them could garble a legacy encoding the Text Encoding setting would otherwise fix.
    static func playableURL(for url: URL) -> URL {
        guard url.pathExtension.lowercased() == "srt",
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8),
              let fixedText = fixed(text) else { return url }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Subtitles", isDirectory: true)
        // Named after the original's path, so loading the same file again replaces its copy.
        let name = SHA256.hash(data: Data(url.path.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        let copy = folder.appendingPathComponent(name).appendingPathExtension("srt")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try fixedText.write(to: copy, atomically: true, encoding: .utf8)
            return copy
        } catch {
            return url
        }
    }

    /// The same for a subtitle file on the desktop's library: a fixed local copy if it's
    /// roll-up captions, otherwise (or if it can't be read in time) the link unchanged.
    static func playableURL(forRemote url: URL) async -> URL {
        guard url.pathExtension.lowercased() == "srt",
              let (data, _) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 5)),
              let text = String(data: data, encoding: .utf8), let fixedText = fixed(text) else { return url }
        let name = url.deletingPathExtension().lastPathComponent
        return (try? SavedSubtitles.write(fixedText, named: name, to: URL.temporaryDirectory.appending(path: "Subtitles/Library"))) ?? url
    }

    /// Rewrites `url` in place if it's a roll-up SRT. For files the app itself just wrote
    /// (downloads), never for the user's own files.
    static func fixInPlace(_ url: URL) {
        guard url.pathExtension.lowercased() == "srt",
              let text = try? String(contentsOf: url, encoding: .utf8),
              let fixedText = fixed(text) else { return }
        try? fixedText.write(to: url, atomically: true, encoding: .utf8)
    }
}
