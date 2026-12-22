import SwiftUI

/// What a sidebar row shows beside its title: an SF Symbol, or one of Mindora's line icons where no
/// symbol fits (the I-beam, the m, the vault page, the agents graph, the notch).
enum SidebarIcon: Hashable, Sendable {
    case symbol(String)
    case ibeam, mark, vault, agents, notch
    /// A line-drawn m (BShell's Assistant icon): two arches, not the brand mark.
    case mLine
}

/// A sidebar icon at the row's text size, in the row's colour. Line icons use a 1.5 pt stroke to
/// sit with the symbols at medium weight.
struct SidebarGlyph: View {
    let icon: SidebarIcon
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 16
    @ScaledMetric(relativeTo: .body) private var symbolSize: CGFloat = 14

    var body: some View {
        Group {
            switch icon {
            case .symbol(let name):
                Image(systemName: name)
                    .font(.system(size: symbolSize, weight: .medium))
            case .ibeam:
                IBeamIcon().stroke(style: stroke)
            case .mLine:
                MLineIcon().stroke(style: stroke)
            case .mark:
                MindoraMarkLayer(.m).fill(.foreground)
            case .vault:
                VaultIcon().stroke(style: stroke)
                    .overlay(VaultIcon.Bar().fill(.foreground))
            case .agents:
                AgentsIcon().stroke(style: stroke)
            case .notch:
                NotchIcon().stroke(style: stroke)
                    .overlay(NotchIcon.Cutout().fill(.foreground))
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }

    private var stroke: StrokeStyle {
        StrokeStyle(lineWidth: max(1, side * 1.5 / 16), lineCap: .round, lineJoin: .round)
    }
}

/// Shapes drawn on a 16-point grid and scaled to their rect.
private protocol GridShape: Shape {
    nonisolated func draw(_ path: inout Path)
}

extension GridShape {
    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        draw(&path)
        let scale = min(rect.width, rect.height) / 16
        return path.applying(
            CGAffineTransform(translationX: rect.midX - 8 * scale, y: rect.midY - 8 * scale).scaledBy(x: scale, y: scale))
    }
}

/// A text cursor: a stem with serifs.
private nonisolated struct IBeamIcon: GridShape {
    func draw(_ path: inout Path) {
        path.move(to: CGPoint(x: 8, y: 2))
        path.addLine(to: CGPoint(x: 8, y: 14))
        path.move(to: CGPoint(x: 5.25, y: 2))
        path.addLine(to: CGPoint(x: 10.75, y: 2))
        path.move(to: CGPoint(x: 5.25, y: 14))
        path.addLine(to: CGPoint(x: 10.75, y: 14))
    }
}

/// Two arches side by side, a lowercase m in line (BShell).
private nonisolated struct MLineIcon: GridShape {
    func draw(_ path: inout Path) {
        for left in [3.0, 8.0] {
            path.move(to: CGPoint(x: left, y: 13))
            path.addLine(to: CGPoint(x: left, y: 7.5))
            path.addArc(center: CGPoint(x: left + 2.5, y: 7.5), radius: 2.5, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
            path.addLine(to: CGPoint(x: left + 5, y: 13))
        }
    }
}

/// A page with a title bar: the vault.
private nonisolated struct VaultIcon: GridShape {
    func draw(_ path: inout Path) {
        path.addRoundedRect(in: CGRect(x: 3, y: 1.75, width: 10, height: 12.5), cornerSize: CGSize(width: 2.25, height: 2.25))
    }

    nonisolated struct Bar: GridShape {
        func draw(_ path: inout Path) {
            path.addRoundedRect(in: CGRect(x: 5.5, y: 4.4, width: 5, height: 1.7), cornerSize: CGSize(width: 0.85, height: 0.85))
        }
    }
}

/// Three connected nodes: agents.
private nonisolated struct AgentsIcon: GridShape {
    func draw(_ path: inout Path) {
        let r: CGFloat = 1.9
        let a = CGPoint(x: 3.6, y: 4), b = CGPoint(x: 12.4, y: 4), c = CGPoint(x: 8, y: 12.4)
        for p in [a, b, c] { path.addEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)) }
        func edge(_ from: CGPoint, _ to: CGPoint) {
            let dx = to.x - from.x, dy = to.y - from.y, length = (dx * dx + dy * dy).squareRoot()
            let ux = dx / length, uy = dy / length
            path.move(to: CGPoint(x: from.x + ux * r, y: from.y + uy * r))
            path.addLine(to: CGPoint(x: to.x - ux * r, y: to.y - uy * r))
        }
        edge(a, b)
        edge(a, c)
        edge(b, c)
    }
}

/// A screen with the notch at the top: the notch hub.
private nonisolated struct NotchIcon: GridShape {
    func draw(_ path: inout Path) {
        path.addRoundedRect(in: CGRect(x: 1.75, y: 3, width: 12.5, height: 10), cornerSize: CGSize(width: 2, height: 2))
    }

    nonisolated struct Cutout: GridShape {
        func draw(_ path: inout Path) {
            path.addRoundedRect(in: CGRect(x: 5.75, y: 3, width: 4.5, height: 2.4), cornerSize: CGSize(width: 1, height: 1))
        }
    }
}

// MARK: - Previews

#Preview("Sidebar icons") {
    HStack(spacing: 14) {
        ForEach([SidebarIcon.symbol("waveform"), .symbol("mic"), .ibeam, .mark, .vault, .symbol("cpu"), .agents, .notch, .symbol("gearshape")], id: \.self) {
            SidebarGlyph(icon: $0)
        }
    }
    .padding()
    .foregroundStyle(Palette.text)
    .background(Palette.surface)
}
