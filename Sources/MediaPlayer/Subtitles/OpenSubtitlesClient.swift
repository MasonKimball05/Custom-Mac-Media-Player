import Foundation

/// Searches and downloads from OpenSubtitles.com, the way its terms ask (see "Terms of use
/// for integrators" in its API docs): one API key for the app, never one per user; a credit
/// wherever subtitles are picked; and people who want more than a few downloads a day sign
/// in with their own account.
///
/// Searching is free. Downloading a file costs one of the day's downloads, so it only
/// happens when the user picks a result, never to look at one.
struct OpenSubtitlesClient {
    static let siteURL = URL(string: "https://opensubtitles.com")!

    /// The app's key. It's put in at build time from Local.xcconfig, which isn't in the
    /// (public) repository, so a copy built without one just doesn't offer OpenSubtitles.
    static let appKey: String? = (Bundle.main.object(forInfoDictionaryKey: "OpenSubtitlesAPIKey") as? String)
        .flatMap { $0.isEmpty || $0.hasPrefix("$(") ? nil : $0 }

    static var isConfigured: Bool { appKey != nil }

    /// The user's own account, for more downloads than the few a day anyone gets. The password
    /// is kept (in the Keychain) because a sign-in only lasts a day.
    struct Account: Codable, Equatable {
        let username: String
        let password: String

        private static let keychainAccount = "opensubtitles-account"

        static var saved: Account? {
            Keychain.read(account: keychainAccount).flatMap { try? JSONDecoder().decode(Account.self, from: Data($0.utf8)) }
        }

        func save() -> Bool {
            guard let data = try? JSONEncoder().encode(self) else { return false }
            return Keychain.save(String(decoding: data, as: UTF8.self), account: Self.keychainAccount)
        }

        static func forget() {
            Keychain.delete(account: keychainAccount)
        }
    }

    /// What signing in gives: a token to send with downloads, and the server to send them to
    /// (paying members get a different one).
    struct Login {
        let account: Account
        let token: String
        let base: URL?
        let date = Date()
        /// Tokens last 24 hours. Stop a little early, so one can't run out mid-request.
        var isFresh: Bool { Date().timeIntervalSince(date) < 23 * 3600 }
    }

    /// The current sign-in, shared so each download doesn't sign in again.
    @MainActor private static var login: Login?

    struct Result: Identifiable, Hashable {
        /// What a download asks for.
        let id: Int
        let release: String
        /// The film or episode the site says these subtitles are for.
        let title: String
        let language: String
        let downloads: Int
        /// Made for exactly this file, so the timing is right. Other results can be for a
        /// different cut or release.
        let matchesFile: Bool
        let isHearingImpaired: Bool
        let isMachineTranslated: Bool
    }

    struct Download {
        let text: String
        /// Downloads left today, when the site said.
        let remaining: Int?
    }

    enum Failure: LocalizedError {
        case noKey
        case rejectedKey
        case rejectedLogin
        case quotaUsed(String?)
        case rateLimited
        case offline
        case server(Int)
        case badResponse

        var errorDescription: String? {
            switch self {
            case .noKey: "This copy of Media Player was built without OpenSubtitles."
            case .rejectedKey: "OpenSubtitles turned this app away. Try again later, or check for a newer version."
            case .rejectedLogin: "OpenSubtitles didn\u{2019}t accept that username and password. Use your username, not your email address."
            case .quotaUsed(let message): message ?? "You\u{2019}ve used today\u{2019}s OpenSubtitles downloads. Try again tomorrow."
            case .rateLimited: "OpenSubtitles is asking to slow down. Try again in a moment."
            case .offline: "Can\u{2019}t reach OpenSubtitles. Check your internet connection."
            case .server(let code): "OpenSubtitles returned an error (HTTP \(code))."
            case .badResponse: "OpenSubtitles sent something this app couldn\u{2019}t read."
            }
        }
    }

    var apiBase = URL(string: "https://api.opensubtitles.com/api/v1")!
    var apiKey: String? = appKey
    var session = URLSession(configuration: .ephemeral)

    // MARK: Search

    /// Subtitles for a film or episode, best first. `hash` is the file's fingerprint
    /// (`MovieHash`), which finds subtitles made for that exact file whatever its name.
    func search(_ guess: MediaGuess, hash: String?, languages: [String]) async throws -> [Result] {
        var found: [Result] = []
        if let hash {
            found = try await search(["moviehash": hash, "languages": languages.joined(separator: ",")])
                .filter(\.matchesFile)
        }
        var query = ["query": guess.title, "languages": languages.joined(separator: ",")]
        if let season = guess.season { query["season_number"] = String(season) }
        if let episode = guess.episode { query["episode_number"] = String(episode) }
        // An episode's year is when it aired, and file names usually carry the show's.
        if guess.season == nil, let year = guess.year { query["year"] = String(year) }
        found += try await search(query)

        var seen = Set<Int>()
        return found.filter { seen.insert($0.id).inserted }
            .sorted { ($0.matchesFile ? 1 : 0, $0.isMachineTranslated ? 0 : 1, $0.downloads) > ($1.matchesFile ? 1 : 0, $1.isMachineTranslated ? 0 : 1, $1.downloads) }
    }

    private func search(_ query: [String: String]) async throws -> [Result] {
        try Self.results(from: await send("GET", "subtitles", query: query))
    }

    static func results(from data: Data) throws -> [Result] {
        struct Envelope: Decodable { let data: [Lenient<Entry>]? }
        struct Entry: Decodable { let attributes: Attributes }
        struct Attributes: Decodable {
            struct File: Decodable { let file_id: Int; let file_name: String? }
            struct Feature: Decodable { let title: String?; let movie_name: String?; let parent_title: String?; let year: Int? }
            let language: String?
            let release: String?
            let download_count: Int?
            let moviehash_match: Bool?
            let hearing_impaired: Bool?
            let ai_translated: Bool?
            let machine_translated: Bool?
            let feature_details: Feature?
            let files: [File]?
        }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else { throw Failure.badResponse }
        return (envelope.data ?? []).compactMap { entry -> Result? in
            // Subtitles split across several files are for films split the same way (old
            // two-CD rips), so one of them alone wouldn't cover the whole video.
            guard let attributes = entry.value?.attributes, let files = attributes.files, files.count == 1 else { return nil }
            let feature = attributes.feature_details
            return Result(
                id: files[0].file_id,
                release: attributes.release.flatMap { $0.isEmpty ? nil : $0 } ?? files[0].file_name ?? "Untitled",
                title: feature?.movie_name ?? feature?.title ?? "",
                language: attributes.language ?? "",
                downloads: attributes.download_count ?? 0,
                matchesFile: attributes.moviehash_match ?? false,
                isHearingImpaired: attributes.hearing_impaired ?? false,
                isMachineTranslated: (attributes.ai_translated ?? false) || (attributes.machine_translated ?? false)
            )
        }
    }

    // MARK: Download

    func download(_ result: Result) async throws -> Download {
        struct Link: Decodable { let link: String; let remaining: Int? }
        let body = try JSONSerialization.data(withJSONObject: ["file_id": result.id, "sub_format": "srt"])
        let data = try await sendForDownload(body)
        guard let link = try? JSONDecoder().decode(Link.self, from: data),
              let url = URL(string: link.link), url.scheme == "https" || url.host == apiBase.host else { throw Failure.badResponse }
        let file = try await fetch(URLRequest(url: url))
        guard let text = SubtitleCue.decode(file), !SubtitleCue.parse(text).isEmpty else { throw Failure.badResponse }
        return Download(text: text, remaining: link.remaining)
    }

    /// Asks for a download on the user's own account if they've signed in, or as one of the
    /// few a day anyone gets.
    private func sendForDownload(_ body: Data) async throws -> Data {
        guard let account = Account.saved else {
            do {
                return try await send("POST", "download", body: body)
            } catch Failure.quotaUsed {
                throw Failure.quotaUsed("That\u{2019}s all the downloads OpenSubtitles gives today without an account. For more, sign in to a free one in Settings \u{2192} Subtitles.")
            }
        }
        let current = await Self.login
        if let current, current.account == account, current.isFresh {
            do {
                return try await send("POST", "download", body: body, login: current)
            } catch Failure.rejectedKey {  // It ended early: sign in again, once.
            } catch Failure.server(500) {  // Their documented answer to a token they don't know.
            }
        }
        return try await send("POST", "download", body: body, login: try await signIn(account))
    }

    // MARK: Account

    /// Checks an account with OpenSubtitles and uses it for downloads from here on.
    @discardableResult
    func signIn(_ account: Account) async throws -> Login {
        struct Reply: Decodable { let token: String?; let base_url: String? }
        let body = try JSONEncoder().encode(account)
        let data: Data
        do {
            data = try await send("POST", "login", body: body)
        } catch Failure.rejectedKey {
            throw Failure.rejectedLogin
        } catch Failure.server(400) {
            throw Failure.rejectedLogin
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data), let token = reply.token else { throw Failure.badResponse }
        // Only ever send the token to OpenSubtitles itself, whatever the reply says.
        let host = reply.base_url.flatMap { $0.hasSuffix(".opensubtitles.com") && !$0.contains("/") ? $0 : nil }
        let login = Login(account: account, token: token, base: host.flatMap { URL(string: "https://\($0)/api/v1") })
        await MainActor.run { Self.login = login }
        return login
    }

    // MARK: Requests

    private func send(_ method: String, _ path: String, query: [String: String] = [:], body: Data? = nil, login: Login? = nil) async throws -> Data {
        guard let apiKey, !apiKey.isEmpty else { throw Failure.noKey }
        guard var components = URLComponents(url: (login?.base ?? apiBase).appendingPathComponent(path), resolvingAgainstBaseURL: false) else { throw Failure.badResponse }
        if !query.isEmpty {
            // Sorted and lowercased is the form the API asks for; it redirects anything else.
            components.queryItems = query.filter { !$0.value.isEmpty }.sorted { $0.key < $1.key }
                .map { URLQueryItem(name: $0.key, value: $0.value.lowercased()) }
            // "+" is legal in a query as-is, but servers read it as a space.
            components.percentEncodedQuery = components.percentEncodedQuery?
                .replacingOccurrences(of: "+", with: "%2B").replacingOccurrences(of: "%20", with: "+")
        }
        guard let url = components.url else { throw Failure.badResponse }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = method
        request.httpBody = body
        request.setValue(apiKey, forHTTPHeaderField: "Api-Key")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let login { request.setValue("Bearer \(login.token)", forHTTPHeaderField: "Authorization") }
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return try await fetch(request)
    }

    private func fetch(_ request: URLRequest) async throws -> Data {
        var request = request
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        request.setValue("Custom Mac Media Player v\(version)", forHTTPHeaderField: "User-Agent")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is URLError {
            throw Failure.offline
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw Failure.badResponse }
        switch status {
        case 200..<300: return data
        case 401, 403: throw Failure.rejectedKey
        case 406: throw Failure.quotaUsed((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String)
        case 429: throw Failure.rateLimited
        default: throw Failure.server(status)
        }
    }
}

/// Decodes to nil instead of failing, so one odd record doesn't lose a whole list.
private struct Lenient<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

/// OpenSubtitles' file fingerprint: the size plus the sum of the first and last 64 KB read
/// as little-endian 64-bit numbers, wrapping around, as 16 hex digits.
enum MovieHash {
    private static let chunk = 65536

    static func compute(size: UInt64, head: Data, tail: Data) -> String {
        var hash = size
        for data in [head, tail] {
            data.withUnsafeBytes { bytes in
                for offset in stride(from: 0, to: bytes.count - 7, by: 8) {
                    hash &+= UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
                }
            }
        }
        return String(format: "%016llx", hash)
    }

    /// nil for files too small to fingerprint (under 128 KB) or that can't be read. `url` can
    /// be a library file's stream link: the server sends just the two ends.
    static func of(_ url: URL) async -> String? {
        url.isFileURL ? ofFile(url) : await ofStream(url)
    }

    private static func ofFile(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size >= UInt64(chunk * 2),
              (try? handle.seek(toOffset: 0)) != nil, let head = try? handle.read(upToCount: chunk), head.count == chunk,
              (try? handle.seek(toOffset: size - UInt64(chunk))) != nil, let tail = try? handle.read(upToCount: chunk), tail.count == chunk
        else { return nil }
        return compute(size: size, head: head, tail: tail)
    }

    private static func ofStream(_ url: URL) async -> String? {
        guard let (head, size) = await bytes(0...(UInt64(chunk) - 1), of: url), size >= UInt64(chunk * 2),
              let (tail, _) = await bytes((size - UInt64(chunk))...(size - 1), of: url) else { return nil }
        return compute(size: size, head: head, tail: tail)
    }

    private static func bytes(_ range: ClosedRange<UInt64>, of url: URL) async -> (Data, total: UInt64)? {
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        // Streamed, not loaded whole: a server that ignores Range answers 200 with the entire
        // file, and checking the status first means never downloading a film to hash it.
        guard let (stream, response) = try? await URLSession.shared.bytes(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 206,
              let total = http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap({ UInt64($0) })
        else { return nil }
        var data = Data()
        data.reserveCapacity(chunk)
        do {
            for try await byte in stream { data.append(byte) }
        } catch { return nil }
        return data.count == chunk ? (data, total) : nil
    }
}
