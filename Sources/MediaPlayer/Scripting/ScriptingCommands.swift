import AppKit
import Combine

/// Lets other apps and scripts see and control what's playing (my launcher, Hop, shows it),
/// through the commands in MediaPlayer.sdef. macOS asks the user before letting an app send
/// any, and answers hold titles and times, never a path, a library address, or a stream's URL.
///
/// These answer the Apple events directly instead of going through NSScriptCommand: every
/// value is text, and the answers are put together by hand, so what's sent is exactly this.
@MainActor
final class ScriptingCommands: NSObject {
    private struct Failure: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    private static let suite = code("MdPl")
    private static let commands = ["NwPl", "PlPs", "NxMd", "PvMd", "SkMd", "ShMd", "RpMd", "CvMd", "RcMd", "LsPl", "OpMd"]

    private unowned let player: PlayerViewModel
    private var modelChanges: AnyCancellable?

    init(player: PlayerViewModel) {
        self.player = player
        super.init()
        // Cocoa takes these commands too when it reads the dictionary, and answers with
        // nothing. Have it do that now, so the handlers below replace its own.
        _ = NSScriptSuiteRegistry.shared()
        for command in Self.commands {
            NSAppleEventManager.shared().setEventHandler(
                self, andSelector: #selector(handle(_:reply:)), forEventClass: Self.suite, andEventID: Self.code(command)
            )
        }
        // The clock isn't part of the view model's own changes, so this stays quiet while
        // something just plays.
        modelChanges = player.objectWillChange.sink { [weak self] in self?.checkForChanges() }
        lastAnnounced = nowPlaying
    }

    // MARK: Answering

    @objc private func handle(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        do {
            if let answer = try answer(to: event) {
                reply.setParam(answer, forKeyword: AEKeyword(keyDirectObject))
            }
        } catch {
            Self.refuse(error, in: reply)
        }
    }

    private func answer(to event: NSAppleEventDescriptor) throws -> NSAppleEventDescriptor? {
        let id = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue
        func parameter(_ name: String) -> String? { event.paramDescriptor(forKeyword: Self.code(name))?.stringValue }

        switch event.eventID {
        case Self.code("NwPl"): return Self.list(nowPlaying.map { [$0.merging(["Epos": Self.number(player.currentTime)]) { $1 }] } ?? [])
        case Self.code("RcMd"): return Self.list(recentMedia)
        case Self.code("LsPl"): return Self.list(savedPlaylists)
        case Self.code("OpMd"): try open(id, shuffled: parameter("Eshf").map { $0 == "on" })
        default:
            // Everything else is about what's playing, which may have moved on since it was asked.
            guard let item = player.currentItem, item.id.uuidString == id else { throw Failure("That isn\u{2019}t playing anymore.") }
            if event.eventID == Self.code("CvMd") {
                sendPicture(of: item)
            } else {
                try control(event.eventID, to: parameter("Eato"))
            }
        }
        return nil
    }

    private func control(_ command: AEEventID, to value: String?) throws {
        switch command {
        case Self.code("PlPs"):
            player.togglePlayPause()
        case Self.code("NxMd"):
            guard player.hasNext else { throw Failure("There\u{2019}s nothing after this.") }
            player.playNext()
        case Self.code("PvMd"):
            player.playPrevious()
        case Self.code("SkMd"):
            guard let seconds = value.flatMap(Double.init), seconds.isFinite else { throw Failure("That isn\u{2019}t a time.") }
            guard player.canSeek else { throw Failure("This can\u{2019}t be skipped through right now.") }
            player.seek(to: seconds)
        case Self.code("ShMd"):
            guard let value, ["on", "off"].contains(value) else { throw Failure("Shuffle can be on or off.") }
            player.isShuffled = value == "on"
        case Self.code("RpMd"):
            guard let mode = value.flatMap(RepeatMode.init) else { throw Failure("Repeat can be off, all, or one.") }
            player.repeatMode = mode
        default:
            throw Failure("Media Player doesn\u{2019}t know that command.")
        }
    }

    private func open(_ id: String?, shuffled: Bool?) throws {
        if let recent = player.recentFiles.first(where: { $0.id.uuidString == id }) {
            guard player.isAvailable(recent) else { throw Failure("\u{201C}\(recent.publicTitle)\u{201D} isn\u{2019}t available anymore.") }
            player.openRecentFile(recent)
        } else if let saved = player.savedPlaylists.first(where: { $0.id.uuidString == id }) {
            guard player.playSavedPlaylist(saved, shuffled: shuffled) else {
                throw Failure("Nothing in \u{201C}\(saved.name)\u{201D} is available anymore.")
            }
        } else {
            throw Failure("Media Player doesn\u{2019}t have that anymore.")
        }
        NotificationCenter.default.post(name: .showPlayer, object: nil)
    }

    /// A frame can take a while to read, so the answer comes later. Whatever is found after
    /// the asker has been told there's nothing is kept for the next time.
    private func sendPicture(of item: MediaItem) {
        let manager = NSAppleEventManager.shared()
        guard let suspended = manager.suspendCurrentAppleEvent() else { return }
        var isAnswered = false
        func answer(_ picture: Data?) {
            guard !isAnswered else { return }
            isAnswered = true
            let reply = manager.replyAppleEvent(forSuspensionID: suspended)
            if let picture, let descriptor = NSAppleEventDescriptor(descriptorType: Self.code("JPEG"), data: picture) {
                reply.setParam(descriptor, forKeyword: AEKeyword(keyDirectObject))
            } else {
                Self.refuse(Failure("There\u{2019}s no picture for this."), in: reply)
            }
            manager.resume(withSuspensionID: suspended)
        }
        Task { answer(await player.picture(of: item)) }
        Task {
            try? await Task.sleep(for: .seconds(7))
            answer(nil)
        }
    }

    // MARK: What the answers say

    /// Without the position, which the answer adds: it's the one thing that changes by itself.
    private var nowPlaying: [String: String]? {
        guard let item = player.currentItem else { return nil }
        var info = [
            "ID  ": item.id.uuidString,
            "Ettl": item.publicTitle,
            "Esta": player.isPlaying ? "playing" : "paused",
            "Erat": Self.number(Double(player.playbackRate)),
            "Eshf": player.isShuffled ? "on" : "off",
            "Erpt": player.repeatMode.rawValue,
        ]
        info["Eart"] = player.tags.artist
        info["Ealb"] = player.tags.album
        info["Edur"] = player.duration > 0 ? Self.number(player.duration) : item.duration.map(Self.number)
        info["Ekin"] = player.currentItemIsVideo.map { $0 ? "video" : "audio" }
        info["Ecan"] = [("toggle", true), ("next", player.hasNext), ("previous", true), ("seek", player.canSeek)]
            .filter(\.1).map(\.0).joined(separator: " ")
        return info
    }

    private var recentMedia: [[String: String]] {
        let positions = Dictionary(player.continueWatchingEntries().map { ($0.file.id, $0.position) }, uniquingKeysWith: { first, _ in first })
        return player.recentFiles.filter(player.isAvailable).map { recent in
            var info = ["ID  ": recent.id.uuidString, "Ettl": recent.publicTitle]
            info["Epos"] = positions[recent.id].map(Self.number)
            info["Edur"] = recent.duration.map(Self.number)
            info["Ekin"] = URL(string: recent.urlString).flatMap(MediaFormat.isVideo).map { $0 ? "video" : "audio" }
            return info
        }
    }

    private var savedPlaylists: [[String: String]] {
        player.savedPlaylists.map { ["ID  ": $0.id.uuidString, "Ettl": $0.name, "Ecnt": String($0.entries.count)] }
    }

    // MARK: Saying that something changed

    private var lastAnnounced: [String: String]?
    private var isCheckPending = false
    private var didSeek = false

    /// Other apps hear that something changed, but not what: anyone can listen for this.
    private static let changed = Notification.Name((Bundle.main.bundleIdentifier ?? "com.masonkimball.MediaPlayer") + ".media-changed")

    /// A seek leaves everything the same but the position.
    func playerDidSeek() {
        didSeek = true
        checkForChanges()
    }

    /// Shortly afterwards, since one action changes several things (and the view model says
    /// so just before they do). Dragging the scrubber seeks constantly.
    private func checkForChanges() {
        guard !isCheckPending else { return }
        isCheckPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            isCheckPending = false
            let now = nowPlaying
            guard didSeek || now != lastAnnounced else { return }
            didSeek = false
            lastAnnounced = now
            DistributedNotificationCenter.default().postNotificationName(Self.changed, object: nil, userInfo: nil, deliverImmediately: true)
        }
    }

    // MARK: Apple event pieces

    private static func code(_ text: String) -> FourCharCode { text.utf8.reduce(0) { $0 << 8 | FourCharCode($1) } }

    /// Always with a ".", whatever the Mac's region.
    private static func number(_ value: Double) -> String { String((value * 1000).rounded() / 1000) }

    private static func list(_ records: [[String: String]]) -> NSAppleEventDescriptor {
        let list = NSAppleEventDescriptor.list()
        for values in records {
            let record = NSAppleEventDescriptor.record()
            for (key, value) in values { record.setDescriptor(NSAppleEventDescriptor(string: value), forKeyword: code(key)) }
            list.insert(record, at: 0) // 0 is the end
        }
        return list
    }

    private static func refuse(_ error: Error, in reply: NSAppleEventDescriptor) {
        // Nobody's waiting for an answer.
        guard reply.descriptorType != DescType(typeNull) else { return }
        reply.setParam(NSAppleEventDescriptor(int32: Int32(errAEEventFailed)), forKeyword: AEKeyword(keyErrorNumber))
        reply.setParam(NSAppleEventDescriptor(string: (error as? Failure)?.message ?? error.localizedDescription), forKeyword: AEKeyword(keyErrorString))
    }
}

extension Notification.Name {
    /// Bring the window forward, with the player showing instead of Home.
    static let showPlayer = Notification.Name("showPlayer")
}
