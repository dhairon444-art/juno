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
    @AppStorage(JunoPalette.key) private var paletteID = JunoPalette.mono.rawValue
    func body(content: Content) -> some View {
        let theme = JunoTheme.mono
        let amoled = background == "amoled"
        let palette = JunoPalette.saved(paletteID)
        content
            .environment(\.junoTheme, theme)
            .environment(\.amoled, amoled)
            .environment(\.junoPalette, palette)
            .tint(Mono.accent)
            .fontDesign(palette.styled ? .monospaced : .default)
            .toggleStyle(PaletteToggleStyle())
            .overlay { PaletteTexture(palette: palette).allowsHitTesting(false).ignoresSafeArea() }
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
/// v0.15 they follow the chosen palette (Settings › Appearance › Theme); under Monochrome they are the original
/// greys, and the accent is the text colour.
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
    /// A panel card's outline (the frame colour under Atomic and Grid).
    static let panelLine = dyn { $0.frame }
    static let frame = dyn { $0.frame }
    static let accentInk = dyn { $0.accentInk }
    static let trace = dyn { $0.trace }
}

/// v0.16 (owner's picks, 12 Dec 2026): three themes, each with a dark and a light mode, chosen only in
/// Settings › Appearance. Monochrome is the default; orange Pulse and Paper were removed (a saved "pulse" or
/// "paper" reads as Monochrome). The island always stays black.
/// - Monochrome: the plain greys.
/// - Atomic: a 1950s atomic-age terminal: pale cyan phosphor on deep navy, yellow for anything you can press,
///   typewriter headings, scanlines, double-framed panels and an oscilloscope voice line. Light: an operator's
///   manual (cream stock, navy ink, yellow tabs, halftone dots).
/// - Grid: a green phosphor terminal: all monospaced, a faint falling-glyph texture, glow, prompts and bracket
///   buttons. Light: green-bar printout paper.
enum JunoPalette: String, CaseIterable, Identifiable {
    case mono, atomic, grid
    var id: String { rawValue }
    static let key = "junoPalette"
    static let changed = Notification.Name("junoPaletteChanged")

    var name: String {
        switch self {
        case .mono: return "Monochrome"
        case .atomic: return "Atomic"
        case .grid: return "Grid"
        }
    }
    var blurb: String {
        switch self {
        case .mono: return "Plain greys"
        case .atomic: return "Retro terminal, cyan and yellow"
        case .grid: return "Green phosphor terminal"
        }
    }
    /// Themes with terminal character: framed panels, mono type, textures.
    var styled: Bool { self != .mono }

    struct Tokens {
        var bg, surface, raised, line, text, muted, faint, you, hover, sel, accent: UInt32
        /// Panel frames (Atomic: the double rule and title band; Grid: the outline and corner ticks).
        var frame: UInt32 = 0
        /// Text on the accent (the primary button, the selected tab).
        var accentInk: UInt32 = 0
        /// The voice line and live trace.
        var trace: UInt32 = 0
    }

    private static let monoDark = Tokens(bg: 0x0A0A0A, surface: 0x121212, raised: 0x1A1A1A, line: 0x262626, text: 0xEDEDED,
                                         muted: 0x8A8A8A, faint: 0x5A5A5A, you: 0x1F1F1F, hover: 0x1C1C1C, sel: 0x232323, accent: 0xEDEDED,
                                         frame: 0x262626, accentInk: 0x0A0A0A, trace: 0xEDEDED)
    private static let monoLight = Tokens(bg: 0xFAFAFA, surface: 0xFFFFFF, raised: 0xF2F2F2, line: 0xE4E4E4, text: 0x111111,
                                          muted: 0x6B6B6B, faint: 0xA3A3A3, you: 0xECECEC, hover: 0xEFEFEF, sel: 0xE9E9E9, accent: 0x111111,
                                          frame: 0xE4E4E4, accentInk: 0xFFFFFF, trace: 0x111111)

    func tokens(dark: Bool) -> Tokens {
        switch (self, dark) {
        case (.mono, true): return Self.monoDark
        case (.mono, false): return Self.monoLight
        case (.atomic, true):
            return Tokens(bg: 0x06111A, surface: 0x0A1A26, raised: 0x0E2232, line: 0x163A4C, text: 0xC6F6FF, muted: 0x6FAFC2,
                          faint: 0x4A7E90, you: 0x10283A, hover: 0x0D2030, sel: 0x0E2232, accent: 0xF4D24A,
                          frame: 0x2D6F88, accentInk: 0x1A1404, trace: 0x9FF0FF)
        case (.atomic, false):
            return Tokens(bg: 0xECEBDD, surface: 0xF5F3E6, raised: 0xE4E2D2, line: 0x9DB0BC, text: 0x132E44, muted: 0x4C6578,
                          faint: 0x7E8F9A, you: 0xE0E4DA, hover: 0xE8E6D8, sel: 0xE4E2D2, accent: 0xE8C230,
                          frame: 0x1F4A68, accentInk: 0x132E44, trace: 0x1F4A68)
        case (.grid, true):
            return Tokens(bg: 0x030806, surface: 0x06100A, raised: 0x0A1A10, line: 0x123B22, text: 0xBDF7CD, muted: 0x5FA877,
                          faint: 0x3E6E4E, you: 0x0A1C12, hover: 0x08160D, sel: 0x0A1A10, accent: 0x3BE07E,
                          frame: 0x1E6B3C, accentInk: 0x02140A, trace: 0x5DF09A)
        case (.grid, false):
            return Tokens(bg: 0xF1F5EF, surface: 0xF8FBF6, raised: 0xE3EDE2, line: 0xB7CCB9, text: 0x0C2E18, muted: 0x46684F,
                          faint: 0x86A08C, you: 0xE2EDE2, hover: 0xE8F0E7, sel: 0xE3EDE2, accent: 0x16793C,
                          frame: 0x2F6E45, accentInk: 0xFFFFFF, trace: 0x16793C)
        }
    }

    /// The voice line's colour: the theme's trace (Monochrome: the text colour). Same for every state.
    func voiceInk(_ tone: PresenceTone, dark: Bool) -> UInt32 { tokens(dark: dark).trace }
    /// Phosphor glow on the voice line (dark terminal themes only).
    func lineGlows(dark: Bool) -> Bool { styled && dark }

    static func nsColor(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
    static func color(_ hex: UInt32) -> Color { Color(nsColor: nsColor(hex)) }
    static func css(_ hex: UInt32) -> String { String(format: "#%06X", hex) }

    /// A saved choice, or Monochrome (also for the removed "pulse" and "paper").
    static func saved(_ raw: String?) -> JunoPalette { JunoPalette(rawValue: raw ?? "") ?? .mono }

    /// The chosen palette, cached (the colour providers read it on every draw).
    nonisolated(unsafe) private static var cache: JunoPalette?
    static var current: JunoPalette {
        if let c = cache { return c }
        let p = saved(UserDefaults.standard.string(forKey: key))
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

/// What the voice line is showing.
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

// MARK: - v0.16 theme character (Atomic, Grid): more than colours

private struct JunoPaletteKey: EnvironmentKey { static let defaultValue: JunoPalette = .mono }
extension EnvironmentValues {
    /// The chosen theme (set by Themed at each window's root), for views that draw its character.
    var junoPalette: JunoPalette {
        get { self[JunoPaletteKey.self] }
        set { self[JunoPaletteKey.self] = newValue }
    }
}

enum PaletteFont {
    /// Atomic's headings: a typewriter face, as on a 1950s manual; Grid and Monochrome: the system face
    /// (Grid's whole window is monospaced already).
    static func heading(_ p: JunoPalette, _ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        p == .atomic ? .custom("American Typewriter", size: size + 0.5).weight(weight == .regular ? .regular : .bold)
                     : .system(size: size, weight: weight)
    }
}

/// Toggles: Monochrome keeps the macOS switch; Atomic draws a lever block (OFF | ON, the side that is on in yellow);
/// Grid writes it like a terminal: [■■ ON ] or [ OFF □□].
struct PaletteToggleStyle: ToggleStyle {
    @Environment(\.junoPalette) private var palette
    func makeBody(configuration: Configuration) -> some View {
        switch palette {
        case .mono:
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
        case .atomic:
            HStack {
                configuration.label
                Spacer(minLength: 8)
                HStack(spacing: 0) {
                    Text("OFF").frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(configuration.isOn ? Color.clear : Mono.raised)
                        .foregroundStyle(configuration.isOn ? Mono.faint : Mono.text)
                    Text("ON").frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(configuration.isOn ? Mono.accent : Color.clear)
                        .foregroundStyle(configuration.isOn ? Mono.accentInk : Mono.faint)
                }
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .frame(width: 50, height: 20)
                .clipShape(RoundedRectangle(cornerRadius: 3))
                .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Mono.frame, lineWidth: 2))
                .contentShape(Rectangle())
                .onTapGesture { configuration.isOn.toggle() }
                .accessibilityElement().accessibilityAddTraits(.isButton)
                .accessibilityValue(configuration.isOn ? "on" : "off")
            }
        case .grid:
            HStack {
                configuration.label
                Spacer(minLength: 8)
                Text(configuration.isOn ? "[\u{25A0}\u{25A0} ON ]" : "[ OFF \u{25A1}\u{25A1}]")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(configuration.isOn ? Mono.accent : Mono.muted)
                    .contentShape(Rectangle())
                    .onTapGesture { configuration.isOn.toggle() }
                    .accessibilityElement().accessibilityAddTraits(.isButton)
                    .accessibilityValue(configuration.isOn ? "on" : "off")
            }
        }
    }
}

/// The screen texture over a window: Atomic dark scanlines and a tube vignette, Atomic light halftone dots, Grid dark
/// scanlines with a faint falling-glyph field, Grid light green-bar printer bands. All under ~10% so text stays crisp.
struct PaletteTexture: View {
    let palette: JunoPalette
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        if palette.styled {
            let dark = scheme == .dark
            let t = palette.tokens(dark: dark)
            Canvas(rendersAsynchronously: true) { ctx, size in
                if dark {
                    var y: CGFloat = 0
                    while y < size.height { ctx.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 1)), with: .color(.black.opacity(0.16))); y += 3 }
                } else if palette == .atomic {
                    let ink = JunoPalette.color(t.text).opacity(0.05)
                    var y: CGFloat = 2
                    while y < size.height {
                        var x: CGFloat = (Int(y / 5) % 2 == 0) ? 2 : 4.5
                        while x < size.width { ctx.fill(Path(ellipseIn: CGRect(x: x, y: y, width: 1.3, height: 1.3)), with: .color(ink)); x += 5 }
                        y += 5
                    }
                } else {
                    var y: CGFloat = 0
                    while y < size.height {
                        ctx.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 26)), with: .color(JunoPalette.color(t.accent).opacity(0.05)))
                        y += 52
                    }
                }
                if palette == .grid { GlyphField.draw(&ctx, size, color: JunoPalette.color(t.accent), opacity: dark ? 0.075 : 0.05) }
                // The tube: the corners fall off a little, as on a curved screen.
                let r = max(size.width, size.height) * 0.75
                ctx.fill(Path(CGRect(origin: .zero, size: size)),
                         with: .radialGradient(Gradient(colors: [.clear, .clear, .black.opacity(dark ? 0.32 : 0.06)]),
                                               center: CGPoint(x: size.width / 2, y: size.height * 0.45), startRadius: 0, endRadius: r))
            }
        }
    }
}

/// Grid's falling glyphs: fixed columns of katakana and digits, the head of each a little brighter. Static, so it costs
/// nothing after the first draw.
enum GlyphField {
    static let glyphs = Array("ｱｲｳｴｵｶｷｸｹｺｻｼｽｾｿﾀﾁﾂﾃﾄﾅﾆﾇﾈﾉﾊﾋﾌﾍﾎ0123456789<>=+*")
    static func draw(_ ctx: inout GraphicsContext, _ size: CGSize, color: Color, opacity: Double) {
        var seed: UInt64 = 7
        func rnd() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 33) / Double(1 << 31) }
        let step: CGFloat = 15, colW: CGFloat = 22
        var x: CGFloat = 6
        while x < size.width {
            if rnd() > 0.35 {
                let len = 8 + Int(rnd() * 34)
                var y = CGFloat(rnd()) * size.height * 0.8 - 100
                for k in 0..<len {
                    let g = glyphs[Int(rnd() * Double(glyphs.count)) % glyphs.count]
                    let head = k == len - 1
                    ctx.draw(Text(String(g)).font(.system(size: 13, design: .monospaced)).foregroundColor(color.opacity(head ? opacity * 2.2 : opacity)),
                             at: CGPoint(x: x, y: y))
                    y += step
                }
            }
            x += colW
        }
    }
}

/// A panel card's frame. Monochrome: the rounded card. Atomic: a double rule with yellow corner brackets. Grid: a
/// thin outline with bright corner ticks.
struct PanelFrame: ViewModifier {
    @Environment(\.junoPalette) private var palette
    func body(content: Content) -> some View {
        switch palette {
        case .mono:
            content
                .background(RoundedRectangle(cornerRadius: 9).fill(Mono.bg))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Mono.panelLine))
        case .atomic:
            content
                .background(Rectangle().fill(Mono.surface))
                .overlay(Rectangle().strokeBorder(Mono.frame, lineWidth: 1))
                .overlay(Rectangle().strokeBorder(Mono.frame, lineWidth: 1).padding(3))
                .overlay(alignment: .topLeading) { Bracket().stroke(Mono.accent, lineWidth: 2).frame(width: 9, height: 9).offset(x: -4, y: -4) }
                .overlay(alignment: .bottomTrailing) { Bracket().stroke(Mono.accent, lineWidth: 2).frame(width: 9, height: 9).rotationEffect(.degrees(180)).offset(x: 4, y: 4) }
        case .grid:
            content
                .background(Rectangle().fill(Mono.surface))
                .overlay(Rectangle().strokeBorder(Mono.frame, lineWidth: 1))
                .overlay(alignment: .topLeading) { Bracket().stroke(Mono.accent, lineWidth: 2).frame(width: 8, height: 8) }
                .overlay(alignment: .topTrailing) { Bracket().stroke(Mono.accent, lineWidth: 2).frame(width: 8, height: 8).rotationEffect(.degrees(90)) }
                .overlay(alignment: .bottomLeading) { Bracket().stroke(Mono.accent, lineWidth: 2).frame(width: 8, height: 8).rotationEffect(.degrees(-90)) }
                .overlay(alignment: .bottomTrailing) { Bracket().stroke(Mono.accent, lineWidth: 2).frame(width: 8, height: 8).rotationEffect(.degrees(180)) }
        }
    }
}

/// An L: the top-left corner of a frame.
struct Bracket: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.maxY)); p.addLine(to: CGPoint(x: r.minX, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        return p
    }
}

/// A panel's title row. Atomic: a band in the frame colour with the title in typewriter capitals; Grid: "> Title" in
/// phosphor with a dashed rule under it; Monochrome: unchanged.
struct PanelHeaderStyle: ViewModifier {
    @Environment(\.junoPalette) private var palette
    func body(content: Content) -> some View {
        switch palette {
        case .mono: content
        case .atomic: content.foregroundStyle(Mono.bg).background(Rectangle().fill(Mono.frame).padding(4).padding(.bottom, -4))
        case .grid:
            content.overlay(alignment: .bottom) {
                Line().stroke(Mono.frame, style: StrokeStyle(lineWidth: 1, dash: [3, 3])).frame(height: 1).padding(.horizontal, 6)
            }
        }
    }
}

struct PanelTitleText: View {
    let title: String
    @Environment(\.junoPalette) private var palette
    var body: some View {
        switch palette {
        case .mono: Text(title).font(.system(size: 11.5, weight: .semibold))
        case .atomic: Text(title.uppercased()).font(PaletteFont.heading(.atomic, 11.5)).tracking(1.6).foregroundStyle(Mono.bg)
        case .grid: Text("> " + title).font(.system(size: 11.5, weight: .bold, design: .monospaced)).foregroundStyle(Mono.accent)
        }
    }
}

struct Line: Shape {
    func path(in r: CGRect) -> Path { var p = Path(); p.move(to: CGPoint(x: r.minX, y: r.midY)); p.addLine(to: CGPoint(x: r.maxX, y: r.midY)); return p }
}

/// The voice line's screen. Atomic: an oscilloscope - a double-framed rounded screen with a graticule and two labels.
/// Grid and Monochrome: nothing around the line (Grid's line glows).
struct VoiceScope: ViewModifier {
    @Environment(\.junoPalette) private var palette
    func body(content: Content) -> some View {
        if palette == .atomic {
            content
                .padding(.vertical, 8)
                .background(
                    Canvas { ctx, size in
                        var x: CGFloat = 0
                        while x < size.width { ctx.fill(Path(CGRect(x: x, y: 0, width: 1, height: size.height)), with: .color(Mono.line)); x += 36 }
                        var y: CGFloat = 0
                        while y < size.height { ctx.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 1)), with: .color(Mono.line)); y += 23 }
                    }
                    .background(Mono.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                )
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Mono.frame, lineWidth: 1))
                .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Mono.frame, lineWidth: 1).padding(3))
                .overlay(alignment: .topLeading) {
                    Text("VOICE · CH 1").font(.system(size: 9.5, weight: .bold, design: .monospaced)).tracking(1).foregroundStyle(Mono.muted).padding(10)
                }
                .overlay(alignment: .bottomTrailing) {
                    Text("OUT \u{25B8}").font(.system(size: 9.5, weight: .bold, design: .monospaced)).tracking(1).foregroundStyle(Mono.muted).padding(10)
                }
        } else {
            content
        }
    }
}

extension View {
    func panelFrame() -> some View { modifier(PanelFrame()) }
    func panelHeaderStyle() -> some View { modifier(PanelHeaderStyle()) }
    func voiceScope() -> some View { modifier(VoiceScope()) }
}
