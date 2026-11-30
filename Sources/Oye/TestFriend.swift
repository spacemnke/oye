import AppKit
import OyeCore

/// A pretend friend, for trying both sides on one Mac: a second copy of Oye, signed in as a
/// throwaway person and linked to you. Its icons sit in the menu bar beside yours, marked "Test friend".
extension Store {
    var friendIsOpen: Bool { friendCopy?.isRunning == true }

    func openTestFriend() {
        guard !Self.isDemo, !Self.isFriendCopy, me != nil, !friendIsOpen else { return }
        notice = nil
        Task {
            guard let code = await inviteForLinks(), let app = Bundle.main.executableURL else {
                notice = "Couldn't open the test friend."
                return
            }
            let copy = Process()
            copy.executableURL = app
            var environment = ProcessInfo.processInfo.environment
            // Its own name, sign-in and files, and the code that links it to you.
            environment["OYE_PROFILE"] = "friend"
            environment["OYE_FRIEND_OF"] = code
            copy.environment = environment
            copy.terminationHandler = { [weak self] _ in
                Task { @MainActor in self?.objectWillChange.send() }
            }
            do {
                try copy.run()
                friendCopy = copy
                objectWillChange.send()
            } catch {
                notice = "Couldn't open the test friend."
            }
        }
    }

    func closeTestFriend() {
        if friendIsOpen { friendCopy?.terminate() }
        friendCopy = nil
        objectWillChange.send()
    }
}
