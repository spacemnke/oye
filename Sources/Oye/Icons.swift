import SwiftUI
import OyeCore

/// The icons from the designs, drawn from the same paths (an 18-point box unless said otherwise).
struct Icon: View {
    enum Kind {
        case mic, clip, wave, file, play, camera, screen, stop, close, trash, send, photo, link

        var path: String {
            switch self {
            case .mic: return "M9 2a2.5 2.5 0 0 1 2.5 2.5v4a2.5 2.5 0 0 1-5 0v-4A2.5 2.5 0 0 1 9 2zM3.5 9a5.5 5.5 0 0 0 11 0M9 14.5V16"
            case .clip: return "M14 8.5l-5.2 5.2a3.2 3.2 0 0 1-4.5-4.5L9.8 3.7a2.1 2.1 0 0 1 3 3L7.6 11.9a1 1 0 0 1-1.5-1.5L10.8 5.8"
            case .wave: return "M3 7v4M6 4.5v9M9 6.5v5M12 3v12M15 7v4"
            case .file: return "M4.5 2h6l3 3v11h-9zM10.5 2v3h3"
            case .play: return "M3 1.5l9 5.5-9 5.5z"
            case .camera: return "M2.5 5.5h8.5a1.5 1.5 0 0 1 1.5 1.5v4a1.5 1.5 0 0 1-1.5 1.5H2.5A1.5 1.5 0 0 1 1 11V7a1.5 1.5 0 0 1 1.5-1.5zM12.5 8l4-2.2v6.4l-4-2.2"
            case .screen: return "M2.5 3h13a1 1 0 0 1 1 1v8a1 1 0 0 1-1 1h-13a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1zM6 16h6M9 13v3"
            case .stop: return "M5 4h8a1 1 0 0 1 1 1v8a1 1 0 0 1-1 1H5a1 1 0 0 1-1-1V5a1 1 0 0 1 1-1z"
            case .close: return "M5 5l8 8M13 5l-8 8"
            case .trash, .send, .photo, .link: return ""
            }
        }

        /// The filled icons are Apple's own symbols, so they match the rest of the Mac.
        var symbol: String? {
            switch self {
            case .mic: return "mic.fill"
            case .camera: return "video.fill"
            case .clip, .file: return "doc.fill"
            case .wave: return "waveform"
            case .trash: return "trash.fill"
            case .send: return "arrow.up"
            case .photo: return "camera.fill"
            case .link: return "link"
            default: return nil
            }
        }

        var box: CGFloat { self == .play ? 14 : 18 }
        var stroke: CGFloat {
            switch self {
            case .wave: return 1.9
            case .file: return 1.6
            default: return 1.7
            }
        }
    }

    let kind: Kind
    var size: CGFloat? = nil

    var body: some View {
        let side = size ?? kind.box
        let shape = IconShape(d: kind.path, box: kind.box)
        Group {
            if let symbol = kind.symbol {
                Image(systemName: symbol)
                    .font(.system(size: side * 0.86, weight: kind == .send || kind == .wave || kind == .link ? .bold : .regular))
            } else if kind == .screen {
                ScreenGlyph().fill()
            } else if kind == .play || kind == .stop {
                shape.fill()
            } else {
                shape.stroke(style: StrokeStyle(lineWidth: kind.stroke * side / kind.box, lineCap: .round, lineJoin: .round))
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}

private struct IconShape: Shape {
    let d: String
    let box: CGFloat

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / box
        var path = Path()
        for run in SVGPath.runs(d) {
            guard let first = run.points.first else { continue }
            path.move(to: CGPoint(x: rect.minX + first.x * scale, y: rect.minY + first.y * scale))
            for point in run.points.dropFirst() {
                path.addLine(to: CGPoint(x: rect.minX + point.x * scale, y: rect.minY + point.y * scale))
            }
            if run.closed { path.closeSubpath() }
        }
        return path
    }
}

/// A filled screen on its stand, in an 18-point box.
private struct ScreenGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let k = min(rect.width, rect.height) / 18
        func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ radius: CGFloat) -> Path {
            Path(roundedRect: CGRect(x: rect.minX + x * k, y: rect.minY + y * k, width: w * k, height: h * k), cornerRadius: radius * k, style: .continuous)
        }
        var path = r(1.2, 2.4, 15.6, 10.4, 2.2)
        path.addPath(r(7.6, 12.6, 2.8, 2.4, 0))
        path.addPath(r(4.9, 14.7, 8.2, 1.6, 0.8))
        return path
    }
}
