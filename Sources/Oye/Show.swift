import AppKit
import AVFoundation
import SwiftUI
import LiveKit
import OyeCore

/// Showing your screen: a screen recording the other person can watch while it's being made.
///
/// You press the screen button and it records, as before. While it records, the picture and your
/// voice also go out on the pair's line. Their Oye asks them "watch now, or later?" and plays
/// nothing until they choose. When you stop, the recording is sent as a video, so it's there for
/// later either way. There's no talking back while it's live: replies happen in the thread.
extension Store {
    // MARK: Your side

    /// Puts the recording that just started on the line as well. If the line can't be opened the
    /// recording carries on regardless, and they get it as a video when you stop.
    func goLive(to id: UUID) {
        guard !Self.isDemo else { return }
        watchedLive = false
        showingTo = id
        talkIdle?.cancel()
        Task {
            do {
                let voice = await AVCaptureDevice.requestAccess(for: .audio)
                try await openLine(to: id)
                guard capture.recording == .screen, showingTo == id else { return }
                try await line.startShowing(frames: recorder.screenFrames, withVoice: voice)
            } catch {
                // Not live, then. The recording carries on and arrives as a video.
                FileHandle.standardError.write(Data("Oye: couldn't show live: \(error)\n".utf8))
                if showingTo == id { showingTo = nil }
            }
        }
    }

    /// The recording stopped, so the live picture does too.
    func endLive() {
        guard showingTo != nil else { return }
        showingTo = nil
        watchedLive = false
        Task {
            await line.stopShowing()
            hangUpSoon()
        }
    }

    // MARK: Their side

    /// What's on the line changed. A screen appearing is an offer; a screen going is the end of it.
    func lineChanged() {
        let offered = line.offersScreen
        if offered, showFrom == nil, let from = hearing {
            showFrom = from
            showBegan = Date()
            watching = false
            talkIdle?.cancel()
            onShowOffered?(from)
        } else if !offered, showFrom != nil {
            endShow()
            hangUpSoon()
        }
        let watching = self.watching
        Task {
            await line.sync(watching: watching)
            // Their voice, once it's actually coming out of this Mac.
            let from = line.hearsVoice && showFrom == nil ? linePartner : nil
            if voiceFrom != from { voiceFrom = from }
            showTick += 1
        }
    }

    /// You chose Watch now.
    func watchNow() {
        guard let from = showFrom else { return }
        watching = true
        onWatch?(from)
        Task {
            await line.sync(watching: true)
            showTick += 1
        }
    }

    /// You closed the window. It's still going, and you can come back to it from their face.
    func stopWatching() {
        guard watching else { return }
        watching = false
        Task {
            await line.sync(watching: false)
            showTick += 1
        }
    }

    /// They stopped showing.
    func endShow() {
        guard showFrom != nil else { return }
        showFrom = nil
        showBegan = nil
        watching = false
        showTick += 1
        onShowEnded?()
    }
}

// MARK: The card that asks

/// "Ines is showing her screen": watch now, or later. Nothing of their screen is shown until you choose.
struct PingView: View {
    @ObservedObject var store: Store
    let personID: UUID
    let later: () -> Void

    private var person: Person? { store.person(personID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                if let person { FaceView(person: person, photo: store.photo(for: person), size: 40) }
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(person?.name ?? "Someone") is showing their screen")
                        .font(Theme.font(15, .semibold))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    Text("Live now")
                        .font(Theme.font(13))
                        .foregroundStyle(Theme.muted)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Button { store.watchNow() } label: {
                    HStack(spacing: 7) {
                        Icon(kind: .play, size: 13)
                        Text("Watch now").font(Theme.font(14, .semibold))
                    }
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(Capsule().fill(Theme.ink))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                Button(action: later) {
                    Text("Later")
                        .font(Theme.font(14, .semibold))
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 18)
                        .frame(height: 44)
                        .background(Capsule().fill(Color.white))
                        .overlay(Capsule().stroke(Theme.line, lineWidth: 1))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .frame(width: 330)
        .background(PanelBack(radius: 28, shadow: 0.16))
        .padding(.horizontal, Theme.shadowRoom)
        .padding(.bottom, Theme.shadowRoom + 30)
        .padding(.top, 4)
        .environment(\.colorScheme, .light)
    }
}

/// The indigo "Live" badge.
struct LivePill: View {
    var body: some View {
        HStack(spacing: 7) {
            Circle().fill(Color.white).frame(width: 7, height: 7)
            Text("Live").font(Theme.font(13, .bold))
        }
        .foregroundStyle(Color.white)
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(Capsule().fill(Theme.accent))
    }
}

// MARK: The window you watch in

/// Their screen, in a window of its own: drag it anywhere, make it as big as you need.
struct ShowView: View {
    @ObservedObject var store: Store
    let personID: UUID
    let line: TalkLine
    let close: () -> Void

    private var person: Person? { store.person(personID) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button(action: close) {
                    Circle().fill(Color(red: 0xCF / 255, green: 0xC9 / 255, blue: 0xC0 / 255)).frame(width: 14, height: 14)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                .help("Close. It carries on, and arrives as a video when they stop.")
                if let person { FaceView(person: person, photo: store.photo(for: person), size: 28) }
                Text(person?.name ?? "Someone")
                    .font(Theme.font(14, .semibold))
                    .foregroundStyle(Theme.ink)
                Text("is showing their screen")
                    .font(Theme.font(14))
                    .foregroundStyle(Theme.muted)
                Spacer(minLength: 8)
                TimelineView(.periodic(from: .now, by: 1)) { moment in
                    Text(Labels.time(moment.date.timeIntervalSince(store.showBegan ?? moment.date)))
                        .font(Theme.font(13))
                        .monospacedDigit()
                        .foregroundStyle(Theme.muted)
                }
                LivePill()
            }
            .padding(.leading, 16)
            .padding(.trailing, 14)
            .frame(height: 52)

            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white)
                // showTick is what tells this to look again for the picture.
                if store.showTick >= 0, let track = line.theirScreen {
                    SwiftUIVideoView(track, layoutMode: .fit)
                } else {
                    Text("Getting the picture")
                        .font(Theme.font(14))
                        .foregroundStyle(Theme.muted)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.line, lineWidth: 1))
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
        }
        .background(ZStack { Frost(); Theme.soft.opacity(0.55) }.ignoresSafeArea())
        .environment(\.colorScheme, .light)
    }
}

/// Opens, keeps and closes the window. It floats over other windows and remembers where you put it.
@MainActor
final class ShowWindow: NSObject, NSWindowDelegate {
    private let store: Store
    private var window: NSWindow?

    init(store: Store) {
        self.store = store
    }

    var isOpen: Bool { window != nil }

    func open(for id: UUID) {
        if let window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let view = ShowView(store: store, personID: id, line: store.line) { [weak self] in self?.window?.close() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 600),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.contentViewController = NSHostingController(rootView: view)
        window.setContentSize(NSSize(width: 880, height: 600))
        window.minSize = NSSize(width: 480, height: 340)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // The top bar is drawn by Oye, with its own close button.
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(kind)?.isHidden = true
        }
        window.isMovableByWindowBackground = true
        window.level = .floating
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        // Frosted like the panels: the material is the window's own background.
        window.isOpaque = false
        window.backgroundColor = .clear
        window.delegate = self
        window.center()
        // Next time it opens where you left it.
        window.setFrameAutosaveName("OyeShow")
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// The show ended.
    func close() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        // Closing it yourself stops the picture coming in; the recording still arrives afterwards.
        store.stopWatching()
    }
}
