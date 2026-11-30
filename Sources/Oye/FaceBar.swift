import AppKit
import SwiftUI
import Combine
import OyeCore

/// The menu bar: the row of faces (one item, so they can overlap as designed) and, a little apart
/// at the end, your own. Clicking a face opens its panel underneath; yours opens Oye's.
@MainActor
final class FaceBar: NSObject, NSWindowDelegate {
    private let store: Store
    private var home: NSStatusItem?
    private var strip: NSStatusItem?
    private var panel: FloatingPanel?
    private var sizeWatch: NSKeyValueObservation?
    private var outsideClicks: Any?
    private var keys: Any?
    /// Whose panel is open. Nil with a panel showing means Oye's own.
    private var openPerson: UUID?
    /// The panel showing is the list behind "+N".
    private var moreOpen = false
    /// The point the open panel hangs from: the middle of its face, at the bottom of the menu bar.
    private var anchor = NSPoint.zero
    private var watching: Set<AnyCancellable> = []

    init(store: Store) {
        self.store = store
    }

    func install() {
        // Your own face is made first so it sits to the right of the others.
        let home = NSStatusBar.system.statusItem(withLength: 28)
        home.button?.image = Avatar.selfImage(nil, photo: nil, ringed: false)
        home.button?.toolTip = "Oye"
        home.button?.setAccessibilityLabel("Oye")
        home.button?.target = self
        home.button?.action = #selector(homeClicked(_:))
        self.home = home
        restHome()
        // A file dropped on your own face becomes a link for anyone.
        if let button = home.button {
            let catcher = DropCatcher(frame: button.bounds)
            catcher.autoresizingMask = [.width, .height]
            catcher.dropped = { [weak self] urls, _ in
                self?.closeTray()
                self?.droppedOnHome(urls)
            }
            button.addSubview(catcher)
        }

        let strip = NSStatusBar.system.statusItem(withLength: 0)
        strip.button?.imagePosition = .imageOnly
        strip.button?.target = self
        strip.button?.action = #selector(stripClicked(_:))
        strip.button?.setAccessibilityLabel("Your people")
        self.strip = strip
        // Files dragged onto the row are sent to whoever's face they land on.
        if let button = strip.button {
            let catcher = DropCatcher(frame: button.bounds)
            catcher.autoresizingMask = [.width, .height]
            catcher.dropped = { [weak self] urls, x in
                self?.closeTray()
                self?.dropped(urls, at: x)
            }
            button.addSubview(catcher)
        }

        // Any change to people, threads or the clock redraws the faces.
        store.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &watching)
        refresh()
        watchDrags()
    }

    /// Who has a face in the menu bar right now, and who is behind "+N". `pin` always gets a face.
    private func lineup(pinning pin: UUID?) -> (strip: FaceStrip, more: [Person]) {
        let store = self.store
        let split = Lineup.split(store.people, most: FaceStrip.most) { person in
            Lineup.Standing(
                pinned: person.id == pin || store.talkingTo == person.id || store.voiceFrom == person.id,
                unread: store.unread(from: person.id) > 0,
                here: store.isHere(person),
                last: store.conversations.thread(with: person.id).last?.createdAt
            )
        }
        var ringed = panel == nil ? nil : openPerson
        if case .person(let id) = dropTarget { ringed = id }
        let strip = FaceStrip(people: split.shown, open: ringed, more: split.more.count,
                              moreUnread: split.more.contains { store.unread(from: $0.id) > 0 })
        return (strip, split.more)
    }

    private var faces: FaceStrip { lineup(pinning: panel == nil ? nil : openPerson).strip }

    private func refresh() {
        guard let strip else { return }
        followScreenRecording()
        let faces = self.faces
        let store = self.store
        strip.length = faces.width
        strip.isVisible = !faces.people.isEmpty
        strip.button?.image = faces.image(
            photo: { store.photo(for: $0) },
            here: { store.isHere($0) },
            unread: { store.unread(from: $0.id) > 0 },
            live: { store.talkingTo == $0.id || store.voiceFrom == $0.id || store.showFrom == $0.id || store.showingTo == $0.id }
        )
        if !screenRecording {
            let me = store.needsSignIn ? nil : store.me
            let homeOpen = panel != nil && openPerson == nil && !moreOpen && !pingOpen
            home?.button?.image = Avatar.selfImage(me, photo: me.flatMap { store.photo(for: $0) }, ringed: homeOpen || dropTarget == .anyone)
        }
        let waiting = faces.people.filter { store.unread(from: $0.id) > 0 }.map(\.name)
        strip.button?.toolTip = waiting.isEmpty ? "Your people" : "New from " + waiting.joined(separator: ", ")
    }

    // MARK: Screen recording

    private var screenRecording = false

    /// The panel gets out of the way while the screen records, and Oye's icon becomes the stop
    /// button with the time. Stopping brings the panel back to look at the recording.
    private func followScreenRecording() {
        let now = store.capture.recording == .screen
        if now {
            if !screenRecording {
                screenRecording = true
                if panel != nil { close() }
                closeTray()
                home?.button?.title = ""
                home?.button?.imagePosition = .imageOnly
                home?.length = NSStatusItem.variableLength
                home?.button?.toolTip = "Stop showing your screen"
            }
            home?.button?.image = Avatar.stopPill(Labels.time(store.capture.elapsed(now: store.captureNow)))
        } else if screenRecording {
            screenRecording = false
            restHome()
            // It's on its way to them: open the thread, where it shows as sending and then as a video.
            if let id = store.capture.target, panel == nil {
                DispatchQueue.main.async { [weak self] in self?.showChat(id) }
            }
        }
    }

    /// Your face as it normally is. The pretend friend's copy says so beside it, to tell the two apart.
    private func restHome() {
        if Store.isFriendCopy {
            home?.button?.title = " Test friend"
            home?.button?.imagePosition = .imageLeading
            home?.length = NSStatusItem.variableLength
            home?.button?.toolTip = "The test friend's Oye"
        } else {
            home?.button?.title = ""
            home?.button?.imagePosition = .imageOnly
            home?.length = 28
            home?.button?.toolTip = "Oye"
        }
        refresh()
    }

    // MARK: The drop tray

    /// Where a dragged file would land.
    enum DropTarget: Equatable { case person(UUID), anyone }

    private var dragWatch: Any?
    private var dragTimer: Timer?
    /// The drag that last ended, so a finished one isn't taken for a new one.
    private var dragSeen = NSPasteboard(name: .drag).changeCount
    private var tray: FloatingPanel?
    private let trayModel = TrayModel()
    private var dropTarget: DropTarget?

    /// Watches for files being dragged anywhere on the Mac: bring one near the faces and the tray
    /// opens under them.
    private func watchDrags() {
        dragWatch = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] event in
            let ended = event.type == .leftMouseUp
            Task { @MainActor in
                if ended { self?.dragEnded() } else { self?.dragMoved() }
            }
        }
        // macOS doesn't always pass on the movement of a drag that began in another app, so Oye
        // also looks for itself, ten times a second, whenever the mouse button is down.
        dragTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if NSEvent.pressedMouseButtons & 1 == 1 {
                    self.dragMoved()
                } else if self.tray != nil, !self.dragEnding {
                    self.dragEnded()
                } else if self.tray == nil {
                    self.dragSeen = NSPasteboard(name: .drag).changeCount
                }
            }
        }
    }

    private var dragEnding = false

    /// The faces and your own, as one rectangle on the screen.
    private func rowSpan() -> NSRect? {
        func onScreen(_ button: NSStatusBarButton?) -> NSRect? {
            guard let button, let window = button.window, window.isVisible else { return nil }
            return window.convertToScreen(button.convert(button.bounds, to: nil))
        }
        guard let mine = onScreen(home?.button) else { return nil }
        guard strip?.isVisible == true, let theirs = onScreen(strip?.button) else { return mine }
        return mine.union(theirs)
    }

    private func dragMoved() {
        dragFollowed(mouse: NSEvent.mouseLocation)
    }

    /// The whole of following a drag, given where the pointer is. Apart from the pointer it reads
    /// only the drag pasteboard, so the live check can walk a pretend drag through it.
    func dragFollowed(mouse: NSPoint) {
        guard store.me != nil, !store.needsSignIn, store.capture.recording != .screen else { return }
        let board = NSPasteboard(name: .drag)
        let carriesFiles = board.types?.contains(where: { $0 == .fileURL || $0.rawValue == "NSFilenamesPboardType" }) == true
        guard board.changeCount != dragSeen, carriesFiles, let span = rowSpan() else { return }
        if let tray {
            // Carried well away again: the tray goes.
            let shown = tray.frame.insetBy(dx: Theme.shadowRoom, dy: 0)
            if mouse.y < tray.frame.minY + 40 || mouse.x < shown.minX - 120 || mouse.x > shown.maxX + 120 {
                closeTray()
            } else {
                aim(mouse, span: span, tray: shown)
            }
            return
        }
        // Near the faces: in the top part of the screen, within reach of the row.
        guard mouse.y > span.minY - 150, mouse.x > span.minX - 320, mouse.x < span.maxX + 320 else { return }
        let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        trayModel.file = files.count > 1 ? "\(files.count) files" : files.first?.lastPathComponent ?? "File"
        openTray(under: span)
        if let tray { aim(mouse, span: span, tray: tray.frame.insetBy(dx: Theme.shadowRoom, dy: 0)) }
    }

    /// Slide left or right and the face above takes the ring. In the menu bar itself it's the face
    /// you're on; under it, the tray is split into a slice per face, with yours (a link) last.
    private func aim(_ mouse: NSPoint, span: NSRect, tray shown: NSRect) {
        let people = faces.people
        var target: DropTarget = .anyone
        if mouse.y >= span.minY, let button = strip?.button, let window = button.window, strip?.isVisible == true {
            let x = button.convert(window.convertPoint(fromScreen: mouse), from: nil).x
            if x >= 0, x <= button.bounds.width, let person = faces.person(at: x) { target = .person(person.id) }
        } else if mouse.y < span.minY, !people.isEmpty {
            let slice = shown.width / CGFloat(people.count + 1)
            let at = Int(((mouse.x - shown.minX) / slice).rounded(.down))
            if at < people.count { target = .person(people[max(0, at)].id) }
        }
        guard target != dropTarget else { return }
        dropTarget = target
        switch target {
        case .person(let id):
            let name = store.person(id)?.name.split(separator: " ").first.map(String.init) ?? "them"
            trayModel.title = "Drop to " + name
            trayModel.note = ""
        case .anyone:
            trayModel.title = "Drop for a link"
            trayModel.note = "Anyone with the link can download it for 3 days"
        }
        refresh()
    }

    private func openTray(under span: NSRect) {
        close()
        let host = NSHostingView(rootView: TrayView(model: trayModel))
        let size = host.fittingSize
        let catcher = TrayCatcher(frame: NSRect(origin: .zero, size: size))
        host.frame = catcher.bounds
        host.autoresizingMask = [.width, .height]
        catcher.addSubview(host)
        catcher.dropped = { [weak self] urls in self?.trayDropped(urls) }
        let controller = NSViewController()
        controller.view = catcher
        let tray = FloatingPanel(contentViewController: controller)
        var x = span.midX - size.width / 2
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: span.midX, y: span.midY)) }) ?? NSScreen.main {
            let room = Theme.shadowRoom - 8
            x = min(max(x, screen.visibleFrame.minX - room), screen.visibleFrame.maxX - size.width + room)
        }
        tray.setFrame(NSRect(x: x, y: span.minY - 10 - size.height, width: size.width, height: size.height), display: true)
        tray.orderFrontRegardless()
        self.tray = tray
    }

    private func trayDropped(_ urls: [URL]) {
        let target = dropTarget
        closeTray()
        switch target {
        case .person(let id):
            store.sendFiles(urls, to: id)
            showChat(id)
        case .anyone:
            droppedOnHome(urls)
        case nil:
            break
        }
    }

    private func dragEnded() {
        dragSeen = NSPasteboard(name: .drag).changeCount
        dragEnding = true
        // A moment for the drop itself to land first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.dragEnding = false
            self?.closeTray()
        }
    }

    /// For the live check: is the tray up, and who is it aimed at.
    var trayIsOpen: Bool { tray != nil }
    var trayTitle: String { trayModel.title }
    var rowOnScreen: NSRect? { rowSpan() }
    func dropOnTray(_ urls: [URL]) { trayDropped(urls) }
    func forgetDrag() { dragSeen = NSPasteboard(name: .drag).changeCount }

    private func closeTray() {
        guard let tray else { return }
        self.tray = nil
        dropTarget = nil
        tray.orderOut(nil)
        refresh()
    }

    /// For the demo screenshots: the tray as it looks over this person, or over your own face.
    func trayPicture(for person: Person?) -> TrayView {
        let model = TrayModel()
        model.file = "Invoice-112.pdf"
        if let person {
            model.title = "Drop to " + (person.name.split(separator: " ").first.map(String.init) ?? person.name)
            model.note = ""
        } else {
            model.title = "Drop for a link"
            model.note = "Anyone with the link can download it for 3 days"
        }
        return TrayView(model: model)
    }

    // MARK: Someone showing their screen

    private var pingTimer: Task<Void, Never>?
    private var pingOpen = false

    /// Drops the card that asks watch now or later, from under their face. It doesn't take the
    /// keyboard from what you're doing, and goes away by itself; the ring on their face stays.
    func showPing(_ id: UUID, stay: Bool = false) {
        guard store.showFrom == id, !store.watching,
              let button = strip?.button,
              let slot = lineup(pinning: id).strip.frames.first(where: { $0.person.id == id }) else { return }
        let view = PingView(store: store, personID: id) { [weak self] in self?.close() }
        show(view, under: button, at: slot.rect.midX, quietly: true)
        openPerson = id
        pingOpen = true
        refresh()
        pingTimer?.cancel()
        guard !stay else { return }
        pingTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard let self, !Task.isCancelled, self.pingOpen else { return }
            self.close()
        }
    }

    /// The show ended, or you chose to watch: the card has done its job.
    func closePing() {
        if pingOpen { close() }
    }

    private func droppedOnHome(_ urls: [URL]) {
        guard store.me != nil, store.capture.recording != .screen else { return }
        let store = self.store
        Task { await store.share(urls) }
        // Show the panel, where the upload and then the link appear.
        if !(panel != nil && openPerson == nil && !moreOpen) { showHome() }
    }

    private func dropped(_ urls: [URL], at x: CGFloat) {
        let faces = self.faces
        // Dropped on "+N": there's no one face to send to, so show who's there.
        if faces.isMore(at: x) {
            if !moreOpen { showMore() }
            return
        }
        guard let person = faces.person(at: x) else { return }
        store.sendFiles(urls, to: person.id)
        showChat(person.id)
    }

    // MARK: Clicks

    @objc private func homeClicked(_ sender: NSStatusBarButton) {
        if store.capture.recording == .screen {
            store.stopRecording()
            return
        }
        showHome()
    }

    @objc private func stripClicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else { return }
        let x = sender.convert(event.locationInWindow, from: nil).x
        let faces = self.faces
        if faces.isMore(at: x) {
            showMore()
            return
        }
        guard let person = faces.person(at: x) else { return }
        // They're showing their screen: their face is the way (back) in.
        if store.showFrom == person.id {
            if store.watching {
                store.onWatch?(person.id)
            } else if pingOpen, openPerson == person.id {
                close()
            } else {
                showPing(person.id, stay: true)
            }
            return
        }
        if panel != nil, openPerson == person.id {
            close()
        } else {
            showChat(person.id)
        }
    }

    /// Opens someone's panel, as if their face had been clicked.
    func showChat(_ id: UUID) {
        // Someone from behind "+N" takes a place in the row while their panel is open.
        guard let button = strip?.button,
              let slot = lineup(pinning: id).strip.frames.first(where: { $0.person.id == id }) else { return }
        show(ChatView(store: store, personID: id), under: button, at: slot.rect.midX)
        openPerson = id
        store.markRead(id)
        store.warmLine(to: id)
        refresh()
    }

    /// The list behind "+N". Clicking "+N" again closes it.
    func showMore() {
        if panel != nil, moreOpen {
            close()
            return
        }
        let lineup = self.lineup(pinning: nil)
        guard let button = strip?.button, let chip = lineup.strip.chip else { return }
        let view = MoreView(store: store, people: lineup.more) { [weak self] id in self?.showChat(id) }
        show(view, under: button, at: chip.midX)
        openPerson = nil
        moreOpen = true
        refresh()
    }

    func showHome() {
        guard let button = home?.button else { return }
        if panel != nil, openPerson == nil, !moreOpen {
            close()
            return
        }
        show(HomeView(store: store), under: button, at: button.bounds.midX)
        openPerson = nil
        refresh()
    }

    // MARK: The panel

    private func show<Content: View>(_ view: Content, under button: NSStatusBarButton, at x: CGFloat, quietly: Bool = false) {
        close()
        guard let window = button.window else { return }
        let inWindow = button.convert(NSPoint(x: x, y: button.bounds.minY), to: nil)
        anchor = window.convertPoint(toScreen: inWindow)
        anchor.y = window.frame.minY

        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = [.preferredContentSize]
        let panel = FloatingPanel(contentViewController: hosting)
        panel.delegate = self
        self.panel = panel
        place()
        // The panel grows and shrinks with its thread; keep it hanging from the same point.
        sizeWatch = hosting.observe(\.preferredContentSize, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.place() }
        }
        if quietly {
            // Arrived by itself while you're doing something else: show it, but leave the keyboard
            // and your clicks where they are. It closes on its buttons or by itself.
            panel.orderFrontRegardless()
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)

        // A click anywhere else, or Escape, closes it.
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.close() }
        }
        keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event }
            Task { @MainActor in self?.close() }
            return nil
        }
    }

    /// Hangs the panel from its anchor: centred under the face, just below the menu bar, on screen.
    private func place() {
        guard let panel, let content = panel.contentViewController else { return }
        var size = content.preferredContentSize
        if size.width < 1 || size.height < 1 { size = content.view.fittingSize }
        var x = anchor.x - size.width / 2
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(anchor) }) ?? NSScreen.main {
            // The shadow's room can hang off the edge; the panel itself can't.
            let room = Theme.shadowRoom - 8
            x = min(max(x, screen.visibleFrame.minX - room), screen.visibleFrame.maxX - size.width + room)
        }
        panel.setFrame(NSRect(x: x, y: anchor.y - 10 - size.height, width: size.width, height: size.height), display: true)
    }

    private func close() {
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        if let keys { NSEvent.removeMonitor(keys) }
        outsideClicks = nil
        keys = nil
        sizeWatch = nil
        guard let panel else { return }
        self.panel = nil
        openPerson = nil
        moreOpen = false
        pingOpen = false
        pingTimer?.cancel()
        panel.delegate = nil
        panel.orderOut(nil)
        refresh()
    }

    nonisolated func windowDidResignKey(_ notification: Notification) {
        // Clicked into another app or window.
        Task { @MainActor in
            if ProcessInfo.processInfo.environment["OYE_SHOTS"] == nil { self.close() }
        }
    }
}

/// A borderless window that can still take typing. The panel's own shape and shadow are drawn in SwiftUI.
final class FloatingPanel: NSPanel {
    init(contentViewController: NSViewController) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        self.contentViewController = contentViewController
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .popUpMenu
        isMovable = false
        hidesOnDeactivate = false
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        appearance = NSAppearance(named: .aqua)
    }

    override var canBecomeKey: Bool { true }
}

/// Sits over the row of faces and takes files dragged onto it. Clicks pass straight through.
final class DropCatcher: NSView {
    var dropped: (([URL], CGFloat) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        dropped?(urls, convert(sender.draggingLocation, from: nil).x)
        return true
    }
}

/// What the tray says: who the file would go to, and what the file is.
@MainActor
final class TrayModel: ObservableObject {
    @Published var title = "Drop a file"
    @Published var note = "Slide left or right to pick who gets it"
    @Published var file = "File"
}

/// The tray that opens under the faces while a file is dragged near them: just the file and
/// where it's going. The faces above are what you aim at.
struct TrayView: View {
    @ObservedObject var model: TrayModel

    var body: some View {
        ZStack(alignment: .top) {
            Canvas { context, size in
                let dot = Color(red: 0xCF / 255, green: 0xC9 / 255, blue: 0xC0 / 255)
                var y: CGFloat = 11
                while y < size.height {
                    var x: CGFloat = 11
                    while x < size.width {
                        context.fill(Path(ellipseIn: CGRect(x: x - 1.4, y: y - 1.4, width: 2.8, height: 2.8)), with: .color(dot))
                        x += 22
                    }
                    y += 22
                }
            }
            VStack(spacing: 8) {
                Text(model.title)
                    .font(Theme.font(20, .medium))
                    .foregroundStyle(Theme.ink)
                Text(model.note.isEmpty ? " " : model.note)
                    .font(Theme.font(14))
                    .foregroundStyle(Theme.muted)
            }
            .padding(.top, 64)
            HStack(spacing: 10) {
                Icon(kind: .file).foregroundStyle(Theme.ink)
                Text(model.file)
                    .font(Theme.font(15, .semibold))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 260)
                    .fixedSize()
            }
            .padding(.horizontal, 18)
            .frame(height: 50)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white)
                .shadow(color: Theme.ink.opacity(0.14), radius: 20, x: 0, y: 16))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.line, lineWidth: 1))
            .rotationEffect(.degrees(-3))
            .padding(.top, 150)
        }
        .frame(width: Theme.panelWidth, height: 300)
        .clipShape(RoundedRectangle(cornerRadius: Theme.panelRadius, style: .continuous))
        .background(PanelBack())
        .padding(.horizontal, Theme.shadowRoom)
        .padding(.bottom, Theme.shadowRoom + 30)
        .padding(.top, 4)
        .environment(\.colorScheme, .light)
    }
}

/// The tray's window content: takes the files dropped on it.
final class TrayCatcher: NSView {
    var dropped: (([URL]) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        dropped?(urls)
        return true
    }
}
