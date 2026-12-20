import Foundation

/// What a file's name says it is, as far as subtitle sites care: "The.Matrix.1999.1080p.mkv"
/// is The Matrix (1999), "Show - S02E05 - Title" is season 2, episode 5 of Show.
struct MediaGuess: Equatable {
    var title: String
    var year: Int?
    var season: Int?
    var episode: Int?
    /// The video's ID when the name ends the way yt-dlp names downloads: "Title [dQw4w9WgXcQ]".
    var youTubeID: String?

    init(title: String, year: Int? = nil, season: Int? = nil, episode: Int? = nil) {
        self.title = title
        self.year = year
        self.season = season
        self.episode = episode
    }

    /// `name` is the file's name without its extension.
    init(fileName name: String) {
        // The optional number is this app's own suffix for a second copy ("… [id] 2").
        if let match = name.firstMatch(of: #/\s*\[([A-Za-z0-9_-]{11})\](?: \d+)?$/#) {
            self.init(title: String(name[..<match.range.lowerBound]))
            youTubeID = String(match.output.1)
            return
        }

        let spaced = name.replacing(#/[._]+/#, with: " ")
        self.init(title: spaced)
        // The title is whatever comes before the first thing that clearly isn't title.
        var titleEnd = spaced.endIndex

        if let match = spaced.firstMatch(of: #/(?i)\bs(\d{1,2})\s?e(\d{1,3})\b/#) ?? spaced.firstMatch(of: #/(?i)\b(\d{1,2})x(\d{2,3})\b/#) {
            season = Int(match.output.1)
            episode = Int(match.output.2)
            titleEnd = min(titleEnd, match.range.lowerBound)
        }
        // The last year, so "2001 A Space Odyssey 1968" is from 1968; and never one the name
        // starts with, since that's the title ("1917 2019").
        if let match = spaced.matches(of: #/\b(19\d\d|20\d\d)\b/#).last(where: { $0.range.lowerBound > spaced.startIndex }),
           match.range.lowerBound < titleEnd || season == nil {
            year = Int(match.output.1)
            titleEnd = min(titleEnd, match.range.lowerBound)
        }
        if let match = spaced.firstMatch(of: #/(?i)\b(?:\d{3,4}p|4k|uhd|blu-?ray|b[rd]rip|web-?(?:dl|rip)|hdtv|dvd(?:rip)?|x26[45]|h ?26[45]|hevc|remux|proper|extended|unrated)\b/#),
           match.range.lowerBound > spaced.startIndex {
            titleEnd = min(titleEnd, match.range.lowerBound)
        }

        let trimmed = spaced[..<titleEnd].trimmingCharacters(in: CharacterSet(charactersIn: " -([{"))
        if !trimmed.isEmpty { title = trimmed }
    }

    /// "The Matrix (1999)", "Show, season 2 episode 5".
    var description: String {
        if let season, let episode { return "\(title), season \(season) episode \(episode)" }
        if let year { return "\(title) (\(year))" }
        return title
    }
}
