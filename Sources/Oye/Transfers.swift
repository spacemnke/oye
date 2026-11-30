import Foundation
import AppKit
import Supabase
import OyeCore

/// A file on its way up.
struct Transfer: Identifiable, Equatable {
    let id: UUID
    /// Who it's for. Nil for a link anyone can open.
    let to: UUID?
    let name: String
    var sent: Int
    let size: Int

    var fraction: Double { size > 0 ? min(1, Double(sent) / Double(size)) : 0 }
}

enum FileProblem: Error {
    case empty, tooBig, tooMuchWaiting, expired, notAllowed
    case refused(Int)
}

/// Talking to Oye's file server (cloudflare/worker.js): files go up in parts and come down whole.
extension Store {
    private struct Started: Decodable {
        let key: String
        let upload: String
        let part: Int
        let link: String?
    }

    private struct PartDone: Codable {
        let partNumber: Int
        let etag: String
    }

    private struct StartBody: Encodable {
        let to: String?
        let name: String
        let size: Int
        let type: String
        let `extension`: String
        let invite: String?
    }

    private struct FinishBody: Encodable {
        let key: String
        let upload: String
        let parts: [PartDone]
    }

    private struct Finished: Decodable {
        let key: String
        let size: Int
    }

    private static func serverURL(_ path: String, _ query: [(String, String)] = []) -> URL {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        var text = Backend.files.absoluteString + "/" + path
        if !query.isEmpty {
            text += "?" + query.map { key, value in
                key + "=" + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
            }.joined(separator: "&")
        }
        return URL(string: text)!
    }

    /// A request that says who you are, so the server can check you're allowed.
    private func signed(_ url: URL, method: String) async throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        let token = try await client.auth.session.accessToken
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return request
    }

    private static func problem(_ status: Int) -> FileProblem {
        switch status {
        case 403: return .notAllowed
        case 410: return .expired
        case 413: return .tooBig
        case 429: return .tooMuchWaiting
        default: return .refused(status)
        }
    }

    private static func answer<T: Decodable>(_ request: URLRequest, body: Data? = nil) async throws -> T {
        let result: (Data, URLResponse)
        if let body {
            result = try await URLSession.shared.upload(for: request, from: body)
        } else {
            result = try await URLSession.shared.data(for: request)
        }
        let status = (result.1 as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw problem(status) }
        return try JSONDecoder().decode(T.self, from: result.0)
    }

    /// Sends a file up in parts, reading it a part at a time. `to` is the friend it's for; without
    /// one it becomes a link anyone can open. Returns where it is on the server, and that link.
    func push(_ file: URL, name: String, type: String, to: UUID?, invite: String? = nil) async throws -> (key: String, link: String?, size: Int) {
        let size = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int) ?? 0
        guard size > 0 else { throw FileProblem.empty }
        guard size <= Files.largest else { throw FileProblem.tooBig }

        let transfer = Transfer(id: UUID(), to: to, name: name, sent: 0, size: size)
        transfers.append(transfer)
        defer { transfers.removeAll { $0.id == transfer.id } }

        var start = try await signed(Self.serverURL("api/upload/start"), method: "POST")
        start.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let asking = StartBody(to: to?.uuidString.lowercased(), name: name, size: size, type: type,
                               extension: file.pathExtension, invite: invite)
        let started: Started = try await Self.answer(start, body: try JSONEncoder().encode(asking))

        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var done: [PartDone] = []
        for (index, piece) in Files.parts(size: size, part: started.part).enumerated() {
            try handle.seek(toOffset: UInt64(piece.offset))
            guard let data = try handle.read(upToCount: piece.length), data.count == piece.length else {
                throw FileProblem.refused(0)
            }
            done.append(try await pushPart(data, number: index + 1, of: started))
            if let at = transfers.firstIndex(where: { $0.id == transfer.id }) {
                transfers[at].sent = piece.offset + piece.length
            }
        }

        var finish = URLRequest(url: Self.serverURL("api/upload/finish"))
        finish.httpMethod = "POST"
        finish.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let closing = FinishBody(key: started.key, upload: started.upload, parts: done)
        let finished: Finished = try await Self.answer(finish, body: try JSONEncoder().encode(closing))
        return (finished.key, started.link, finished.size)
    }

    /// One part, tried up to four times: a blip in the connection costs a retry, not the file.
    private func pushPart(_ data: Data, number: Int, of started: Started) async throws -> PartDone {
        var request = URLRequest(url: Self.serverURL("api/upload/part", [("key", started.key), ("upload", started.upload), ("n", String(number))]))
        request.httpMethod = "PUT"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        var last: Error = FileProblem.refused(0)
        for attempt in 0..<4 {
            if attempt > 0 { try await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000) }
            do {
                let part: PartDone = try await Self.answer(request, body: data)
                return part
            } catch {
                last = error
            }
        }
        throw last
    }

    /// Brings a friend's file down to `target`. Only the two people it's between are let in.
    func pull(_ key: String, to target: URL) async throws {
        let request = try await signed(Self.serverURL("api/file", [("key", key)]), method: "GET")
        let (arrived, response) = try await URLSession.shared.download(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            try? FileManager.default.removeItem(at: arrived)
            throw Self.problem(status)
        }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: arrived, to: target)
    }
}

// MARK: Faces

/// Your photo and your people's: small square pictures kept on the file server and on this Mac.
extension Store {
    private static var facesFolder: URL {
        let folder = Prefs.folder("Faces", in: .applicationSupportDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func faceFile(_ id: UUID) -> URL { facesFolder.appendingPathComponent(id.uuidString.lowercased() + ".jpg") }
    private static func faceKey(_ id: UUID) -> String { "oye.face." + id.uuidString.lowercased() }

    /// Asks the server for anyone's photo that's new or changed. Not more than every two minutes
    /// unless forced; what's already on this Mac shows straight away.
    func refreshFaces(force: Bool = false) async {
        guard !Self.isDemo, let me else { return }
        let everyone = [me] + people
        var changed = false
        for person in everyone where photos[person.id] == nil {
            if let saved = NSImage(contentsOf: Self.faceFile(person.id)) {
                photos[person.id] = saved
                changed = true
            }
        }
        if changed { objectWillChange.send() }
        guard force || Date().timeIntervalSince(facesChecked) > 120 else { return }
        facesChecked = Date()
        for person in everyone {
            guard var request = try? await signed(Self.serverURL("api/face/" + person.id.uuidString.lowercased()), method: "GET") else { return }
            if photos[person.id] != nil, let have = Prefs.store.string(forKey: Self.faceKey(person.id)) {
                request.setValue(have, forHTTPHeaderField: "If-None-Match")
            }
            request.cachePolicy = .reloadIgnoringLocalCacheData
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse else { continue }
            if http.statusCode == 200, let image = NSImage(data: data) {
                try? data.write(to: Self.faceFile(person.id))
                Prefs.store.set(http.value(forHTTPHeaderField: "ETag"), forKey: Self.faceKey(person.id))
                photos[person.id] = image
                objectWillChange.send()
            } else if http.statusCode == 404, photos[person.id] != nil {
                forgetFace(person.id)
            }
        }
    }

    private func forgetFace(_ id: UUID) {
        try? FileManager.default.removeItem(at: Self.faceFile(id))
        Prefs.store.removeObject(forKey: Self.faceKey(id))
        photos[id] = nil
        objectWillChange.send()
    }

    /// Asks which picture to use as your photo.
    func choosePhoto() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Use photo"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await setPhoto(url) }
    }

    /// Makes the picture a small square and puts it on the server for your people. True if it went.
    @discardableResult
    func setPhoto(_ url: URL) async -> Bool {
        guard let me, !Self.isDemo, !savingPhoto else { return false }
        guard let image = NSImage(contentsOf: url), let data = Self.squareJPEG(image, side: 320) else {
            notice = "That file isn't a picture Oye can use."
            return false
        }
        savingPhoto = true
        defer { savingPhoto = false }
        do {
            var request = try await signed(Self.serverURL("api/face"), method: "PUT")
            request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
            let (body, response) = try await URLSession.shared.upload(for: request, from: data)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw FileProblem.refused((response as? HTTPURLResponse)?.statusCode ?? 0) }
            struct Saved: Decodable { let etag: String }
            try? data.write(to: Self.faceFile(me.id))
            Prefs.store.set((try? JSONDecoder().decode(Saved.self, from: body))?.etag, forKey: Self.faceKey(me.id))
            photos[me.id] = NSImage(data: data)
            objectWillChange.send()
            return true
        } catch {
            notice = "Your photo didn't save. Try again."
            return false
        }
    }

    /// Back to your initials on a colour.
    func removePhoto() {
        guard let me, !Self.isDemo else { return }
        forgetFace(me.id)
        Task {
            guard let request = try? await signed(Self.serverURL("api/face"), method: "DELETE") else { return }
            _ = try? await URLSession.shared.data(for: request)
        }
    }

    /// The middle square of a picture, scaled down, as a JPEG.
    static func squareJPEG(_ image: NSImage, side: Int) -> Data? {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let short = min(source.width, source.height)
        guard short > 0,
              let cropped = source.cropping(to: CGRect(x: (source.width - short) / 2, y: (source.height - short) / 2, width: short, height: short)),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let small = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: small).representation(using: .jpeg, properties: [.compressionFactor: 0.82])
    }
}
