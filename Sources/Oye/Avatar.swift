import AppKit
import SwiftUI
import OyeCore

/// People's faces: their photo in a circle, or a coloured circle with their initials until they have one.
enum Avatar {
    /// One face, drawn into `rect` in the current graphics context.
    static func draw(_ person: Person, photo: NSImage?, in rect: NSRect, alpha: CGFloat = 1) {
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(ovalIn: rect).addClip()
        if let photo {
            // Fill the circle, cropping the longer side.
            let from = photo.size
            let side = min(from.width, from.height)
            let source = NSRect(x: (from.width - side) / 2, y: (from.height - side) / 2, width: side, height: side)
            photo.draw(in: rect, from: source, operation: .sourceOver, fraction: alpha)
        } else {
            Theme.faces[person.colourIndex(of: Theme.faces.count)].withAlphaComponent(alpha).setFill()
            rect.fill()
            let letters = person.initials as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: Theme.nsFont(rect.height * (letters.length > 1 ? 0.4 : 0.48), .bold),
                .foregroundColor: NSColor.white.withAlphaComponent(alpha)
            ]
            let size = letters.size(withAttributes: attributes)
            letters.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    /// While the screen is recording, Oye's icon becomes a stop button.
    static func stopImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            Theme.accentNS.setFill()
            NSBezierPath(ovalIn: NSRect(x: 1, y: 1, width: 16, height: 16)).fill()
            NSColor.white.setFill()
            NSBezierPath(roundedRect: NSRect(x: 6, y: 6, width: 6, height: 6), xRadius: 1, yRadius: 1).fill()
            return true
        }
        image.isTemplate = false
        return image
    }

    /// While your screen is going out: an indigo pill with a stop square and the time. Click to stop.
    static func stopPill(_ time: String) -> NSImage {
        let text = time as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold),
            .foregroundColor: NSColor.white
        ]
        let size = text.size(withAttributes: attributes)
        let width = ceil(9 + 8 + 6 + size.width + 10)
        let image = NSImage(size: NSSize(width: width, height: 20), flipped: false) { rect in
            Theme.accentNS.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10).fill()
            NSColor.white.setFill()
            NSBezierPath(roundedRect: NSRect(x: 9, y: 6, width: 8, height: 8), xRadius: 2, yRadius: 2).fill()
            text.draw(at: NSPoint(x: 23, y: (20 - size.height) / 2), withAttributes: attributes)
            return true
        }
        image.isTemplate = false
        return image
    }

    /// Your own face, at the end of the row and a little apart from it: it opens Oye's panel.
    /// Before you've signed in there's nobody to draw, so it's an empty dashed circle.
    static func selfImage(_ me: Person?, photo: NSImage?, ringed: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 28, height: FaceStrip.height), flipped: false) { _ in
            let side = ringed ? FaceStrip.openFace : FaceStrip.face
            let rect = NSRect(x: (28 - side) / 2, y: (FaceStrip.height - side) / 2, width: side, height: side)
            if let me {
                Avatar.draw(me, photo: photo, in: rect)
            } else {
                NSColor.labelColor.withAlphaComponent(0.7).setStroke()
                let empty = NSBezierPath(ovalIn: rect.insetBy(dx: 0.6, dy: 0.6))
                empty.lineWidth = 1.2
                empty.setLineDash([2.4, 2.2], count: 2, phase: 0)
                empty.stroke()
            }
            if ringed {
                NSColor.labelColor.setStroke()
                let ring = NSBezierPath(ovalIn: rect.insetBy(dx: -1.1, dy: -1.1))
                ring.lineWidth = 1.1
                ring.stroke()
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    /// Oye's own menu bar icon: a ring with a dot beside it. A template, so macOS tints it.
    static func homeImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 20, height: 18), flipped: false) { _ in
            NSColor.black.setStroke()
            let ring = NSBezierPath(ovalIn: NSRect(x: 2.5, y: 2.5, width: 11, height: 11))
            ring.lineWidth = 2.4
            ring.stroke()
            NSColor.black.setFill()
            NSBezierPath(ovalIn: NSRect(x: 13.5, y: 11, width: 5, height: 5)).fill()
            return true
        }
        image.isTemplate = true
        return image
    }
}

/// The row of faces in the menu bar, as in the designs: overlapping, with the open one a little
/// larger inside a ring. One image, so the faces can overlap; `frames` says where each one is.
struct FaceStrip {
    static let height: CGFloat = 24
    static let face: CGFloat = 19
    static let openFace: CGFloat = 20.5
    static let overlap: CGFloat = 4
    static let pad: CGFloat = 5

    /// More people than this and the rest go behind "+N".
    static let most = 6
    static let chipGap: CGFloat = 4

    let people: [Person]
    let open: UUID?
    /// How many people are behind "+N".
    var more = 0
    /// One of them has something new for you.
    var moreUnread = false

    private var facesWidth: CGFloat {
        CGFloat(people.count) * Self.face - CGFloat(max(people.count - 1, 0)) * Self.overlap
    }

    var width: CGFloat {
        guard !people.isEmpty else { return 0 }
        return Self.pad * 2 + facesWidth + (more > 0 ? Self.chipGap + chipWidth : 0)
    }

    private var chipWidth: CGFloat { more > 9 ? 23 : Self.face }

    /// Where "+N" sits, after the last face.
    var chip: NSRect? {
        guard more > 0, !people.isEmpty else { return nil }
        return NSRect(x: Self.pad + facesWidth + Self.chipGap, y: (Self.height - Self.face) / 2, width: chipWidth, height: Self.face)
    }

    /// Whether this x is on "+N" and not on a face.
    func isMore(at x: CGFloat) -> Bool {
        guard let chip else { return false }
        return x >= chip.minX - Self.chipGap / 2
    }

    /// Where each face sits, left to right (the slot, before the open one grows).
    var frames: [(person: Person, rect: NSRect)] {
        people.enumerated().map { at, person in
            let x = Self.pad + CGFloat(at) * (Self.face - Self.overlap)
            return (person, NSRect(x: x, y: (Self.height - Self.face) / 2, width: Self.face, height: Self.face))
        }
    }

    /// Whose face is at this x (in the strip's own points).
    func person(at x: CGFloat) -> Person? {
        // Later faces sit on top, so look from the right.
        frames.reversed().first { x >= $0.rect.minX && x <= $0.rect.maxX }?.person
            ?? frames.min { abs($0.rect.midX - x) < abs($1.rect.midX - x) }?.person
    }

    func image(photo: @escaping (Person) -> NSImage?, here: @escaping (Person) -> Bool, unread: @escaping (Person) -> Bool,
               live: @escaping (Person) -> Bool = { _ in false }) -> NSImage {
        let frames = self.frames
        let open = self.open
        let image = NSImage(size: NSSize(width: max(width, 1), height: Self.height), flipped: false) { _ in
            guard let context = NSGraphicsContext.current else { return false }
            // The open face is drawn last so it sits on top.
            let order = frames.filter { $0.person.id != open } + frames.filter { $0.person.id == open }
            for (person, slot) in order {
                let isOpen = person.id == open
                let grow = isOpen || live(person) ? (Self.openFace - Self.face) / 2 : 0
                let rect = slot.insetBy(dx: -grow, dy: -grow)
                // Cut a gap out of whatever is underneath, so faces read as separate.
                context.compositingOperation = .destinationOut
                NSColor.black.setFill()
                let ringed = isOpen || live(person)
                NSBezierPath(ovalIn: rect.insetBy(dx: ringed ? -1.6 : -1.0, dy: ringed ? -1.6 : -1.0)).fill()
                context.compositingOperation = .sourceOver
                if isOpen || live(person) {
                    // The ring around the open face, in the menu bar's own text colour. Indigo
                    // while a line is live with them.
                    (live(person) ? Theme.accentNS : NSColor.labelColor).setStroke()
                    let ring = NSBezierPath(ovalIn: rect.insetBy(dx: -1.1, dy: -1.1))
                    ring.lineWidth = 1.1
                    ring.stroke()
                }
                Avatar.draw(person, photo: photo(person), in: rect, alpha: here(person) || isOpen ? 1 : 0.45)
                if unread(person), !isOpen {
                    let dot = NSRect(x: rect.maxX - 6.5, y: rect.maxY - 6.5, width: 7, height: 7)
                    context.compositingOperation = .destinationOut
                    NSBezierPath(ovalIn: dot.insetBy(dx: -1, dy: -1)).fill()
                    context.compositingOperation = .sourceOver
                    Theme.accentNS.setFill()
                    NSBezierPath(ovalIn: dot).fill()
                }
            }
            if let chip = self.chip {
                // "+N", in the menu bar's own text colour so it works on light and dark bars.
                NSColor.labelColor.withAlphaComponent(0.16).setFill()
                NSBezierPath(roundedRect: chip, xRadius: chip.height / 2, yRadius: chip.height / 2).fill()
                let text = "+\(self.more)" as NSString
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: Theme.nsFont(9.5, .semibold),
                    .foregroundColor: NSColor.labelColor
                ]
                let size = text.size(withAttributes: attributes)
                text.draw(at: NSPoint(x: chip.midX - size.width / 2, y: chip.midY - size.height / 2), withAttributes: attributes)
                if self.moreUnread {
                    let dot = NSRect(x: chip.maxX - 5.5, y: chip.maxY - 6.5, width: 7, height: 7)
                    context.compositingOperation = .destinationOut
                    NSBezierPath(ovalIn: dot.insetBy(dx: -1, dy: -1)).fill()
                    context.compositingOperation = .sourceOver
                    Theme.accentNS.setFill()
                    NSBezierPath(ovalIn: dot).fill()
                }
            }
            return true
        }
        image.isTemplate = false
        return image
    }
}

/// A face in a panel.
struct FaceView: View {
    let person: Person
    var photo: NSImage?
    var size: CGFloat = 46

    var body: some View {
        Group {
            if let photo {
                Image(nsImage: photo)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    Color(nsColor: Theme.faces[person.colourIndex(of: Theme.faces.count)])
                    Text(person.initials)
                        .font(Theme.font(size * 0.38, .bold))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}
