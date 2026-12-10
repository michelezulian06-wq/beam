// Beam — il linguaggio visivo dell'app.
//
// Viene dall'icona: un punto di luce su blu notte da cui parte un fascio
// ciano. Il ciano è l'unico colore d'accento (azioni, selezione, Claude al
// lavoro); arancio = tocca a te, rosso = fermo/errore, verde = va bene.
// Il "fascio" che attraversa il testo è l'unico movimento decorativo:
// dice che Claude sta lavorando.

import SwiftUI
import AppKit

enum BeamTheme {
    /// il fascio: azioni, selezione, lavoro in corso
    static let accent = Color(red: 0.24, green: 0.66, blue: 0.98)
    /// il blu profondo del fascio, per numeri e segni pieni
    static let deep = Color(red: 0.13, green: 0.42, blue: 0.86)
    /// il punto di luce
    static let glow = Color(red: 0.55, green: 0.95, blue: 1.0)
    static let wait = Color.orange
    static let stop = Color.red
    static let fine = Color.green

    /// fondo dei riquadri: un velo sul fondo della finestra
    static let panel = Color.primary.opacity(0.035)
    static let line = Color.primary.opacity(0.08)
}

/* il punto di luce dell'icona; pulsa piano quando qualcosa è in corso */
struct BeamDot: View {
    var size: CGFloat = 8
    var color: Color = BeamTheme.accent
    var live = true
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var on = false
    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .shadow(color: color.opacity(live ? (on ? 0.9 : 0.35) : 0), radius: on ? size * 0.9 : size * 0.4)
            .scaleEffect(live && on && !reduce ? 1.15 : 1)
            .onAppear {
                guard live, !reduce else { return }
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { on = true }
            }
    }
}

/* un fascio di luce che attraversa il testo mentre Claude lavora */
struct BeamSweep: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var phase: CGFloat = 0
    func body(content: Content) -> some View {
        content
            .overlay {
                if !reduce {
                    GeometryReader { g in
                        LinearGradient(colors: [.clear, BeamTheme.glow, .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: max(g.size.width * 0.45, 40))
                            .offset(x: -max(g.size.width * 0.45, 40) + phase * (g.size.width + max(g.size.width * 0.45, 40)))
                    }
                    .mask(content)
                    .allowsHitTesting(false)
                }
            }
            .onAppear {
                guard !reduce else { return }
                withAnimation(.linear(duration: 1.5).repeatForever(autoreverses: false)) { phase = 1 }
            }
    }
}

extension View {
    func beamSweep() -> some View { modifier(BeamSweep()) }

    /// un riquadro della Panoramica o dei profili
    func beamPanel(padding: CGFloat = 16, radius: CGFloat = 14) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(BeamTheme.panel))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).stroke(BeamTheme.line))
    }
}

/* titolo di una parte di pagina, con un'azione facoltativa a destra */
struct PanelHeader<Trailing: View>: View {
    let title: String
    var count: Int? = nil
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.headline)
            if let count, count > 0 {
                Text("\(count)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            trailing
        }
    }
}

extension PanelHeader where Trailing == EmptyView {
    init(_ title: String, count: Int? = nil) {
        self.title = title
        self.count = count
        self.trailing = EmptyView()
    }
}

/* "2 min fa", "ieri" */
func agoText(_ d: Date) -> String {
    let s = Int(Date().timeIntervalSince(d))
    if s < 45 { return "adesso" }
    if s < 3600 { return "\(max(1, s / 60)) min fa" }
    if Calendar.current.isDateInToday(d) { return timeShort.string(from: d) }
    if Calendar.current.isDateInYesterday(d) { return "ieri" }
    return dayShort.string(from: d)
}

let timeShort: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f }()
let dayShort: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "it_IT"); f.dateFormat = "d MMM"; return f }()

/* un messaggio breve in basso, che sparisce da solo */
struct Toast: View {
    let text: String
    let error: Bool
    var dismiss: (() -> Void)?
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: error ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(error ? BeamTheme.stop : BeamTheme.fine)
            Text(text).lineLimit(2)
            if let dismiss { Button("OK", action: dismiss).buttonStyle(.borderless) }
        }
        .font(.callout)
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().stroke(BeamTheme.line))
        .shadow(color: .black.opacity(0.25), radius: 12, y: 5)
    }
}
