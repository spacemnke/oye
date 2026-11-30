import SwiftUI
import AppKit

/// The Mac's own frosted material: what's behind the window shows through, blurred.
struct Frost: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        view.appearance = NSAppearance(named: .aqua)
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// What every panel, card and window of Oye's sits on: frosted, warm, with a light edge.
struct PanelBack: View {
    var radius: CGFloat = Theme.panelRadius
    var shadow: Double = 0.10
    /// Drawing straight to a picture (the demo screenshots) can't show what's behind a window.
    static let frosted = ProcessInfo.processInfo.environment["OYE_SHOTS"] == nil

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            // The shadow belongs to the panel's shape alone, not to everything inside it.
            shape.fill(Theme.soft).shadow(color: Theme.ink.opacity(shadow), radius: 40, x: 0, y: 30)
            if Self.frosted {
                Frost().clipShape(shape)
                shape.fill(Theme.soft.opacity(0.55))
            }
            shape.stroke(Self.frosted ? Color.white.opacity(0.7) : Theme.line, lineWidth: 1)
        }
    }
}

/// The soft rounded panel from the designs, with room around it for its shadow.
struct PanelShell<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(Theme.panelPadding)
            .frame(width: Theme.panelWidth)
            .background(PanelBack())
            .padding(.horizontal, Theme.shadowRoom)
            .padding(.bottom, Theme.shadowRoom + 30)
            .padding(.top, 4)
            .environment(\.colorScheme, .light)
    }
}

/// Sizes itself to its content up to a cap, and no taller. The thread uses it to hug its bubbles
/// until there are too many, then scroll.
struct CapHeight: Layout {
    var cap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let ideal = content.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? ideal.width, height: min(ideal.height, cap))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}
