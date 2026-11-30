import AppKit
import SwiftUI
import AVFoundation
import ScreenCaptureKit
import OyeCore

/// Records the three things you can send: your voice, your camera, or your screen. Each one
/// writes a file; `stop` hands it back.
@MainActor
final class Recorder: NSObject, ObservableObject {
    enum Problem: LocalizedError {
        case microphoneOff, cameraOff, screenOff, noMicrophone, noCamera, needsNewerMac, failed, cameraSilent

        var errorDescription: String? {
            switch self {
            case .microphoneOff: return "Oye isn't allowed to use the microphone. Turn it on in System Settings, Privacy & Security."
            case .cameraOff: return "Oye isn't allowed to use the camera. Turn it on in System Settings, Privacy & Security."
            case .screenOff: return "Oye isn't allowed to record the screen. Turn it on in System Settings, Privacy & Security, then try again."
            case .noMicrophone: return "No microphone found."
            case .noCamera: return "No camera found."
            case .cameraSilent: return "The camera didn't start. If another app is using it, close that and try again."
            case .needsNewerMac: return "Screen recording needs macOS 15 or later."
            case .failed: return "That recording didn't work. Try again."
            }
        }
    }

    /// How loud your voice is right now, 0 to 1, while recording a voice note.
    @Published private(set) var level: Double = 0
    /// The camera, while it's on, for the preview.
    @Published private(set) var camera: AVCaptureSession?

    private var voice: AVAudioRecorder?
    private var meter: Timer?
    private var movie: AVCaptureMovieFileOutput?
    private var movieDone: CheckedContinuation<Bool, Never>?
    private var movieBegan: CheckedContinuation<Bool, Never>?
    /// A stop that's under way. A second one waits for it instead of starting its own.
    private var stopping: Task<URL?, Never>?
    /// Counts the waits on the camera, so a time limit only ever ends the wait it was set for.
    private var waits = 0
    private var screen: AnyObject?
    /// Where the screen's frames also go while it records, so the picture can be sent live.
    let screenFrames = FrameSink()
    private var file: URL?

    private static func newFile(_ kind: Capture.Kind) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("oye-" + UUID().uuidString.lowercased())
            .appendingPathExtension(kind.fileExtension)
    }

    /// Whether Oye may use the microphone or camera, asking the once it has to. Already decided,
    /// it answers at once without going to macOS; asking is done the plain way, with one answer taken.
    static func allowed(_ type: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: type) {
        case .authorized: return true
        case .notDetermined:
            return await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                let answered = Once()
                AVCaptureDevice.requestAccess(for: type) { ok in
                    if answered.first() { done.resume(returning: ok) }
                }
            }
        default: return false
        }
    }

    func start(_ kind: Capture.Kind) async throws {
        let url = Self.newFile(kind)
        switch kind {
        case .voice:
            guard AVCaptureDevice.default(for: .audio) != nil else { throw Problem.noMicrophone }
            guard await Self.allowed(.audio) else { throw Problem.microphoneOff }
            try startVoice(to: url)
        case .video:
            // No camera at all is said first: there's nothing to ask permission for.
            guard AVCaptureDevice.default(for: .video) != nil else { throw Problem.noCamera }
            guard AVCaptureDevice.default(for: .audio) != nil else { throw Problem.noMicrophone }
            guard await Self.allowed(.video) else { throw Problem.cameraOff }
            guard await Self.allowed(.audio) else { throw Problem.microphoneOff }
            try await startCamera(to: url)
        case .screen:
            guard #available(macOS 15.0, *) else { throw Problem.needsNewerMac }
            // The microphone goes with it, so you can talk over what you're showing.
            guard await Self.allowed(.audio) else { throw Problem.microphoneOff }
            try await startScreen(to: url)
        }
        file = url
    }

    /// Stops whatever is recording and returns its file, or nil if nothing usable was written.
    /// Only one stop runs at a time: asked again meanwhile, it gives the same answer.
    func stop() async -> URL? {
        if let stopping { return await stopping.value }
        let work = Task { await self.stopNow() }
        stopping = work
        let url = await work.value
        stopping = nil
        return url
    }

    /// Answers a wait on the camera once: when the camera does, or when it has taken too long.
    private func settle(_ wait: ReferenceWritableKeyPath<Recorder, CheckedContinuation<Bool, Never>?>, _ answer: Bool) {
        self[keyPath: wait]?.resume(returning: answer)
        self[keyPath: wait] = nil
    }

    private func stopNow() async -> URL? {
        let url = file
        file = nil
        if let voice {
            voice.stop()
            self.voice = nil
            meter?.invalidate()
            meter = nil
            level = 0
        }
        if let movie {
            var ok = false
            // A camera that never began writing has nothing to finish, and would never say so.
            if movie.isRecording {
                ok = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                    movieDone = done
                    waits += 1
                    let wait = waits
                    movie.stopRecording()
                    // The camera answers in well under a second. If it doesn't, don't wait for ever.
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        if self?.waits == wait { self?.settle(\.movieDone, false) }
                    }
                }
            }
            self.movie = nil
            stopCamera()
            if !ok { return nil }
        }
        if #available(macOS 15.0, *), let screen = screen as? ScreenRecording {
            self.screen = nil
            await screen.stop()
        }
        guard let url, let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int, size > 0 else { return nil }
        return url
    }

    /// Stops and throws the file away.
    func cancel() async {
        if let url = await stop() { try? FileManager.default.removeItem(at: url) }
    }

    // MARK: Voice

    private func startVoice(to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]
        let recorder = try AVAudioRecorder(url: url, settings: settings)
        recorder.isMeteringEnabled = true
        guard recorder.record() else { throw Problem.noMicrophone }
        voice = recorder
        meter = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let voice = self.voice else { return }
                voice.updateMeters()
                // -50 dB and below reads as silence; 0 dB is full.
                self.level = max(0, min(1, (Double(voice.averagePower(forChannel: 0)) + 50) / 50))
            }
        }
    }

    // MARK: Camera

    private func startCamera(to url: URL) async throws {
        guard let lens = AVCaptureDevice.default(for: .video) else { throw Problem.noCamera }
        guard let microphone = AVCaptureDevice.default(for: .audio) else { throw Problem.noMicrophone }
        let session = AVCaptureSession()
        session.sessionPreset = .high
        let output = AVCaptureMovieFileOutput()
        let videoIn = try AVCaptureDeviceInput(device: lens)
        let audioIn = try AVCaptureDeviceInput(device: microphone)
        guard session.canAddInput(videoIn), session.canAddInput(audioIn), session.canAddOutput(output) else { throw Problem.failed }
        session.addInput(videoIn)
        session.addInput(audioIn)
        session.addOutput(output)
        // Starting the camera blocks for a moment, so it happens off the main thread.
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                session.startRunning()
                ready.resume()
            }
        }
        guard session.isRunning else { throw Problem.failed }
        camera = session
        movie = output
        // Wait for the camera to say it's writing. One that never does (busy elsewhere, or a
        // camera that's gone) is reported now, not found out when you press stop.
        let began = await withCheckedContinuation { (began: CheckedContinuation<Bool, Never>) in
            movieBegan = began
            waits += 1
            let wait = waits
            output.startRecording(to: url, recordingDelegate: self)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                if self?.waits == wait { self?.settle(\.movieBegan, false) }
            }
        }
        guard began else {
            movie = nil
            stopCamera()
            throw Problem.cameraSilent
        }
    }

    private func stopCamera() {
        guard let session = camera else { return }
        camera = nil
        DispatchQueue.global(qos: .userInitiated).async { session.stopRunning() }
    }

    // MARK: Screen

    @available(macOS 15.0, *)
    private func startScreen(to url: URL) async throws {
        // Ask macOS first. Without permission there's nothing to capture, and asking ScreenCaptureKit
        // anyway is what used to bring Oye down.
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            throw Problem.screenOff
        }
        let recording = ScreenRecording(frames: screenFrames)
        do {
            try await recording.start(to: url)
        } catch {
            throw Problem.screenOff
        }
        screen = recording
    }
}

extension Recorder: AVCaptureFileOutputRecordingDelegate {
    nonisolated func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        Task { @MainActor in self.settle(\.movieBegan, true) }
    }

    nonisolated func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                                from connections: [AVCaptureConnection], error: Error?) {
        // A recording that hit a limit still reports an error but leaves a good file.
        let finished = (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool
        let ok = error == nil || finished == true
        Task { @MainActor in
            // If it ended before it ever began, whoever is waiting for it to begin hears now.
            self.settle(\.movieBegan, false)
            self.settle(\.movieDone, ok)
        }
    }
}

/// Passes the screen's frames, as they're captured, to whoever is sending them on. Frames arrive
/// on ScreenCaptureKit's own queue, so the hand-off is guarded.
final class FrameSink: @unchecked Sendable {
    private let lock = NSLock()
    private var taker: ((CMSampleBuffer) -> Void)?

    func send(to taker: ((CMSampleBuffer) -> Void)?) {
        lock.lock()
        self.taker = taker
        lock.unlock()
    }

    func take(_ frame: CMSampleBuffer) {
        lock.lock()
        let taker = self.taker
        lock.unlock()
        taker?(frame)
    }
}

/// True the first time it's asked, and never again.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false

    func first() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if used { return false }
        used = true
        return true
    }
}

/// The main display, without Oye's own windows, with your microphone, written straight to a file.
/// The same frames are handed on as they come, for anyone watching live.
@available(macOS 15.0, *)
private final class ScreenRecording: NSObject, SCRecordingOutputDelegate, SCStreamDelegate, SCStreamOutput {
    private var stream: SCStream?
    private var output: SCRecordingOutput?
    private let frames: FrameSink
    private let queue = DispatchQueue(label: "com.spacemnke.oye.screen-frames")
    private var count = 0

    init(frames: FrameSink) {
        self.frames = frames
    }

    /// What's on screen that can be captured. Asked for the long way round: the short way hands
    /// back nothing usable on some Macs, and Swift then falls over on it.
    private static func shareable() async throws -> SCShareableContent {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<SCShareableContent, Error>) in
            let answered = Once()
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
                guard answered.first() else { return }
                if let content, error == nil {
                    done.resume(returning: content)
                } else {
                    done.resume(throwing: error ?? Recorder.Problem.screenOff)
                }
            }
        }
    }

    func start(to url: URL) async throws {
        let content = try await Self.shareable()
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
            throw Recorder.Problem.failed
        }
        let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
        let settings = SCStreamConfiguration()
        // Sharp on a Retina display, but no wider than 2560 so files stay sendable.
        let scale = min(2.0, 2560.0 / Double(max(display.width, 1)))
        settings.width = Int(Double(display.width) * scale)
        settings.height = Int(Double(display.height) * scale)
        settings.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        settings.showsCursor = true
        settings.captureMicrophone = true
        let stream = SCStream(filter: filter, configuration: settings, delegate: self)
        let file = SCRecordingOutputConfiguration()
        file.outputURL = url
        file.outputFileType = .mov
        file.videoCodecType = .h264
        let output = SCRecordingOutput(configuration: file, delegate: self)
        try stream.addRecordingOutput(output)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        // ScreenCaptureKit has been seen to answer twice; Swift's own bridging then falls over on the
        // second answer. So the first answer is taken here and any other ignored.
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            let answered = Once()
            stream.startCapture { error in
                guard answered.first() else { return }
                if let error { done.resume(throwing: error) } else { done.resume() }
            }
        }
        self.stream = stream
        self.output = output
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }
        // Every other frame is plenty for someone watching: fifteen a second.
        count += 1
        if count % 2 == 0 { frames.take(sampleBuffer) }
    }

    func stop() async {
        guard let stream else { return }
        self.stream = nil
        // Stopping the capture finishes the file.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let answered = Once()
            stream.stopCapture { _ in
                guard answered.first() else { return }
                done.resume()
            }
        }
        output = nil
    }
}

/// The live camera picture, for the panel while you record a video message.
struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        view.layer = layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        (view.layer as? AVCaptureVideoPreviewLayer)?.session = session
    }
}
