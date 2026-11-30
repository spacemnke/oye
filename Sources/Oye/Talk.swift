import Foundation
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

    /// Hold to talk: the microphone goes live only while this is on.
    func setTalking(_ on: Bool) {
        guard room != nil else { return }
        // One after another: a quick press and release must end with the microphone off.
        let before = micWork
        micWork = Task { [weak self] in
            await before?.value
            await self?.setMicrophone(on)
        }
    }

    private var micWork: Task<Void, Never>?

    /// The other person's voice is coming in on this line.
    var hearsVoice: Bool {
        theirTracks.contains { $0.kind == .audio && $0.isSubscribed && !$0.isMuted }
    }

    /// Your microphone is on the line and open.
    var isTalking: Bool { microphone.map { !$0.isMuted } ?? false }

    /// Your microphone on this line, once it has been used.
    private var microphone: LocalTrackPublication?

    /// Turns your microphone on or off on the line. Done with the plain publish, mute and unmute
    /// calls: LiveKit's one-line "setMicrophone" goes through Objective-C, and awaiting it brings
    /// the app down when built with this Swift (it crashed the live check on the first try).
    private func setMicrophone(_ on: Bool) async {
        guard let room else { return }
        do {
            if let microphone {
                if on { try await microphone.unmute() } else { try await microphone.mute() }
            } else if on {
                let track = await LocalAudioTrack.createTrack()
                microphone = try await room.localParticipant.publish(audioTrack: track)
            }
        } catch {
            FileHandle.standardError.write(Data("Oye: microphone on the line: \(error)\n".utf8))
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

    /// You pressed hold to talk on someone.
    func startTalking(to id: UUID) {
        guard talkingTo == nil else { return }
        talkingTo = id
        notice = nil
        if Self.isDemo { return }
        talkIdle?.cancel()
        Task {
            do {
                guard await AVCaptureDevice.requestAccess(for: .audio) else { throw Recorder.Problem.microphoneOff }
                try await openLine(to: id)
                // You may have let go while it connected.
                if talkingTo == id {
                    line.setTalking(true)
                    keepWhatIsSaid()
                } else {
                    hangUpSoon()
                }
            } catch {
                if talkingTo == id { talkingTo = nil }
                notice = (error as? LocalizedError)?.errorDescription ?? "Couldn't open the line. " + Self.describe(error)
            }
        }
    }

    /// Asks the server for the line to someone and joins it. Their Oye hears about it and joins too.
    func openLine(to id: UUID) async throws {
        let ask = Ask(to: id.uuidString.lowercased(), answer: false)
        let pass: TalkLine.Pass = try await client.functions.invoke("oye-talk", options: FunctionInvokeOptions(body: ask))
        try await line.join(pass)
    }

    /// You let go.
    func stopTalking() {
        guard talkingTo != nil else { return }
        let was = Self.isDemo ? nil : talkingTo
        talkingTo = nil
        if Self.isDemo { return }
        line.setTalking(false)
        hangUpSoon()
        if let id = was { sendWhatWasSaid(to: id) }
    }

    /// While you hold, your voice is also written to a file on this Mac.
    private func keepWhatIsSaid() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("oye-live-" + UUID().uuidString.lowercased() + ".m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]
        guard let recorder = try? AVAudioRecorder(url: url, settings: settings), recorder.record() else { return }
        liveVoice = recorder
        liveVoiceBegan = Date()
    }

    /// You let go: they heard it live, and it also lands in the thread to be heard again.
    /// A tap too short to say anything leaves nothing behind.
    private func sendWhatWasSaid(to id: UUID) {
        guard let recorder = liveVoice, let began = liveVoiceBegan else { return }
        liveVoice = nil
        liveVoiceBegan = nil
        let seconds = Date().timeIntervalSince(began)
        let file = recorder.url
        recorder.stop()
        guard seconds >= 1 else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        Task {
            do {
                try await upload(file, kind: .voice, name: Message.saidLive, seconds: seconds, contentType: "audio/mp4", to: id)
            } catch {
                notice = "What you said was heard, but couldn't be kept in the thread."
            }
            try? FileManager.default.removeItem(at: file)
        }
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
            await self.line.leave()
        }
    }
}
