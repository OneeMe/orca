import SwiftUI

enum OrcaTheme {
    static let canvas = Color(red: 0.051, green: 0.055, blue: 0.063)
    static let sidebar = Color(red: 0.065, green: 0.074, blue: 0.086)
    static let panel = Color(red: 0.09, green: 0.1, blue: 0.12)
    static let selected = Color(red: 0.16, green: 0.19, blue: 0.23)
    static let border = Color.white.opacity(0.10)
    static let muted = Color(red: 0.67, green: 0.70, blue: 0.75)
    static let ink = Color(red: 0.94, green: 0.95, blue: 0.97)
    static let blue = Color(red: 0.35, green: 0.69, blue: 1)
    static let corner: CGFloat = 20
}

extension View {
    func orcaGlass<S: InsettableShape>(_ shape: S) -> some View {
        background {
            shape.fill(.ultraThinMaterial)
                .overlay { shape.fill(OrcaTheme.selected.opacity(0.45)) }
                .overlay { shape.strokeBorder(OrcaTheme.border) }
        }
    }

    func orcaCard() -> some View {
        padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(OrcaTheme.panel, in: RoundedRectangle(cornerRadius: OrcaTheme.corner))
            .overlay { RoundedRectangle(cornerRadius: OrcaTheme.corner).strokeBorder(OrcaTheme.border) }
    }

    func orcaSheet() -> some View {
        presentationBackground {
            Rectangle().fill(.ultraThinMaterial)
                .overlay(OrcaTheme.canvas.opacity(0.72))
        }
    }
}

struct OrcaCloseItem: ToolbarContent {
    let title: LocalizedStringKey
    var disabled = false
    let action: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button(title, systemImage: "xmark", role: .cancel, action: action)
                .disabled(disabled)
        }
    }
}

struct OrcaAvatar: View {
    let name: String
    var size: CGFloat = 40
    var host = false

    var body: some View {
        Text(name.prefix(host ? 2 : 1).uppercased())
            .font(.system(size: size * 0.42, weight: .bold, design: .rounded))
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .foregroundStyle(host ? OrcaTheme.ink : OrcaTheme.canvas)
            .frame(width: size, height: size)
            .background {
                RoundedRectangle(cornerRadius: size * 0.32)
                    .fill(tone.gradient)
            }
            .overlay {
                RoundedRectangle(cornerRadius: size * 0.32)
                    .strokeBorder(.white.opacity(0.15))
            }
            .accessibilityHidden(true)
    }

    private var tone: Color {
        if host { return OrcaTheme.selected }
        let palette: [Color] = [.mint, .orange, .cyan, .pink, .purple, .yellow, .teal]
        let hash = name.utf8.reduce(0) { ($0 * 33 + Int($1)) % palette.count }
        return palette[hash]
    }
}
