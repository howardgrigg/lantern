import Foundation
import Observation
import Sparkle

/// Software updates through Sparkle. The feed is the appcast.xml attached to
/// the latest GitHub release (SUFeedURL in Info.plist, set in project.yml).
///
/// Lantern never checks for, or offers, an update while it's going live, live
/// or ending a stream: nobody should see an update prompt on a Sunday morning
/// mid-service. Sparkle's Install and Relaunch quits the app the ordinary way,
/// so the typed END confirmation would still guard a stream in any case.
@MainActor
@Observable
final class Updater: NSObject {
    /// True while a stream is going, live or ending. Set by the app.
    @ObservationIgnored var isBusy: () -> Bool = { false }

    private(set) var canCheckForUpdates = false
    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observation: NSKeyValueObservation?

    /// Missing feed or key (a developer build without SPARKLE_PUBLIC_KEY set)
    /// leaves updates off rather than letting Sparkle show an error.
    var isConfigured: Bool {
        let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? ""
        let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String ?? ""
        return !key.isEmpty && !feed.isEmpty
    }

    func start() {
        guard controller == nil, isConfigured else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
        self.controller = controller
        observation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            // Sparkle changes this on the main thread.
            MainActor.assumeIsolated { self?.canCheckForUpdates = updater.canCheckForUpdates }
        }
    }

    func checkForUpdates() {
        guard !isBusy() else { return }
        controller?.checkForUpdates(nil)
    }

    var automaticallyChecks: Bool {
        get {
            access(keyPath: \.automaticallyChecks)
            return controller?.updater.automaticallyChecksForUpdates ?? false
        }
        set {
            withMutation(keyPath: \.automaticallyChecks) {
                controller?.updater.automaticallyChecksForUpdates = newValue
            }
        }
    }

    var lastChecked: Date? {
        access(keyPath: \.canCheckForUpdates)
        return controller?.updater.lastUpdateCheckDate
    }
}

extension Updater: SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        #if DEBUG
        // A Debug build in DerivedData isn't something to replace in the
        // background; Check for Updates… still works for testing.
        if updateCheck == .updatesInBackground { throw Refusal.debugBuild }
        #endif
        if isBusy() { throw Refusal.live }
    }

    enum Refusal: LocalizedError {
        case live, debugBuild
        var errorDescription: String? {
            switch self {
            case .live: "Lantern doesn't check for updates while it's live."
            case .debugBuild: "Debug builds don't check for updates in the background."
            }
        }
    }
}
