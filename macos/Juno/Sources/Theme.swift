import AppKit
import SwiftUI

/// Juno's three colour themes (Settings › Appearance). Each one tints the controls, the orb and the
/// logo, and swaps the Dock icon while Juno runs.
enum JunoTheme: String, CaseIterable, Identifiable {
    case mono, aurora, ember, lagoon
    var id: String { rawValue }

    var name: String {
        switch self {
        case .mono: return "Monochrome"
        case .aurora: return "Aurora"
        case .ember: return "Ember"
        case .lagoon: return "Lagoon"
        }
    }
    var blurb: String {
        switch self {
        case .mono: return "Greys only; the accent is the text colour."
        case .aurora: return "Cyan, violet and pink. The original."
        case .ember: return "Warm coral, amber and rose."
        case .lagoon: return "Calm green, teal and sky blue."
        }
    }
    /// Gradient stops, top-left to bottom-right (sRGB).
    var stops: [(Double, Double, Double)] {
        switch self {
        case .mono: return [(0.93, 0.93, 0.94), (0.55, 0.55, 0.57), (0.20, 0.20, 0.21)]
        case .aurora: return [(0.22, 0.74, 0.97), (0.49, 0.36, 1.00), (0.96, 0.45, 0.71)]
        case .ember: return [(1.00, 0.72, 0.28), (0.98, 0.42, 0.33), (0.86, 0.25, 0.52)]
        case .lagoon: return [(0.38, 0.88, 0.55), (0.10, 0.70, 0.70), (0.20, 0.50, 0.95)]
        }
    }
    var colors: [Color] { stops.map { Color(.sRGB, red: $0.0, green: $0.1, blue: $0.2) } }
    var nsColors: [NSColor] { stops.map { NSColor(srgbRed: $0.0, green: $0.1, blue: $0.2, alpha: 1) } }
    /// The control tint: the text colour in Monochrome; otherwise the middle stop.
    var accent: Color { self == .mono ? Mono.text : colors[1] }

    /// Juno is monochrome (the colour themes are kept only so older settings still read).
    static var current: JunoTheme { .mono }
}

private struct JunoThemeKey: EnvironmentKey {
    static let defaultValue: JunoTheme = .mono
}

private struct AmoledKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var junoTheme: JunoTheme {
        get { self[JunoThemeKey.self] }
        set { self[JunoThemeKey.self] = newValue }
    }
    /// AMOLED: pure black backgrounds, no vibrancy (Settings › Appearance › Background).
    var amoled: Bool {
        get { self[AmoledKey.self] }
        set { self[AmoledKey.self] = newValue }
    }
}

/// Applies the chosen theme to a window's views: the environment value plus the control tint.
struct Themed: ViewModifier {
    @AppStorage("junoTheme") private var themeID = JunoTheme.aurora.rawValue
    @AppStorage("junoBackground") private var background = "theme"
    @AppStorage(JunoPalette.key) private var paletteID = JunoPalette.pulse.rawValue
    func body(content: Content) -> some View {
        let theme = JunoTheme.mono
        let amoled = background == "amoled"
        content
            .environment(\.junoTheme, theme)
            .environment(\.amoled, amoled)
            .tint(Mono.accent)
            .fontDesign(paletteID == JunoPalette.grid.rawValue ? .monospaced : .default)
            .background(amoled ? Color.black : Color.clear)
            .toolbarBackground(amoled ? AnyShapeStyle(Color.black) : AnyShapeStyle(.bar), for: .windowToolbar)
            .toolbarBackground(amoled ? .visible : .automatic, for: .windowToolbar)
            .preferredColorScheme(amoled ? .dark : nil)
            .onChange(of: themeID) { _, _ in IconArt.applyDockIcon() }
            .onChange(of: background) { _, _ in AppearanceMode.apply() }
    }
}

extension View {
    /// Sidebars and lists: pure black, no vibrancy, under AMOLED.
    func amoledList() -> some View { modifier(AmoledList()) }
    /// Panels and cards: near-black under AMOLED instead of the system grey.
    func panelBackground<S: Shape>(in shape: S) -> some View { modifier(PanelBackground(shape: shape)) }
    /// Window-level backgrounds (the root, the control bar): pure black under AMOLED.
    func surface<S: ShapeStyle>(_ style: S) -> some View { modifier(Surface(style: AnyShapeStyle(style))) }
}

struct Surface: ViewModifier {
    let style: AnyShapeStyle
    @Environment(\.amoled) private var amoled
    func body(content: Content) -> some View { content.background(amoled ? AnyShapeStyle(Color.black) : style) }
}

struct AmoledList: ViewModifier {
    @Environment(\.amoled) private var amoled
    func body(content: Content) -> some View {
        if amoled { content.scrollContentBackground(.hidden).background(Color.black) } else { content }
    }
}

struct PanelBackground<S: Shape>: ViewModifier {
    let shape: S
    @Environment(\.amoled) private var amoled
    func body(content: Content) -> some View {
        if amoled { content.background(Color(white: 0.055), in: shape) } else { content.background(.background.secondary, in: shape) }
    }
}

extension View {
    func junoThemed() -> some View { modifier(Themed()) }
}

/// The window's colour tokens (dark and light follow the window's appearance). The names are historical: since
/// v0.15 they follow the chosen palette (Settings › Appearance › Theme); under Monochrome and Pulse they are the
/// original greys, and the accent is the text colour.
enum Mono {
    private static func dyn(_ pick: @escaping (JunoPalette.Tokens) -> UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { a in
            let dark = a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return JunoPalette.nsColor(pick(JunoPalette.current.tokens(dark: dark)))
        })
    }
    static let bg = dyn { $0.bg }
    static let surface = dyn { $0.surface }
    static let raised = dyn { $0.raised }
    static let line = dyn { $0.line }
    static let text = dyn { $0.text }
    static let muted = dyn { $0.muted }
    static let faint = dyn { $0.faint }
    static let you = dyn { $0.you }
    static let hover = dyn { $0.hover }
    static let sel = dyn { $0.sel }
    /// Controls (toggles, the selected radio, focus): the text colour except under Grid.
    static let accent = dyn { $0.accent }
    /// A panel card's outline: the line colour, or none under Paper (panels are set apart by space).
    static let panelLine = Color(nsColor: NSColor(name: nil) { a in
        let dark = a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return JunoPalette.current == .paper ? .clear : JunoPalette.nsColor(JunoPalette.current.tokens(dark: dark).line)
    })
}

/// v0.15 (owner's pick, 12 Dec 2026): four colour themes, each with a dark and a light mode, chosen only in
/// Settings › Appearance. Pulse is the default. The island always stays black.
/// - Monochrome: the classic greys of 0.14.
/// - Pulse: the same grey window; only the voice line has colour, and it shows the state
///   (cyan listening, violet thinking, amber speaking).
/// - Grid: a restrained phosphor green, monospaced type and a faint glow on the line.
/// - Paper: warm paper or graphite, no panel outlines, serif replies, a thinner line.
enum JunoPalette: String, CaseIterable, Identifiable {
    case mono, pulse, grid, paper
    var id: String { rawValue }
    static let key = "junoPalette"
    static let changed = Notification.Name("junoPaletteChanged")

    var name: String {
        switch self {
        case .mono: return "Monochrome"
        case .pulse: return "Pulse"
        case .grid: return "Grid"
        case .paper: return "Paper"
        }
    }
    var blurb: String {
        switch self {
        case .mono: return "Greys only"
        case .pulse: return "The line shows state"
        case .grid: return "Phosphor, mono type"
        case .paper: return "Quiet and bookish"
        }
    }

    struct Tokens {
        var bg, surface, raised, line, text, muted, faint, you, hover, sel, accent: UInt32
    }

    private static let monoDark = Tokens(bg: 0x0A0A0A, surface: 0x121212, raised: 0x1A1A1A, line: 0x262626, text: 0xEDEDED,
                                         muted: 0x8A8A8A, faint: 0x5A5A5A, you: 0x1F1F1F, hover: 0x1C1C1C, sel: 0x232323, accent: 0xEDEDED)
    private static let monoLight = Tokens(bg: 0xFAFAFA, surface: 0xFFFFFF, raised: 0xF2F2F2, line: 0xE4E4E4, text: 0x111111,
                                          muted: 0x6B6B6B, faint: 0xA3A3A3, you: 0xECECEC, hover: 0xEFEFEF, sel: 0xE9E9E9, accent: 0x111111)

    func tokens(dark: Bool) -> Tokens {
        switch (self, dark) {
        case (.mono, true), (.pulse, true): return Self.monoDark
        case (.mono, false), (.pulse, false): return Self.monoLight
        case (.grid, true):
            return Tokens(bg: 0x050807, surface: 0x0A0F0C, raised: 0x0F1612, line: 0x18271E, text: 0xCFE9D6, muted: 0x6F9079,
                          faint: 0x4A6553, you: 0x0E1B14, hover: 0x0D1A13, sel: 0x10231A, accent: 0x3BE07E)
        case (.grid, false):
            return Tokens(bg: 0xF3F6F3, surface: 0xFBFDFB, raised: 0xE9EFEA, line: 0xD3DED5, text: 0x0C1E12, muted: 0x4D6654,
                          faint: 0x8EA393, you: 0xE3ECE5, hover: 0xE5EEE7, sel: 0xDDEBE0, accent: 0x11753A)
        case (.paper, true):
            return Tokens(bg: 0x161514, surface: 0x1A1917, raised: 0x211F1C, line: 0x2B2926, text: 0xE9E5DE, muted: 0x9A948A,
                          faint: 0x67615A, you: 0x221F1C, hover: 0x1E1C1A, sel: 0x25231F, accent: 0xE9E5DE)
        case (.paper, false):
            return Tokens(bg: 0xF6F3EE, surface: 0xF1EDE6, raised: 0xEAE5DD, line: 0xDDD6CB, text: 0x1F1C18, muted: 0x6E675E,
                          faint: 0xA39B90, you: 0xEAE4DB, hover: 0xEEE9E2, sel: 0xE7E0D6, accent: 0x1F1C18)
        }
    }

    /// The voice line's colour. Pulse: by state; Grid: phosphor; Paper: soft ink; Monochrome: the text colour.
    func voiceInk(_ tone: PresenceTone, dark: Bool) -> UInt32 {
        switch self {
        case .pulse:
            switch tone {
            case .listening: return dark ? 0x4FD6EC : 0x0B8AA3
            case .thinking: return dark ? 0xA08CFF : 0x5B46D6
            case .speaking: return dark ? 0xFFB45E : 0xC06A12
            case .rest: return tokens(dark: dark).text
            }
        case .grid: return tokens(dark: dark).accent
        case .paper: return dark ? 0xC9C3B9 : 0x4A453E
        case .mono: return tokens(dark: dark).text
        }
    }

    static func nsColor(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
    static func css(_ hex: UInt32) -> String { String(format: "#%06X", hex) }

    /// The chosen palette, cached (the colour providers read it on every draw). Pulse unless the owner picked another.
    nonisolated(unsafe) private static var cache: JunoPalette?
    static var current: JunoPalette {
        if let c = cache { return c }
        let p = JunoPalette(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .pulse
        cache = p
        return p
    }

    /// Choose a palette: saved, then every open window redraws with it.
    @MainActor static func set(_ p: JunoPalette) {
        guard p != current else { return }
        UserDefaults.standard.set(p.rawValue, forKey: key)
        cache = p
        refreshWindows()
        NotificationCenter.default.post(name: changed, object: nil)
    }

    /// The colour tokens are dynamic NSColors: AppKit and SwiftUI resolve them again when the appearance changes, so
    /// a palette change re-applies the appearance (the opposite one for a moment, then the chosen one).
    @MainActor static func refreshWindows() {
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        NSApp.appearance = NSAppearance(named: dark ? .aqua : .darkAqua)
        AppearanceMode.apply()
    }
}

/// What the voice line is showing, for its colour (Pulse).
enum PresenceTone { case rest, listening, thinking, speaking }

/// Light/dark: follow the system, or force one (Settings › Appearance).
enum AppearanceMode: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
    @MainActor static func apply() {
        // The -JunoAppearance launch argument (screenshots) wins over the saved choice.
        let forced = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["JunoAppearance"] as? String
        let amoled = UserDefaults.standard.string(forKey: "junoBackground") == "amoled"
        for w in NSApp.windows where !(w is NSPanel) {
            w.backgroundColor = amoled ? .black : .windowBackgroundColor
            // Let the window show through the toolbar: always on the main window, whose side panels start under
            // the title bar (an opaque light title bar clipped their tops); elsewhere only for AMOLED black.
            w.titlebarAppearsTransparent = amoled || w.frameAutosaveName == "JunoMain"
        }
        if amoled && forced == nil { NSApp.appearance = NSAppearance(named: .darkAqua); return }
        switch forced ?? UserDefaults.standard.string(forKey: "junoAppearanceMode") ?? "system" {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }
}

/// The Juno logo: a glassy rounded square in the theme's gradient with a bold breeze mark. Drawn in
/// code, so the app icon (make_icon) and the in-app logo are the same artwork.
enum IconArt {
    /// Juno's icon: a black squircle with one white wave (flat, one rise and fall, flat). Same for every theme.
    static func draw(theme: JunoTheme, size: CGFloat, inset fullBleed: Bool = false) {
        let s = size / 1024
        let inset: CGFloat = fullBleed ? 0 : 100 * s
        let rect = NSRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
        let w = rect.width, h = rect.height
        let radius = w * 0.229
        let shape = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        let ctx = NSGraphicsContext.current!
        if !fullBleed {
            ctx.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
            shadow.shadowBlurRadius = 28 * s
            shadow.shadowOffset = NSSize(width: 0, height: -12 * s)
            shadow.set()
            NSColor.black.setFill()
            shape.fill()
            ctx.restoreGraphicsState()
        }
        NSGradient(colors: [NSColor(white: 0x2a / 255, alpha: 1), NSColor(white: 0x05 / 255, alpha: 1)])!.draw(in: shape, angle: -90)
        NSColor(white: 0x3a / 255, alpha: 1).setStroke()
        shape.lineWidth = max(1, w / 96)
        shape.stroke()
        // The wave, from the 100-unit design (M20 58 L36 58 C44 58 44 30 52 30 C60 30 58 70 66 70 C71 70 72 58 80 58).
        func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            NSPoint(x: rect.minX + (x - 2) / 96 * w, y: rect.maxY - (y - 2) / 96 * h)
        }
        let wave = NSBezierPath()
        wave.move(to: p(20, 58))
        wave.line(to: p(36, 58))
        wave.curve(to: p(52, 30), controlPoint1: p(44, 58), controlPoint2: p(44, 30))
        wave.curve(to: p(66, 70), controlPoint1: p(60, 30), controlPoint2: p(58, 70))
        wave.curve(to: p(80, 58), controlPoint1: p(71, 70), controlPoint2: p(72, 58))
        wave.lineWidth = 5 / 96 * w
        wave.lineCapStyle = .round
        wave.lineJoinStyle = .round
        NSColor.white.setStroke()
        wave.stroke()
    }

    /// The menu bar glyph: the same wave as a one-colour template (macOS tints it for light and dark bars).
    static func menuBarGlyph() -> NSImage {
        let img = NSImage(size: NSSize(width: 22, height: 15), flipped: true) { r in
            let sx = r.width / 24, sy = r.height / 16
            func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x * sx, y: y * sy) }
            let wave = NSBezierPath()
            wave.move(to: p(1, 10)); wave.line(to: p(6, 10))
            wave.curve(to: p(11, 3), controlPoint1: p(8, 10), controlPoint2: p(8, 3))
            wave.curve(to: p(16, 14), controlPoint1: p(14, 3), controlPoint2: p(13, 14))
            wave.curve(to: p(23, 10), controlPoint1: p(18, 14), controlPoint2: p(18, 10))
            wave.lineWidth = 1.7
            wave.lineCapStyle = .round
            wave.lineJoinStyle = .round
            NSColor.black.setStroke()
            wave.stroke()
            return true
        }
        img.isTemplate = true
        return img
    }

    static func image(theme: JunoTheme, size: CGFloat, fullBleed: Bool = false) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
            draw(theme: theme, size: size, inset: fullBleed)
            return true
        }
    }

    static func png(theme: JunoTheme, size: Int) -> Data? {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        draw(theme: theme, size: CGFloat(size))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    /// The bundle icon is Aurora; other themes show their own icon in the Dock while Juno runs.
    @MainActor static func applyDockIcon() {
        NSApp.applicationIconImage = nil   // one icon for every theme: the bundle's
    }
}

/// The logo as a SwiftUI view.
struct JunoLogo: View {
    var size: CGFloat = 96
    @Environment(\.junoTheme) private var theme
    var body: some View {
        Image(nsImage: IconArt.image(theme: theme, size: size * 2))
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .accessibilityLabel("Juno")
    }
}
