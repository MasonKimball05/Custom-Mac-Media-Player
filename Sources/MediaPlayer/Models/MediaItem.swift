import Foundation

enum RepeatMode: String {
    case off
    case one
    case all
}

/// A single piece of media (audio or video) loaded into the player's playlist.
struct MediaItem: Identifiable, Hashable {
    let id: UUID
    let url: URL
    var title: String
    var duration: Double?
    var isVideo: Bool

    /// What makes two entries the same file, regardless of how each URL was spelled (a
    /// path from Finder versus one resolved from a saved bookmark). Streams use the URL.
    var fileIdentity: String {
        url.isFileURL ? url.standardizedFileURL.path : url.absoluteString
    }

    /// The title to show outside the app: see `publicTitle(_:for:)`.
    var publicTitle: String { Self.publicTitle(title, for: url) }

    /// A network stream's title is cut from its address, which can hold something private
    /// (a token, say), so other apps are given just the host.
    static func publicTitle(_ title: String, for url: URL?) -> String {
        guard let url else { return "Network Stream" }
        return url.isFileURL || ShelfClient.isShelfURL(url) ? title : url.host ?? "Network Stream"
    }

    init(url: URL) {
        self.id = UUID()
        self.url = url
        self.title = url.deletingPathExtension().lastPathComponent
        self.duration = nil
        self.isVideo = true
    }
}
