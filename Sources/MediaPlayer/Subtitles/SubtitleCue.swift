import Foundation

/// One timed line of a subtitle file. Times are in milliseconds.
struct SubtitleCue: Hashable {
    var start: Int
    var end: Int
    /// Anything after the end time on an SRT/VTT timing line (position hints), kept as-is.
    var timingSuffix = ""
    /// As written in the file, formatting tags included.
    let text: String

    init(start: Int, end: Int, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }

    /// One SRT or WebVTT block: an optional index or identifier, a timing line, the text.
    init?(block: String) {
        var lines = block.components(separatedBy: "\n")
        // The index line is optional in practice; the timing line is what matters.
        if let first = lines.first, !first.contains("-->") {
            lines.removeFirst()
        }
        guard let timing = lines.first, let arrow = timing.range(of: "-->") else { return nil }
        let startText = timing[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
        let rest = timing[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
        let endText = String(rest.prefix { !$0.isWhitespace })
        guard let start = Self.milliseconds(startText), let end = Self.milliseconds(endText) else { return nil }
        self.start = start
        self.end = end
        timingSuffix = String(rest.dropFirst(endText.count))
        text = lines.dropFirst().joined(separator: "\n")
    }

    /// What a viewer reads: no formatting tags ("<i>", "{\an8}"), on one line.
    var plainText: String {
        text.replacingOccurrences(of: #"<[^>]*>|\{[^}]*\}"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\\[Nnh]|\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    // MARK: Files

    /// A subtitle file's text. Older files are often in a regional encoding, so anything that
    /// isn't UTF-8 is guessed at.
    static func decode(_ data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        var text: NSString?
        let encoding = NSString.stringEncoding(for: data, encodingOptions: nil, convertedString: &text, usedLossyConversion: nil)
        return encoding == 0 ? nil : text as String?
    }

    /// An SRT or VTT file's blocks: line endings and byte-order mark normalized, split on
    /// blank lines.
    static func blocks(in contents: String) -> [String] {
        contents.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}").union(.whitespacesAndNewlines))
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .newlines) }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Every readable line of an SRT, WebVTT, or ASS/SSA file, in time order. Anything that
    /// isn't a timed line (headers, styles, a malformed block) is skipped.
    static func parse(_ contents: String) -> [SubtitleCue] {
        let cues = contents.contains("[Events]") ? parseASS(contents) : blocks(in: contents).compactMap { SubtitleCue(block: $0) }
        return cues.filter { !$0.plainText.isEmpty }.sorted { $0.start < $1.start }
    }

    /// "Dialogue: 0,0:00:01.00,0:00:04.00,Default,,0,0,0,,Text, commas and all"
    private static func parseASS(_ contents: String) -> [SubtitleCue] {
        contents.split(whereSeparator: \.isNewline).compactMap { line in
            guard line.hasPrefix("Dialogue:") else { return nil }
            let fields = line.dropFirst("Dialogue:".count).split(separator: ",", maxSplits: 9, omittingEmptySubsequences: false)
            guard fields.count == 10,
                  let start = milliseconds(fields[1].trimmingCharacters(in: .whitespaces)),
                  let end = milliseconds(fields[2].trimmingCharacters(in: .whitespaces)) else { return nil }
            return SubtitleCue(start: start, end: end, text: String(fields[9]))
        }
    }

    // MARK: Timestamps

    /// "HH:MM:SS,mmm" to milliseconds. Also WebVTT's "MM:SS.mmm" and ASS's "H:MM:SS.cc".
    static func milliseconds(_ text: String) -> Int? {
        let halves = text.split(whereSeparator: { $0 == "," || $0 == "." }).map(String.init)
        guard halves.count == 2, let fraction = Int(halves[1]), (1...3).contains(halves[1].count) else { return nil }
        let clock = halves[0].split(separator: ":").map { Int($0) }
        guard (2...3).contains(clock.count), !clock.contains(nil) else { return nil }
        let seconds = clock.compactMap(\.self).reduce(0) { $0 * 60 + $1 }
        return seconds * 1000 + fraction * [100, 10, 1][halves[1].count - 1]
    }

    static func timestamp(_ milliseconds: Int) -> String {
        String(format: "%02d:%02d:%02d,%03d",
               milliseconds / 3_600_000, milliseconds / 60_000 % 60, milliseconds / 1000 % 60, milliseconds % 1000)
    }
}
