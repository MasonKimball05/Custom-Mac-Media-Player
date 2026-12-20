import SwiftUI

/// The languages subtitles can be searched in, by the codes OpenSubtitles uses.
enum SubtitleLanguage {
    static let codes = ["ar", "bg", "cs", "da", "de", "el", "en", "es", "et", "fa", "fi", "fr", "he", "hi", "hr", "hu", "id",
                        "it", "ja", "ko", "lt", "lv", "nl", "no", "pl", "pt-br", "pt-pt", "ro", "ru", "sk", "sl", "sr", "sv",
                        "th", "tr", "uk", "vi", "zh-cn", "zh-tw"]

    static var systemCode: String {
        let language = Locale.current.language.languageCode?.identifier ?? "en"
        let region = Locale.current.region?.identifier.lowercased() ?? ""
        return [language, "\(language)-\(region)"].first(where: codes.contains)
            ?? codes.first { $0.hasPrefix(language + "-") } ?? "en"
    }

    static func name(_ code: String) -> String {
        Locale.current.localizedString(forIdentifier: code) ?? code
    }

    /// Whether a site's own code for a track ("en-US", "en-orig") is this language.
    static func matches(_ siteCode: String, _ code: String) -> Bool {
        siteCode.lowercased().split(separator: "-").first == code.split(separator: "-").first
    }
}

struct SubtitleLanguagePicker: View {
    @Binding var selection: String

    var body: some View {
        Picker("Language", selection: $selection) {
            ForEach(SubtitleLanguage.codes.map { ($0, SubtitleLanguage.name($0)) }.sorted { $0.1 < $1.1 }, id: \.0) { code, name in
                Text(name).tag(code)
            }
        }
    }
}
