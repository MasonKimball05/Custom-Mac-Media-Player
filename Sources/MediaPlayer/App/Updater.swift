import Sparkle
import SwiftUI

/// Offers and installs new versions of the app, from its GitHub releases. Sparkle does the
/// work: a check once a day, a window with what's new, and the install, which it only does
/// for a download signed with this app's update key and Developer ID.
///
/// Copies built for debugging don't check, so they aren't replaced by a release.
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    private let controller: SPUStandardUpdaterController
    @Published private(set) var canCheck = false

    static var isAvailable: Bool {
        #if DEBUG
        false
        #else
        true
        #endif
    }

    private init() {
        controller = SPUStandardUpdaterController(startingUpdater: Self.isAvailable, updaterDelegate: nil, userDriverDelegate: nil)
        controller.updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
    }

    func check() { controller.checkForUpdates(nil) }

    /// Sparkle remembers both of these itself.
    var checksDaily: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set { objectWillChange.send(); controller.updater.automaticallyChecksForUpdates = newValue }
    }

    var installsAutomatically: Bool {
        get { controller.updater.automaticallyDownloadsUpdates }
        set { objectWillChange.send(); controller.updater.automaticallyDownloadsUpdates = newValue }
    }
}
