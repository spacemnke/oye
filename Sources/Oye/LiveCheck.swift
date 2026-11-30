import AppKit
import Supabase
import AVFoundation
import CryptoKit
import Security
import OyeCore

/// The live check: two copies of Oye, signed in as two brand-new people (Ana and Ben), do what two
/// friends would do, through the real server. Each copy runs this with OYE_LIVE=ana or ben, a
/// shared OYE_LIVE_DIR to leave notes for the other, and its own OYE_PROFILE.
///
/// It drives the same Store the panels use, so what passes here is what the app does. What it
/// can't do is record: there's no microphone or camera to record from, so the voice note and the
/// videos it sends are made here instead, in the formats the recorder writes. Ben also plays a
/// stranger with no Oye and no sign-in, to check the pages behind file links and invite links.
@MainActor
final class LiveCheck {
    enum Role: String { case ana, ben }

    private let store: Store
    private let role: Role
    private let dir: URL
    private let openChat: (UUID) -> Void
    private let faces: () -> FaceBar?
    private var failures = 0

    init(store: Store, role: Role, folder: String, faces: @escaping () -> FaceBar?, openChat: @escaping (UUID) -> Void) {
        self.faces = faces
        self.store = store
        self.role = role
        self.dir = URL(fileURLWithPath: folder, isDirectory: true)
        self.openChat = openChat
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private var other: Role { role == .ana ? .ben : .ana }

    func run() {
        // Whatever happens, it ends.
        Task {
            try? await Task.sleep(nanoseconds: 400_000_000_000)
            fail("Finishes in time", "still going after 400 seconds")
            await finish()
        }
        Task {
            switch role {
            case .ana: await ana()
            case .ben: await ben()
            }
            await finish()
        }
    }

    private func finish() async {
        mark(role.rawValue + "-stopped")
        say("RESULT " + (failures == 0 ? "pass" : "fail (\(failures))"))
        await store.signOff(timeout: 3)
        exit(failures == 0 ? 0 : 1)
    }

    /// Nobody can type an Apple password here, but the window itself can be opened on Apple's
    /// real page and closed again: the answer coming back is where Oye crashed for a real person.
    private func signInWindowCheck() async {
        guard let page = try? store.client.auth.getOAuthSignInURL(provider: .apple, scopes: "name email",
                                                                  redirectTo: URL(string: "oye://signed-in")!) else {
            fail("Apple's sign-in window opens and hands its answer back", "no sign-in page address")
            return
        }
        var answer: String?
        Task {
            do { answer = "link " + (try await store.signInPage(page)).absoluteString }
            catch { answer = "closed: \(error)" }
        }
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        let opened = store.signInWindow != nil
        store.signInWindow?.cancel()
        _ = await check("Apple's sign-in window opens and hands its answer back", within: 15, alone: true, { answer != nil })
        say("NOTE sign-in window: was open \(opened), answer \(answer ?? "none")")
    }

    // MARK: Ana

    private func ana() async {
        store.setName("Ana")
        guard await check("Ana signs in with a new account", within: 40, { store.status == .online }) else { return }
        await signInWindowCheck()
        store.makeInvite()
        guard await check("Ana gets an invite code", within: 20, { store.inviteCode != nil }), let code = store.inviteCode else { return }
        mark("invite", code)

        guard await check("Ben appears on Ana's Mac when he joins", within: 120, fast: 8, since: "ben-joined", { store.people.count == 1 }),
              let ben = store.people.first else { return }
        expect("He's called Ben and shows as here", ben.name == "Ben" && ben.isHere(now: Date()), "name \(ben.name), last seen \(String(describing: ben.lastSeen))")

        // Her photo: chosen on her Mac, seen on his.
        if let picture = Resources.folder("Demo")?.appendingPathComponent("ines.jpg") {
            let began = Date()
            if await store.setPhoto(picture) {
                pass("Ana chooses a photo and it saves", Date().timeIntervalSince(began))
                expect("Her own face shows it", store.me.flatMap { store.photo(for: $0) } != nil, "no photo for herself")
                mark("ana-photo", store.me?.id.uuidString.lowercased() ?? "")
            } else {
                fail("Ana chooses a photo and it saves", store.notice ?? "no reason given")
                mark("ana-photo", "")
            }
        }

        // Texting, and the read receipt.
        let hello = "Did the deck go out?"
        mark("ana-text")
        store.send(hello, to: ben.id)
        func mine() -> Message? { thread(ben.id).first { $0.sender != ben.id && $0.body == hello } }
        guard await check("Ana's text is sent", within: 20, { mine() != nil }) else { return }
        await check("Ana sees that Ben read it", within: 60, fast: 8, since: "ben-read", { mine()?.readAt != nil })
        await check("Ben's reply arrives on Ana's Mac", within: 60, fast: 8, since: "ben-text", {
            thread(ben.id).contains { $0.sender == ben.id && $0.kind == .text }
        })
        expect("The reply counts as unread", store.unread(from: ben.id) == 1, "unread is \(store.unread(from: ben.id))")

        // A file.
        let photo = scratch("Team photo.jpg")
        if let source = Resources.folder("Demo")?.appendingPathComponent("ines.jpg"), (try? FileManager.default.copyItem(at: source, to: photo)) != nil {
            mark("file-sha", sha(photo))
            mark("ana-file")
            store.sendFiles([photo], to: ben.id)
            await check("Ana's file uploads", within: 60, { thread(ben.id).contains { $0.sender != ben.id && $0.kind == .file } })
        } else {
            fail("Ana's file uploads", "the check couldn't find a file to send")
        }
        expect("It went to the file server", thread(ben.id).first { $0.kind == .file }?.path?.hasPrefix("p/") == true,
               "its path is \(thread(ben.id).first { $0.kind == .file }?.path ?? "missing")")
        _ = await waitMark("ben-file", 90)

        // A big one: more than the 50 MB a file used to be limited to, so it goes up in several parts.
        let big = scratch("Offsite video.bin")
        if Self.makeBig(at: big, megabytes: 60) {
            mark("big-sha", sha(big))
            mark("ana-big")
            store.sendFiles([big], to: ben.id)
            await check("Ana's 60 MB file uploads, in parts", within: 240, {
                thread(ben.id).contains { $0.sender != ben.id && $0.kind == .file && ($0.bytes ?? 0) > 50_000_000 }
            })
        } else {
            skip("Ana's 60 MB file uploads, in parts", "couldn't make a file that size on this machine")
        }
        _ = await waitMark("ben-big", 300)

        // A link for anyone: the same photo, for someone who doesn't have Oye.
        let links = await store.share([photo])
        if let link = links.first {
            pass("Ana makes a link anyone can open", nil)
            expect("The link is on the clipboard", NSPasteboard.general.string(forType: .string) == link, "the clipboard has something else")
            mark("share-link", link)
        } else {
            fail("Ana makes a link anyone can open", store.notice ?? "no link came back")
        }
        mark("invite-link", Invite.webLink(for: code, from: "Ana"))
        _ = await waitMark("ben-link", 120)

        // A voice note.
        let tone = scratch("voice.m4a")
        if Self.makeTone(at: tone, seconds: 3) {
            mark("voice-sha", sha(tone))
            mark("ana-voice")
            await send(tone, as: .voice, seconds: 3, to: ben.id, step: "Ana's voice note uploads")
        } else {
            skip("Ana's voice note uploads", "couldn't make a sound file on this machine")
        }
        _ = await waitMark("ben-voice", 90)

        // A camera message.
        let clip = scratch("camera.mov")
        if await Self.makeMovie(at: clip, seconds: 2) {
            mark("video-sha", sha(clip))
            mark("ana-video")
            await send(clip, as: .video, seconds: 2, to: ben.id, step: "Ana's camera message uploads")
        } else {
            skip("Ana's camera message uploads", "couldn't make a video file on this machine")
        }
        _ = await waitMark("ben-video", 90)

        // Ben's screen recording comes the other way.
        if await check("Ben's screen recording arrives on Ana's Mac", within: 90, fast: 15, since: "ben-screen", {
            thread(ben.id).contains { $0.sender == ben.id && $0.kind == .screen }
        }), let recording = thread(ben.id).first(where: { $0.sender == ben.id && $0.kind == .screen }) {
            if let file = await fetched(recording, shaMark: "screen-sha", step: "Ana downloads it, identical to what Ben sent") {
                await playable(file, video: true, step: "It plays on Ana's Mac")
            }
        }

        // The walkie-talkie. Opening someone's thread readies the line, so that pressing has
        // nothing to wait for; pressing puts the microphone on; letting go takes it off; nothing is kept.
        mark("ana-talk")
        store.notice = nil
        var began = Date()
        store.warmLine(to: ben.id)
        if await check("Opening Ben's thread gets the line ready", within: 60, { store.line.isConnected && store.line.others == 1 }) {
            say("NOTE the line took " + String(format: "%.1fs", Date().timeIntervalSince(began)) + " to be ready after the thread opened")
            expect("No microphone is on while it waits", !store.line.isTalking && !store.talkLive, "the microphone is on")
            // The pointer reaching the button wakes the microphone; a moment later comes the press.
            store.readyMicrophone()
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            expect("Readying the microphone lets nothing be heard", !store.line.isTalking, "it's open on the line already")
            began = Date()
            store.startTalking(to: ben.id)
            if await check("Ana presses hold to talk and is live", within: 30, alone: true, { store.talkLive && store.line.isTalking }) {
                say("NOTE first press to live: " + String(format: "%.2fs", Date().timeIntervalSince(began)))
            } else {
                say("NOTE hold to talk: " + (store.notice ?? "no reason given"))
            }
            _ = await waitMark("ben-on-line", 45)
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            store.stopTalking()
            await check("Letting go turns the microphone off", within: 15, alone: true, { !store.line.isTalking && !store.talkLive })
            expect("Nothing is recorded or left waiting to send", store.capture.isIdle && !thread(ben.id).contains { $0.isSaidLive }, "something was kept")
            // Again, straight away: the line and the microphone are still to hand.
            began = Date()
            store.startTalking(to: ben.id)
            if await check("Pressing again is live", within: 15, alone: true, { store.talkLive && store.line.isTalking }) {
                say("NOTE second press to live: " + String(format: "%.2fs", Date().timeIntervalSince(began)))
            }
            // A press and release too quick to say anything must leave the microphone off.
            store.stopTalking()
            store.startTalking(to: ben.id)
            store.stopTalking()
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            expect("A quick press and release leaves the microphone off", !store.line.isTalking && store.talkingTo == nil, "the microphone stayed on")
        }
        mark("ana-hung-up")
        store.micIdle?.cancel()
        await store.line.leave()
        _ = await waitMark("ben-line-closed", 60)

        // A voice message, recorded for real with this machine's microphone: record, listen,
        // record again, send, and play it back from the thread.
        store.notice = nil
        store.startRecording(.voice, for: ben.id)
        began = Date()
        while store.capture.recording != .voice, store.notice == nil, Date().timeIntervalSince(began) < 15 {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        if store.capture.recording == .voice {
            pass("Ana records a voice message (a real recording)", Date().timeIntervalSince(began))
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            store.stopRecording()
            if await check("Stopping shows it to her before anything is sent", within: 15, alone: true, { store.capture.reviewing == .voice && store.recordedFile != nil }) {
                await plays(store.recordedFile, step: "She can listen to it before sending")
                store.recordAgain()
                if await check("Record again starts a new one", within: 15, alone: true, { store.capture.recording == .voice }) {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    store.stopRecording()
                    _ = await check("The new one waits to be sent", within: 15, alone: true, { store.capture.reviewing == .voice && store.recordedFile != nil })
                }
                let before = thread(ben.id).filter { $0.kind == .voice }.count
                store.sendRecording()
                if await check("She presses Send and the voice message goes", within: 60, alone: true, {
                    thread(ben.id).filter { $0.kind == .voice }.count > before && store.capture.isIdle
                }), let sent = thread(ben.id).last(where: { $0.kind == .voice && $0.sender != ben.id }) {
                    mark("ana-recorded")
                    store.notice = nil
                    store.toggleVoice(sent)
                    await check("It plays from her thread", within: 20, alone: true, { (store.voicePlayer?.isPlaying ?? false) && (store.voicePlayer?.currentTime ?? 0) > 0.3 })
                    if store.notice != nil { say("NOTE playing: " + (store.notice ?? "")) }
                    store.toggleVoice(sent)
                } else {
                    mark("ana-recorded", "failed")
                }
            } else {
                mark("ana-recorded", "failed")
            }
        } else {
            skip("Ana records a voice message (a real recording)", store.notice ?? "no microphone answered in 15 seconds")
            store.discardRecording()
            mark("ana-recorded", "skipped")
        }

        // A camera message. This machine has no camera: Oye must say so, and nothing may get stuck.
        store.notice = nil
        store.startRecording(.video, for: ben.id)
        began = Date()
        while store.capture.recording != .video, store.notice == nil, Date().timeIntervalSince(began) < 15 {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        if store.capture.recording == .video {
            pass("Ana records a camera message (a real recording)", Date().timeIntervalSince(began))
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            store.stopRecording()
            await check("Stop ends the camera recording", within: 15, alone: true, { store.capture.recording == nil })
            store.discardRecording()
        } else {
            expect("With no camera, Oye says so and nothing is stuck", store.notice != nil && store.capture.isIdle && !store.startingCapture && !store.stoppingCapture,
                   "notice: \(store.notice ?? "none"), idle: \(store.capture.isIdle)")
            say("NOTE camera: " + (store.notice ?? "none"))
        }
        store.notice = nil

        // Showing a screen, for real: record it, send it live, and let it go as a video at the end.
        // Only where this machine lets Oye capture its screen.
        store.notice = nil
        store.startRecording(.screen, for: ben.id)
        began = Date()
        while store.capture.recording != .screen, store.notice == nil, Date().timeIntervalSince(began) < 25 {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        if store.capture.recording == .screen {
            pass("Ana starts showing her screen (a real screen recording)", Date().timeIntervalSince(began))
            mark("ana-show", "live")
            await check("Ana's screen goes out on the line", within: 40, alone: true, { store.showingTo == ben.id && store.line.isShowing })
            if await waitMark("ben-watching", 90) != nil {
                await check("Ana's Mac sees that Ben is watching", within: 20, { store.watchedLive })
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            mark("ana-show-stop")
            began = Date()
            store.stopRecording()
            func waiting() -> Bool { if case .review = store.capture.phase { return true } else { return false } }
            if await check("When Ana stops, it waits for her to send or discard", within: 60, alone: true, { waiting() }) {
                expect("Nothing has been sent yet", !thread(ben.id).contains { $0.sender != ben.id && $0.kind == .screen }, "a screen recording is already in the thread")
                mark("ana-show-sent")
                store.sendRecording()
                await check("She presses Send and it goes", within: 120, alone: true, {
                    thread(ben.id).contains { $0.sender != ben.id && $0.kind == .screen } && store.capture.isIdle
                })
            }
        } else {
            skip("Ana starts showing her screen (a real screen recording)", store.notice ?? "this machine didn't let Oye capture the screen in 25 seconds")
            mark("ana-show", "skipped")
        }
        _ = await waitMark("ben-show-done", 200)

        await trayCheck(ben)

        // The thread, open for real, so the screen can be captured.
        openChat(ben.id)
        mark("shot-now")

        if await waitMark("ben-left", 120) != nil {
            await check("Ben shows as away on Ana's Mac once he quits", within: 60, fast: 8, since: "ben-left", {
                store.person(ben.id).map { !$0.isHere(now: Date()) } ?? false
            })
        }
        shots(open: ben.id)

        store.remove(ben.id)
        await check("Removing Ben takes him off Ana's Mac", within: 20, alone: true, { store.people.isEmpty })
    }

    // MARK: Ben

    private func ben() async {
        store.setName("Ben")
        guard await check("Ben signs in with a new account", within: 40, { store.status == .online }) else { return }
        guard let invite = await waitMark("invite", 90) else {
            fail("Ben gets Ana's invite", "Ana never made one")
            return
        }

        store.join("QQQQ2222")
        await check("A made-up invite code is turned away", within: 20, { store.notice == "Wrong or expired invite" })
        store.notice = nil

        // Both copies start at the same moment here, which no two real people do. Live updates take a
        // few seconds to start flowing after sign-in, so give Ana's that long before joining.
        try? await Task.sleep(nanoseconds: 6_000_000_000)
        mark("ben-joined")
        store.join(invite.text)
        guard await check("Ben joins with Ana's code", within: 30, { store.people.count == 1 }), let ana = store.people.first else { return }
        expect("She's called Ana and shows as here", ana.name == "Ana" && ana.isHere(now: Date()), "name \(ana.name), last seen \(String(describing: ana.lastSeen))")

        guard await check("Ana's text arrives on Ben's Mac", within: 90, fast: 8, since: "ana-text", {
            thread(ana.id).contains { $0.sender == ana.id && $0.kind == .text }
        }) else { return }
        expect("It reads the same", thread(ana.id).first?.body == "Did the deck go out?", "got \(thread(ana.id).first?.body ?? "nothing")")
        expect("It counts as unread", store.unread(from: ana.id) == 1, "unread is \(store.unread(from: ana.id))")
        mark("ben-read")
        store.markRead(ana.id)
        mark("ben-text")
        store.send("Yes, sending it now", to: ana.id)
        await check("Ben's reply is sent", within: 20, { thread(ana.id).contains { $0.sender != ana.id && $0.kind == .text } })

        // Ana's file.
        if await check("Ana's file arrives on Ben's Mac", within: 120, fast: 15, since: "ana-file", { got(.file, from: ana.id) != nil }),
           let file = got(.file, from: ana.id) {
            expect("It keeps its name and size", file.fileName == "Team photo.jpg" && (file.bytes ?? 0) > 0, "name \(file.fileName ?? "none"), \(file.bytes ?? 0) bytes")
            _ = await fetched(file, shaMark: "file-sha", step: "Ben downloads it, identical to what Ana sent")
        }
        mark("ben-file")

        func bigOne() -> Message? { thread(ana.id).first { $0.sender == ana.id && $0.kind == .file && ($0.bytes ?? 0) > 50_000_000 } }
        if await check("Ana's 60 MB file arrives on Ben's Mac", within: 300, since: "ana-big", { bigOne() != nil }), let big = bigOne() {
            _ = await fetched(big, shaMark: "big-sha", step: "Ben downloads all 60 MB, identical to what Ana sent")
        }
        mark("ben-big")

        // From here Ben acts as a stranger: no Oye, no sign-in, just the links.
        if let link = await waitMark("share-link", 120)?.text, !link.isEmpty {
            let page = await stranger(link)
            let html = String(decoding: page.data, as: UTF8.self)
            try? page.data.write(to: dir.appendingPathComponent("page-file.html"))
            expect("A stranger opens the file link and sees who sent what", page.status == 200 && html.contains("Ana sent you a file") && html.contains("Team photo.jpg"), "status \(page.status)")
            expect("The page offers Oye and a way to add Ana", html.contains("Get Oye for Mac") && html.contains("oye://join/" + invite.text), "it doesn't")
            let file = await stranger(link + "/download")
            let want = await waitMark("file-sha", 5)?.text
            expect("The stranger downloads the file, identical to what Ana sent", file.status == 200 && Self.sha(file.data) == want, "status \(file.status), \(file.data.count) bytes")
            let phone = await stranger(link, mac: false)
            expect("On a phone the page says Oye is a Mac app", String(decoding: phone.data, as: UTF8.self).contains("Oye is a Mac app"), "status \(phone.status)")
            let guess = await stranger(Invite.site + "/f/" + String(repeating: "A", count: 38))
            expect("A guessed link gets nothing", guess.status == 410, "status \(guess.status)")
            _ = await stranger(link + "/report", method: "POST")
            let after = await stranger(link + "/download")
            expect("Reporting the file takes it down", after.status == 410, "status \(after.status)")
        } else {
            fail("A stranger opens the file link and sees who sent what", "Ana never made a link")
        }
        if let link = await waitMark("invite-link", 30)?.text {
            let page = await stranger(link)
            try? page.data.write(to: dir.appendingPathComponent("page-join.html"))
            let html = String(decoding: page.data, as: UTF8.self)
            expect("The invite link is a page that says Ana invited you", page.status == 200 && html.contains("Ana invited you to Oye") && html.contains(invite.text), "status \(page.status)")
        }

        // A friend's file stays between the two of them.
        if let path = got(.file, from: ana.id)?.path {
            let nobody = await stranger(Invite.site + "/api/file?key=" + path)
            expect("Without a sign-in, a friend's file can't be fetched", nobody.status == 401, "status \(nobody.status)")
            let other = "p/" + UUID().uuidString.lowercased() + "/" + UUID().uuidString.lowercased() + "/x.bin"
            var refused = false
            do {
                try await store.pull(other, to: scratch("x.bin"))
            } catch FileProblem.notAllowed {
                refused = true
            } catch {}
            expect("Signed in, Ben still can't fetch a file between two other people", refused, "it wasn't refused")
        }
        mark("ben-link")

        if await check("Ana's voice note arrives on Ben's Mac", within: 120, fast: 15, since: "ana-voice", { got(.voice, from: ana.id) != nil }),
           let voice = got(.voice, from: ana.id) {
            if let file = await fetched(voice, shaMark: "voice-sha", step: "Ben downloads it, identical to what Ana sent") {
                await playable(file, video: false, step: "It plays on Ben's Mac")
            }
        }
        mark("ben-voice")

        if await check("Ana's camera message arrives on Ben's Mac", within: 120, fast: 15, since: "ana-video", { got(.video, from: ana.id) != nil }),
           let video = got(.video, from: ana.id) {
            if let file = await fetched(video, shaMark: "video-sha", step: "Ben downloads it, identical to what Ana sent") {
                await playable(file, video: true, step: "It plays on Ben's Mac")
            }
        }
        mark("ben-video")

        // A screen recording, the other way.
        let clip = scratch("screen.mov")
        if await Self.makeMovie(at: clip, seconds: 2) {
            mark("screen-sha", sha(clip))
            mark("ben-screen")
            await send(clip, as: .screen, seconds: 2, to: ana.id, step: "Ben's screen recording uploads")
        } else {
            skip("Ben's screen recording uploads", "couldn't make a video file on this machine")
        }

        // Ana's photo: on this Mac for Ben, and not for someone who isn't signed in.
        if let id = await waitMark("ana-photo", 60)?.text, !id.isEmpty {
            await store.refreshFaces(force: true)
            expect("Ana's photo shows on Ben's Mac", store.photo(for: ana) != nil, "no photo came down")
            if let url = URL(string: Invite.site + "/api/face/" + id),
               let (_, response) = try? await URLSession.shared.data(from: url) {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                expect("Without a sign-in, her photo can't be fetched", status == 401, "status \(status)")
            }
        }

        // Ana starts talking: this Mac should join her line by itself.
        if await check("Ben's Mac joins the line when Ana starts talking", within: 150, fast: 12, since: "ana-talk", {
            store.hearing == ana.id && store.line.isConnected && store.line.others == 1
        }) {
            await check("Ana's voice comes in on Ben's Mac", within: 60, { store.line.hearsVoice })
            await check("Ben's menu bar shows Ana as the one talking", within: 10, { store.voiceFrom == ana.id })
            mark("ben-on-line")
            await check("Ben's Mac leaves the line when Ana hangs up", within: 40, fast: 8, since: "ana-hung-up", {
                store.hearing == nil && !store.line.isOpen
            })
        }
        mark("ben-line-closed")

        // The voice message Ana recorded for real: it arrives, and plays.
        if await waitMark("ana-recorded", 150)?.text == "" {
            func recorded() -> Message? { thread(ana.id).filter { $0.sender == ana.id && $0.kind == .voice }.dropFirst().last }
            if await check("Ana's recorded voice message arrives on Ben's Mac", within: 60, { recorded() != nil }), let message = recorded() {
                store.notice = nil
                store.toggleVoice(message)
                await check("It plays on Ben's Mac", within: 30, alone: true, { (store.voicePlayer?.isPlaying ?? false) && (store.voicePlayer?.currentTime ?? 0) > 0.3 })
                if store.notice != nil { say("NOTE playing: " + (store.notice ?? "")) }
                store.toggleVoice(message)
            }
        }

        // Ana shows her screen. Ben's Mac should offer it and let nothing in until he says so.
        if await waitMark("ana-show", 120)?.text == "live" {
            if await check("Ben's Mac is offered Ana's screen", within: 60, fast: 15, since: "ana-show", { store.showFrom == ana.id }) {
                expect("Nothing of it plays before Ben chooses", !store.watching && store.line.theirScreen == nil, "something was already coming in")
                let chose = Date()
                store.watchNow()
                if await check("Ben chooses Watch now and the picture arrives", within: 40, { store.line.theirScreen != nil }) {
                    say("NOTE the picture took " + String(format: "%.1fs", Date().timeIntervalSince(chose)) + " to arrive after Watch now")
                }
                mark("ben-watching")
                await check("Ben's Mac closes the show when Ana stops", within: 120, fast: 10, since: "ana-show-stop", { store.showFrom == nil })
                func shown() -> Message? { thread(ana.id).first { $0.sender == ana.id && $0.kind == .screen } }
                _ = await waitMark("ana-show-sent", 90)
                if await check("The recording arrives in Ben's thread", within: 150, { shown() != nil }), let video = shown() {
                    if let file = await store.file(for: video) {
                        await playable(file, video: true, step: "It plays on Ben's Mac")
                    } else {
                        fail("It plays on Ben's Mac", "couldn't download it")
                    }
                }
            } else {
                mark("ben-watching")
            }
        }
        mark("ben-show-done")

        // Leave time for the screen to be captured with both of us in the menu bar.
        if await waitMark("shot-now", 30) != nil { try? await Task.sleep(nanoseconds: 8_000_000_000) }
        mark("ben-left")
        await store.signOff(timeout: 4)
        shots(open: ana.id)
    }

    // MARK: Steps

    private func thread(_ id: UUID) -> [Message] { store.conversations.thread(with: id) }

    private func got(_ kind: Message.Kind, from id: UUID) -> Message? {
        thread(id).first { $0.sender == id && $0.kind == kind }
    }

    /// Waits for something to be true. With `since`, measures from the moment the other copy did
    /// its part; with `fast`, taking longer than that is a failure even if it got there, because
    /// it means it only arrived on the 30-second re-read, not live.
    @discardableResult
    private func check(_ step: String, within timeout: Double, fast: Double? = nil, since: String? = nil,
                       alone: Bool = false, _ ready: () -> Bool) async -> Bool {
        let began = Date()
        var happened: Date?
        while Date().timeIntervalSince(began) < timeout {
            if ready() {
                happened = Date()
                break
            }
            // No point waiting on the other copy once it has gone, unless this step doesn't need it.
            if !alone, otherStopped(), !ready() { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard let happened else {
            var why = !alone && otherStopped() ? "the other copy stopped first" : "nothing after \(Int(timeout)) seconds"
            if let notice = store.notice { why += "; Oye says \"\(notice)\"" }
            if case .offline(let reason) = store.status { why += "; status \"\(reason)\"" }
            fail(step, why)
            return false
        }
        var took = happened.timeIntervalSince(began)
        if let since, let from = await waitMark(since, 5) { took = max(0, happened.timeIntervalSince(from.at)) }
        if let fast, took > fast {
            fail(step, String(format: "it got there, but took %.1f seconds: not arriving live", took))
            return true
        }
        pass(step, took)
        return true
    }

    private func expect(_ step: String, _ ok: Bool, _ why: @autoclosure () -> String) {
        if ok { pass(step, nil) } else { fail(step, why()) }
    }

    /// Sends a made file the way a recording is sent.
    private func send(_ file: URL, as kind: Capture.Kind, seconds: Double, to id: UUID, step: String) async {
        let began = Date()
        do {
            try await store.upload(file, kind: kind.messageKind, name: nil, seconds: seconds, contentType: kind.contentType, to: id)
            pass(step, Date().timeIntervalSince(began))
        } catch {
            fail(step, String(describing: error).prefix(300).description)
        }
    }

    /// Downloads what a message points at and compares it, byte for byte, with what was sent.
    private func fetched(_ message: Message, shaMark: String, step: String) async -> URL? {
        let began = Date()
        guard let url = await store.file(for: message), let data = try? Data(contentsOf: url) else {
            fail(step, "couldn't download it" + (store.notice.map { "; Oye says \"\($0)\"" } ?? ""))
            return nil
        }
        let took = Date().timeIntervalSince(began)
        let want = await waitMark(shaMark, 5)?.text
        if Self.sha(data) == want {
            pass(step, took, "\(data.count) bytes")
        } else {
            fail(step, "\(data.count) bytes arrived, but they differ from what was sent")
        }
        return url
    }

    private func playable(_ file: URL, video: Bool, step: String) async {
        if video {
            let asset = AVURLAsset(url: file)
            let tracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
            let length = (try? await asset.load(.duration).seconds) ?? 0
            expect(step, !tracks.isEmpty && length > 1, "\(tracks.count) video tracks, \(length) seconds")
        } else {
            let length = (try? AVAudioPlayer(contentsOf: file))?.duration ?? 0
            expect(step, length > 2, "\(length) seconds of sound")
        }
    }

    /// Really plays a sound file through this machine's output and watches the time move.
    private func plays(_ file: URL?, step: String) async {
        guard let file, let player = try? AVAudioPlayer(contentsOf: file) else {
            fail(step, "no file, or not a sound file")
            return
        }
        let length = player.duration
        guard player.prepareToPlay(), player.play() else {
            fail(step, "it wouldn't start (\(length) seconds long)")
            return
        }
        try? await Task.sleep(nanoseconds: 800_000_000)
        expect(step, length > 2 && player.currentTime > 0.3, "\(length) seconds long, at \(player.currentTime) after 0.8 seconds")
        player.stop()
    }

    /// The drop tray, walked through as a drag would: a file on the drag pasteboard and the pointer
    /// brought near the faces. What can't be done here is the drag itself, by hand.
    private func trayCheck(_ ben: Person) async {
        guard let faces = faces() else {
            skip("A file dragged near the faces opens the tray", "no menu bar on this machine")
            return
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("oye-tray-check.txt")
        try? Data("dropped through the tray".utf8).write(to: file)
        guard let span = faces.rowOnScreen else {
            skip("A file dragged near the faces opens the tray", "the faces aren't on screen on this machine")
            return
        }
        faces.forgetDrag()
        let board = NSPasteboard(name: .drag)
        board.clearContents()
        board.writeObjects([file as NSURL])
        faces.dragFollowed(mouse: NSPoint(x: span.midX, y: span.minY - 420))
        expect("Far from the faces, a dragged file opens nothing", !faces.trayIsOpen, "the tray opened")
        faces.dragFollowed(mouse: NSPoint(x: span.midX, y: span.minY - 110))
        guard faces.trayIsOpen else {
            fail("A file dragged near the faces opens the tray", "it didn't open; faces at \(span)")
            return
        }
        pass("A file dragged near the faces opens the tray", 0)
        faces.dragFollowed(mouse: NSPoint(x: span.midX - 150, y: span.minY - 120))
        expect("Sliding left aims at Ben", faces.trayTitle == "Drop to Ben", "it says \"\(faces.trayTitle)\"")
        faces.dragFollowed(mouse: NSPoint(x: span.midX + 150, y: span.minY - 120))
        expect("Sliding right aims at a link for anyone", faces.trayTitle == "Drop for a link", "it says \"\(faces.trayTitle)\"")
        faces.dragFollowed(mouse: NSPoint(x: span.midX - 150, y: span.minY - 120))
        let before = thread(ben.id).filter { $0.kind == .file }.count
        faces.dropOnTray([file])
        expect("Dropping closes the tray", !faces.trayIsOpen, "it stayed open")
        await check("The file dropped on the tray reaches Ben's thread", within: 60, alone: true, {
            thread(ben.id).filter { $0.kind == .file }.count > before
        })
        faces.forgetDrag()
    }

    private func shots(open id: UUID) {
        Shots.saveStrip(store: store, open: id, to: dir.appendingPathComponent(role.rawValue + "-faces.png"))
        Shots.save(ChatView(store: store, personID: id), to: dir.appendingPathComponent(role.rawValue + "-chat.png"))
    }

    /// A plain web request with no sign-in, as a browser on a Mac or a phone would make.
    private func stranger(_ url: String, mac: Bool = true, method: String = "GET") async -> (status: Int, data: Data) {
        guard let address = URL(string: url) else { return (0, Data()) }
        var request = URLRequest(url: address)
        request.httpMethod = method
        request.setValue(mac ? "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
                             : "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
                         forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession(configuration: .ephemeral).data(for: request) else { return (0, Data()) }
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    // MARK: Notes

    private func say(_ line: String) {
        let text = role.rawValue + " " + line + "\n"
        FileHandle.standardError.write(Data(text.utf8))
        let url = dir.appendingPathComponent(role.rawValue + ".log")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        } else {
            try? Data(text.utf8).write(to: url)
        }
    }

    private func pass(_ step: String, _ took: Double?, _ detail: String = "") {
        var line = "PASS " + step
        if let took { line += String(format: " (%.1fs)", took) }
        if !detail.isEmpty { line += " [" + detail + "]" }
        say(line)
    }

    private func fail(_ step: String, _ why: String) {
        failures += 1
        say("FAIL " + step + ": " + why)
    }

    private func skip(_ step: String, _ why: String) { say("SKIP " + step + ": " + why) }

    /// A note for the other copy: when it was left, and maybe a word.
    private func mark(_ name: String, _ text: String = "") {
        let body = String(Date().timeIntervalSince1970) + "\n" + text
        try? Data(body.utf8).write(to: dir.appendingPathComponent(name + ".mark"), options: .atomic)
    }

    private func readMark(_ name: String) -> (at: Date, text: String)? {
        guard let body = try? String(contentsOf: dir.appendingPathComponent(name + ".mark"), encoding: .utf8) else { return nil }
        let parts = body.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first, let seconds = Double(first) else { return nil }
        return (Date(timeIntervalSince1970: seconds), parts.count > 1 ? String(parts[1]) : "")
    }

    private func waitMark(_ name: String, _ timeout: Double) async -> (at: Date, text: String)? {
        let began = Date()
        while Date().timeIntervalSince(began) < timeout {
            if let found = readMark(name) { return found }
            if otherStopped() { return readMark(name) }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return readMark(name)
    }

    private func otherStopped() -> Bool {
        FileManager.default.fileExists(atPath: dir.appendingPathComponent(other.rawValue + "-stopped.mark").path)
    }

    // MARK: Files to send

    private func scratch(_ name: String) -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("oye-live-" + UUID().uuidString.lowercased(), isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(name)
    }

    private func sha(_ file: URL) -> String { (try? Data(contentsOf: file)).map(Self.sha) ?? "" }

    private static func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// A file of random bytes.
    private static func makeBig(at url: URL, megabytes: Int) -> Bool {
        var data = Data(count: megabytes * 1024 * 1024)
        let filled = data.withUnsafeMutableBytes { bytes -> Bool in
            guard let base = bytes.baseAddress else { return false }
            return SecRandomCopyBytes(kSecRandomDefault, bytes.count, base) == errSecSuccess
        }
        return filled && (try? data.write(to: url)) != nil
    }

    /// A few seconds of a quiet tone, in the format voice notes are recorded in.
    private static func makeTone(at url: URL, seconds: Double) -> Bool {
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1
        ]
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings)
            let frames = AVAudioFrameCount(44_100 * seconds)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames),
                  let samples = buffer.floatChannelData?[0] else { return false }
            buffer.frameLength = frames
            for i in 0..<Int(frames) { samples[i] = Float(sin(Double(i) * 2 * Double.pi * 440 / 44_100) * 0.2) }
            try file.write(from: buffer)
        } catch {
            return false
        }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// A short QuickTime movie of plain frames, the kind of file camera and screen recordings are.
    private static func makeMovie(at url: URL, seconds: Int) async -> Bool {
        let width = 640, height = 400
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return false }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ])
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)
        let rate: Int32 = 10
        for frame in 0..<(seconds * Int(rate)) {
            var waited = 0
            while !input.isReadyForMoreMediaData, waited < 300 {
                try? await Task.sleep(nanoseconds: 10_000_000)
                waited += 1
            }
            var made: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &made)
            guard let buffer = made else { return false }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                memset(base, Int32(60 + (frame * 6) % 160), CVPixelBufferGetBytesPerRow(buffer) * height)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: rate)) else { return false }
        }
        input.markAsFinished()
        await writer.finishWriting()
        return writer.status == .completed
    }
}
