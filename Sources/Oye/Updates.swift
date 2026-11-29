import AppKit
import Sparkle

/// Keeps Oye up to date with Sparkle: checks the update feed at launch and every six hours (and on
/// request), and offers each new build. Updates are signed; Oye only installs ones signed with the
/// key in Info.plist (SUPublicEDKey), which the build puts there. A build without that key, such
/// as one made on your own Mac, doesn't update itself.
@MainActor
final class Updates: NSObject, SPUStandardUserDriverDelegate {
    private var controller: SPUStandardUpdaterController?

    /// Whether this build knows which updates to trust.
    static var canUpdate: Bool {
        let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String
        return !(key ?? "").isEmpty
    }

    /// "0.1.42", as people see it.
    static var version: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? ""
    }

    func start() {
        guard Self.canUpdate, controller == nil else { return }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: self)
    }

    func checkForUpdates() {
        NSApp.activate(ignoringOtherApps: true)
        controller?.checkForUpdates(nil)
    }

    // Oye lives in the menu bar and is rarely the app in front, so when a scheduled check finds an
    // update, bring Oye forward and show it rather than leaving the window behind other apps.
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        true
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        guard handleShowingUpdate else { return }
        Task { @MainActor in NSApp.activate(ignoringOtherApps: true) }
    }
}
