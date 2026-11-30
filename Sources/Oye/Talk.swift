import AppKit
import AVFoundation
import LiveKit
import Supabase
import OyeCore

/// The voice line two people share for hold to talk: a LiveKit room named after the pair.
/// Your microphone is only ever on while you're holding.
@MainActor
final class TalkLine {
    /// What the token function hands back.
    struct Pass: Decodable, Sendable {
        let url: String
        let token: String
        let room: String
    }

    /// The other person left, or the connection dropped.
    var onAlone: (() -> Void)?
    /// What the other person is sending changed: a voice, a screen, or nothing now.
    var onChange: (() -> Void)?
    /// The other person started watching the screen you're showing.
    var onWatched: (() -> Void)?
    private(set) var roomName: String?
    private var room: Room?
    private var delegate: TalkDelegate?
    /// Bumped on every join and leave, so events from an old room are ignored.
    private var generation = 0
    /// Where the frames of the screen you're showing come from, while you're showing it.
    private var showFrames: FrameSink?

    var isOpen: Bool { room != nil }
    /// How many other people are on the line right now.
    var others: Int { room?.remoteParticipants.count ?? 0 }
    /// Connected, not just asked for.
    var isConnected: Bool { room?.connectionState == .connected }

    /// Into the pair's room. Already in it, nothing changes.
    func join(_ pass: Pass) async throws {
        if room != nil, roomName == pass.room { return }
        await leave()
        generation += 1
        let gen = generation
        let delegate = TalkDelegate { [weak self] event in
            Task { @MainActor in
                guard let self, self.generation == gen else { return }
                switch event {
                case .alone: self.onAlone?()
                case .changed: self.onChange?()
                case .watched: self.onWatched?()
                }
            }
        }
        let room = Room(delegate: delegate)
        self.room = room
        self.delegate = delegate
        roomName = pass.room
        do {
            // Nothing plays by itself: a voice is let in at once (hold to talk), a screen only when
            // you choose to watch. `sync` decides.
            try await room.connect(url: pass.url, token: pass.token, connectOptions: ConnectOptions(autoSubscribe: false))
            // Whatever they were already sending when you joined.
            onChange?()
        } catch {
            if generation == gen {
                self.room = nil
                self.delegate = nil
                roomName = nil
            }
            await room.disconnect()
            throw error
        }
    }

    /// Hold to talk: the microphone goes live only while this is on. True if it did what was asked.
    /// Asked one after another: a quick press and release must end with the microphone off.
    @discardableResult
    func setTalking(_ on: Bool) async -> Bool {
        guard room != nil else { return false }
        let before = micWork
        let work = Task { [weak self] () -> Bool in
            _ = await before?.value
            return await self?.setMicrophone(on) ?? false
        }
        micWork = work
        return await work.value
    }

    /// Puts the microphone on the line muted, ahead of a press, so the press only has to unmute.
    func readyMicrophone() async {
        let before = micWork
        let work = Task { [weak self] () -> Bool in
            _ = await before?.value
            guard let self, let room = self.room, self.microphone == nil else { return true }
            do {
                let track = await LocalAudioTrack.createTrack()
                // Muted before it goes anywhere, where the library allows; straight after, where not.
                try? await track.mute()
                let publication = try await room.localParticipant.publish(audioTrack: track)
                if !publication.isMuted { try await publication.mute() }
                self.microphone = publication
                return true
            } catch {
                FileHandle.standardError.write(Data("Oye: readying the microphone: \(error)\n".utf8))
                return false
            }
        }
        micWork = work
        _ = await work.value
    }

    /// Takes the microphone off the line altogether, so macOS stops showing it as in use.
    func dropMicrophone() async {
        let before = micWork
        let work = Task { [weak self] () -> Bool in
            _ = await before?.value
            guard let self, let room = self.room, let microphone = self.microphone, microphone.isMuted else { return true }
            self.microphone = nil
            try? await room.localParticipant.unpublish(publication: microphone)
            return true
        }
        micWork = work
        _ = await work.value
    }

    private var micWork: Task<Bool, Never>?

    /// The other person's voice is coming in on this line.
    var hearsVoice: Bool {
        theirTracks.contains { $0.kind == .audio && $0.source != .screenShareAudio && $0.isSubscribed && !$0.isMuted }
    }

    /// Your microphone is on the line and open.
    var isTalking: Bool { microphone.map { !$0.isMuted } ?? false }

    /// Your microphone on this line, once it has been used.
    private var microphone: LocalTrackPublication?

    /// Turns your microphone on or off on the line. Done with the plain publish, mute and unmute
    /// calls: LiveKit's one-line "setMicrophone" goes through Objective-C, and awaiting it brings
    /// the app down when built with this Swift (it crashed the live check on the first try).
    private func setMicrophone(_ on: Bool) async -> Bool {
        guard let room else { return false }
        do {
            if let microphone {
                if on { try await microphone.unmute() } else { try await microphone.mute() }
            } else if on {
                let track = await LocalAudioTrack.createTrack()
                microphone = try await room.localParticipant.publish(audioTrack: track)
            }
            return true
        } catch {
            FileHandle.standardError.write(Data("Oye: microphone on the line: \(error)\n".utf8))
            return false
        }
    }

    // MARK: Showing a screen

    private var theirTracks: [RemoteTrackPublication] {
        guard let room else { return [] }
        return room.remoteParticipants.values.flatMap { $0.trackPublications.values.compactMap { $0 as? RemoteTrackPublication } }
    }

    /// The other person is showing their screen on this line.
    var offersScreen: Bool { theirTracks.contains { $0.source == .screenShareVideo } }

    /// Their screen's picture, once you're watching and it has started to arrive.
    var theirScreen: VideoTrack? {
        theirTracks.first { $0.source == .screenShareVideo && $0.isSubscribed }?.track as? VideoTrack
    }

    /// Lets in what should be heard and seen. A voice alone is hold to talk: it plays. A screen
    /// (and the voice that goes with it) only comes in while you're watching.
    func sync(watching: Bool) async {
        let tracks = theirTracks
        let showing = tracks.contains { $0.source == .screenShareVideo }
        for track in tracks {
            let want = showing ? watching : track.kind == .audio
            if track.isSubscribed != want { try? await track.set(subscribed: want) }
        }
    }

    /// Puts your screen and your voice on the line. The screen goes first, so the other end knows
    /// this is a screen to be offered, not a voice to be played. The picture is the recording's own
    /// frames, handed over by `frames`, so the screen is only captured once.
    func startShowing(frames: FrameSink, withVoice: Bool) async throws {
        guard let room else { return }
        // Sharp enough to read text; fifteen frames a second is plenty for a screen.
        let options = BufferCaptureOptions(dimensions: Dimensions(width: 2560, height: 1440), fps: 15)
        let track = await LocalVideoTrack.createBufferTrack(options: options)
        // Frames first: the line won't take a picture until it has seen one and knows its size.
        if let capturer = track.capturer as? BufferCapturer {
            frames.send { [capturer] frame in capturer.capture(frame) }
        }
        showFrames = frames
        do {
            try await room.localParticipant.publish(videoTrack: track)
        } catch {
            frames.send(to: nil)
            showFrames = nil
            throw error
        }
        if withVoice { await setMicrophone(true) }
    }

    /// Your screen is on the line right now.
    var isShowing: Bool {
        room?.localParticipant.trackPublications.values.contains { $0.source == .screenShareVideo } ?? false
    }

    /// Takes your screen and voice off the line.
    func stopShowing() async {
        showFrames?.send(to: nil)
        showFrames = nil
        guard let room else { return }
        await room.localParticipant.unpublishAll()
        microphone = nil
    }

    func leave() async {
        guard let room else { return }
        generation += 1
        self.room = nil
        delegate = nil
        roomName = nil
        microphone = nil
        showFrames?.send(to: nil)
        showFrames = nil
        await room.disconnect()
    }
}

/// Hears from LiveKit on its own threads and passes on the few things Oye needs to know.
private final class TalkDelegate: NSObject, RoomDelegate, @unchecked Sendable {
    enum Event: Sendable { case alone, changed, watched }
    private let tell: @Sendable (Event) -> Void

    init(_ tell: @escaping @Sendable (Event) -> Void) {
        self.tell = tell
    }

    func room(_ room: Room, participantDidDisconnect participant: RemoteParticipant) { tell(.alone) }
    func room(_ room: Room, didDisconnectWithError error: LiveKitError?) { tell(.alone) }
    func room(_ room: Room, participant: RemoteParticipant, didPublishTrack publication: RemoteTrackPublication) { tell(.changed) }
    func room(_ room: Room, participant: RemoteParticipant, didUnpublishTrack publication: RemoteTrackPublication) { tell(.changed) }
    func room(_ room: Room, participant: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) { tell(.changed) }
    func room(_ room: Room, participant: Participant, trackPublication: TrackPublication, didUpdateIsMuted isMuted: Bool) {
        if participant is RemoteParticipant { tell(.changed) }
    }

    func room(_ room: Room, participant: LocalParticipant, remoteDidSubscribeTrack publication: LocalTrackPublication) {
        if publication.source == .screenShareVideo { tell(.watched) }
    }
}

extension Store {
    private struct Ask: Encodable {
        let to: String
        let answer: Bool
    }

    /// How long the line stays open after the last word, so a reply doesn't have to reconnect.
    private static let lingers: UInt64 = 30_000_000_000

    /// The line to someone, made ready as their thread opens, so that pressing hold to talk has
    /// nothing left to wait for. Nothing is sent and no microphone is on: it's only the connection.
    func warmLine(to id: UUID) {
        guard !Self.isDemo, me != nil, talkingTo == nil, showFrom == nil, showingTo == nil, capture.recording != .screen,
              warming == nil, !line.isOpen, let person = person(id), isHere(person) else { return }
        warming = Task {
            defer { warming = nil }
            guard (try? await openLine(to: id)) != nil else { return }
            if talkingTo == nil { hangUpSoon() }
        }
    }

    /// The pointer has reached hold to talk: put the microphone on the line now, muted, so the
    /// press itself only has to unmute it. Nothing is heard until you press. macOS shows the
    /// microphone as in use from here until a few seconds after you move on or let go.
    func readyMicrophone() {
        guard !Self.isDemo, !micReady, talkingTo == nil, showingTo == nil, showFrom == nil, capture.isIdle,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        micReady = true
        Task {
            await warming?.value
            guard talkingTo == nil, line.isConnected else {
                micReady = false
                return
            }
            await line.readyMicrophone()
            restMicrophoneSoon()
        }
    }

    /// Speaking again straight away is instant; left alone for a few seconds, the microphone is
    /// let go of, and macOS stops showing it as in use.
    func restMicrophoneSoon() {
        micIdle?.cancel()
        micIdle = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self, !Task.isCancelled, self.talkingTo == nil, self.showingTo == nil else { return }
            self.micReady = false
            await self.line.dropMicrophone()
        }
    }

    /// You pressed hold to talk on someone. It's a walkie-talkie: they hear you as you speak, and
    /// nothing is kept.
    func startTalking(to id: UUID) {
        guard talkingTo == nil else { return }
        talkingTo = id
        talkLive = false
        notice = nil
        if Self.isDemo {
            talkLive = true
            return
        }
        talkIdle?.cancel()
        micIdle?.cancel()
        watchForRelease()
        Task {
            do {
                guard await Recorder.allowed(.audio) else { throw Recorder.Problem.microphoneOff }
                // A line being made ready is waited for, not opened twice.
                await warming?.value
                if !(line.isConnected && linePartner == id) { try await openLine(to: id) }
                // You may have let go while it connected.
                guard talkingTo == id else {
                    hangUpSoon()
                    restMicrophoneSoon()
                    return
                }
                let live = await line.setTalking(true)
                guard talkingTo == id else { return }
                talkLive = live
                if !live { notice = "Oye couldn't turn the microphone on. Let go and try again." }
            } catch {
                if talkingTo == id { stopTalking() }
                notice = (error as? LocalizedError)?.errorDescription ?? "Couldn't open the line. " + Self.describe(error)
            }
        }
    }

    /// The button may be gone from under the pointer by the time you let go, so the mouse coming
    /// up is watched for directly.
    private func watchForRelease() {
        guard holdWatch == nil else { return }
        holdWatch = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
            Task { @MainActor in self?.stopTalking() }
            return event
        }
    }

    /// Asks the server for the line to someone and joins it. Their Oye hears about it and joins too.
    func openLine(to id: UUID) async throws {
        let ask = Ask(to: id.uuidString.lowercased(), answer: false)
        let pass: TalkLine.Pass = try await client.functions.invoke("oye-talk", options: FunctionInvokeOptions(body: ask))
        try await line.join(pass)
        linePartner = id
    }

    /// You let go.
    func stopTalking() {
        if let holdWatch {
            NSEvent.removeMonitor(holdWatch)
            self.holdWatch = nil
        }
        guard talkingTo != nil else { return }
        talkingTo = nil
        talkLive = false
        if Self.isDemo { return }
        Task { await line.setTalking(false) }
        hangUpSoon()
        restMicrophoneSoon()
    }

    /// Someone started talking to you: join their line to listen. Not on do not disturb.
    func heard(from caller: UUID) {
        guard !doNotDisturb, people.contains(where: { $0.id == caller }) else { return }
        hearing = caller
        Task {
            do {
                let ask = Ask(to: caller.uuidString.lowercased(), answer: true)
                let pass: TalkLine.Pass = try await client.functions.invoke("oye-talk", options: FunctionInvokeOptions(body: ask))
                try await line.join(pass)
                linePartner = caller
                hangUpSoon()
            } catch {
                if hearing == caller { hearing = nil }
            }
        }
    }

    /// The other person left the line.
    func lineWentQuiet() {
        // If they were watching your screen, they've stopped; you carry on recording.
        watchedLive = false
        guard talkingTo == nil, showingTo == nil else { return }
        talkIdle?.cancel()
        hearing = nil
        voiceFrom = nil
        linePartner = nil
        endShow()
        Task { await line.leave() }
    }

    func hangUpSoon() {
        talkIdle?.cancel()
        talkIdle = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.lingers)
            // A screen being shown, either way, keeps the line open for as long as it lasts.
            guard let self, !Task.isCancelled, self.talkingTo == nil, self.showFrom == nil, self.showingTo == nil else { return }
            self.hearing = nil
            self.voiceFrom = nil
            self.linePartner = nil
            await self.line.leave()
        }
    }
}
