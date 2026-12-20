import CryptoKit
import Foundation

/// Subtitles the user chose to keep in Media Player: stored by the app and loaded again
/// whenever their video plays. They can't go next to the video: the sandbox only opens the
/// files the user picked, not the folders they're in. (SubtitleEmbedder puts them inside it.)
enum SavedSubtitles {
    /// Keeps a copy of `file` for the video and returns where.
    static func keep(_ file: URL, for item: MediaItem) throws -> URL {
        let folder = folder(for: item)
        let copy = folder.appendingPathComponent(file.lastPathComponent)
        guard copy.standardizedFileURL != file.standardizedFileURL else { return file }
        let data = try Data(contentsOf: file)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: copy, options: .atomic)
        return copy
    }

    /// Writes subtitle text to `folder` and returns the file. `name` is what the track is
    /// called in the subtitles menu.
    static func write(_ text: String, named name: String, to folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let safeName = name.replacing(#/[/:\x00-\x1f]+/#, with: "-").prefix(80).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let file = folder.appendingPathComponent(safeName.isEmpty ? "Subtitles" : safeName).appendingPathExtension("srt")
        try (RollUpCaptions.fixed(text) ?? text).write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    /// Oldest first, so the latest one ends up selected.
    static func files(for item: MediaItem) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder(for: item), includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles
        )) ?? []
        return files.sorted { modified($0) < modified($1) }
    }

    static func remove(_ file: URL, for item: MediaItem) {
        try? FileManager.default.removeItem(at: folder(for: item).appendingPathComponent(file.lastPathComponent))
    }

    static func removeAll(for item: MediaItem) {
        try? FileManager.default.removeItem(at: folder(for: item))
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    private static func folder(for item: MediaItem) -> URL {
        // A library item's identity is its stable shelf:// URL, so it's the same on every play.
        let name = SHA256.hash(data: Data(item.fileIdentity.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return URL.applicationSupportDirectory.appending(path: "Subtitles/\(name)", directoryHint: .isDirectory)
    }
}
