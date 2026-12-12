import SwiftUI

/// Juno's presence: one small, monochrome drawing driven by the conversation state and the audio level.
/// Five forms (Settings > Appearance > Presence); the voice line is the default. Drawn with a SwiftUI
/// Canvas: one path or a few hundred dots per frame, nothing on the GPU beyond that; it stops when off
/// screen and is calm (thickness only) under Reduce Motion.
enum PresenceForm: String, CaseIterable, Identifiable {
    case line, dots, pebble, rings, bars
    var id: String { rawValue }
    var title: String {
        switch self {
        case .line: return "Voice line"
        case .dots: return "Dot sphere"
        case .pebble: return "Pebble"
        case .rings: return "Rings"
        case .bars: return "Four bars"
        }
    }
    static var current: PresenceForm { PresenceForm(rawValue: UserDefaults.standard.string(forKey: "junoPresence") ?? "") ?? .line }
}

struct PresenceView: View {
    @ObservedObject var meter: AudioMeter
    let state: TalkState
    var form: PresenceForm = .current
    /// Small (control bar, island): fewer details, same motion.
    var compact = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @AppStorage(JunoPalette.key) private var paletteID = JunoPalette.pulse.rawValue
    @State private var level: Double = 0

    private var moving: Bool { state != .idle && state != .paused }

    var body: some View {
        // Stop the display clock at rest and under Reduce Motion.
        TimelineView(.animation(minimumInterval: nil, paused: !moving || reduceMotion)) { tl in
            Canvas { ctx, size in
                let t = tl.date.timeIntervalSinceReferenceDate
                let raw = state == .listening || state == .hearing ? meter.mic : state == .speaking ? meter.out : 0
                let a = reduceMotion ? 0 : min(1, raw * 1.8)
                let ink = inkColor
                switch form {
                case .line: drawLine(&ctx, size, t, a, ink)
                case .dots: drawDots(&ctx, size, t, a, ink)
                case .pebble: drawPebble(&ctx, size, t, a, ink)
                case .rings: drawRings(&ctx, size, t, a, ink)
                case .bars: drawBars(&ctx, size, t, a, ink)
                }
            }
        }
        .opacity(state == .paused ? 0.5 : 1)
        .accessibilityElement()
        .accessibilityLabel("\(AssistantName.current), \(state.title)")
    }

    /// v0.15: the theme's voice ink (Pulse: by state). The shape and motion never change with the theme.
    private var palette: JunoPalette { JunoPalette(rawValue: paletteID) ?? .pulse }
    private var tone: PresenceTone {
        switch state {
        case .listening, .hearing: return .listening
        case .thinking, .checking, .working, .connecting: return .thinking
        case .speaking: return .speaking
        case .idle, .paused: return .rest
        }
    }
    private var inkColor: Color { Color(nsColor: JunoPalette.nsColor(palette.voiceInk(tone, dark: scheme == .dark))) }

    private var thinking: Bool { state == .thinking || state == .checking || state == .working || state == .connecting }

    // MARK: voice line: flat at rest, a tapered waveform with the voice, a dot travelling while thinking
    private func drawLine(_ ctx: inout GraphicsContext, _ s: CGSize, _ t: Double, _ a: Double, _ ink: Color) {
        let w = s.width, h = s.height, mid = h / 2
        let lw = max(1.5, h / (compact ? 14 : 40)) * (reduceMotion ? 1 + a : 1) * (palette == .paper ? 0.75 : 1)
        if palette == .grid && scheme == .dark { ctx.addFilter(.shadow(color: ink.opacity(0.6), radius: 3)) }
        var p = Path()
        let n = compact ? 60 : 140
        for i in 0...n {
            let x = Double(i) / Double(n)
            let env = pow(sin(.pi * x), 1.6)
            var y = 0.0
            if a > 0.01 && !reduceMotion {
                y = env * a * (sin(x * 18 + t * 7) * 0.55 + sin(x * 31 - t * 11) * 0.3 + sin(x * 7 + t * 3) * 0.25)
            } else if state == .idle && !reduceMotion {
                y = env * 0.04 * sin(x * 6 + t * 1.2)
            }
            let pt = CGPoint(x: w * 0.04 + x * w * 0.92, y: mid - y * h * 0.42)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        ctx.stroke(p, with: .color(ink), style: StrokeStyle(lineWidth: lw, lineCap: .round, lineJoin: .round,
                                                           dash: state == .paused ? [lw * 2, lw * 3] : []))
        if thinking {
            let ph = reduceMotion ? 0.5 : (sin(t * 1.6) + 1) / 2
            let x = w * 0.04 + ph * w * 0.92, r = lw * 2.4
            ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: mid - r, width: 2 * r, height: 2 * r)), with: .color(ink))
        }
    }

    // MARK: dot sphere: a turning globe of dots that ripples with the voice
    private func drawDots(_ ctx: inout GraphicsContext, _ s: CGSize, _ t: Double, _ a: Double, _ ink: Color) {
        let c = CGPoint(x: s.width / 2, y: s.height / 2), R = min(s.width, s.height) * 0.42
        let n = Int(min(compact ? 160 : 420, max(70, R * R * 0.09)))
        let rot = reduceMotion ? 0.3 : t * (thinking ? 1.2 : 0.3)
        let cs = cos(rot), sn = sin(rot), tilt = 0.35
        for i in 0..<n {
            let y = 1 - Double(i) / Double(n - 1) * 2, r = sqrt(max(0, 1 - y * y)), th = Double(i) * 2.399963
            let x0 = cos(th) * r, z0 = sin(th) * r
            let x = x0 * cs + z0 * sn, z = -x0 * sn + z0 * cs
            let y2 = y * cos(tilt) - z * sin(tilt), z2 = y * sin(tilt) + z * cos(tilt)
            let ripple = a * 0.08 * sin(y * 9 - t * 6)
            let rr = R * (1 + ripple)
            let d = (z2 + 1) / 2
            let dot = max(0.6, R * (0.012 + d * 0.022))
            let p = CGPoint(x: c.x + x * rr, y: c.y + y2 * rr)
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - dot, y: p.y - dot, width: dot * 2, height: dot * 2)),
                     with: .color(ink.opacity(0.15 + d * 0.8)))
        }
    }

    // MARK: pebble: a solid circle that softly morphs and swells with the voice
    private func drawPebble(_ ctx: inout GraphicsContext, _ s: CGSize, _ t: Double, _ a: Double, _ ink: Color) {
        let c = CGPoint(x: s.width / 2, y: s.height / 2), R = min(s.width, s.height) * 0.36
        let sp = reduceMotion ? 0 : (thinking ? 1.6 : 0.5)
        var p = Path()
        for i in 0...72 {
            let ang = Double(i) / 72 * 2 * .pi
            let w = 1 + 0.045 * sin(ang * 2 + t * sp) + 0.03 * sin(ang * 3 - t * sp * 0.8) + a * (0.10 + 0.05 * sin(ang * 4 + t * 6))
            let pt = CGPoint(x: c.x + cos(ang) * R * w, y: c.y + sin(ang) * R * w)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        ctx.fill(p, with: .color(ink))
    }

    // MARK: rings: thin rings that pulse outward with the voice
    private func drawRings(_ ctx: inout GraphicsContext, _ s: CGSize, _ t: Double, _ a: Double, _ ink: Color) {
        let c = CGPoint(x: s.width / 2, y: s.height / 2), R = min(s.width, s.height) * 0.46
        let lw = max(1, R / 40)
        ctx.fill(Path(ellipseIn: CGRect(x: c.x - R * 0.16, y: c.y - R * 0.16, width: R * 0.32, height: R * 0.32)), with: .color(ink))
        let speed = reduceMotion ? 0 : (thinking ? 0.9 : 0.35 + a)
        for k in 0..<3 {
            let ph = (t * speed + Double(k) / 3).truncatingRemainder(dividingBy: 1)
            let r = R * (0.25 + ph * 0.75)
            ctx.stroke(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                       with: .color(ink.opacity((1 - ph) * (0.25 + a * 0.6))), lineWidth: lw)
        }
    }

    // MARK: four bars: rounded level bars
    private func drawBars(_ ctx: inout GraphicsContext, _ s: CGSize, _ t: Double, _ a: Double, _ ink: Color) {
        let n = 4, bw = min(s.width / 9, s.height / 3), gap = bw * 0.9
        let total = Double(n) * bw + Double(n - 1) * gap, x0 = (s.width - total) / 2, mid = s.height / 2
        for i in 0..<n {
            let phase = Double(i) * 1.3
            var v = 0.18
            if a > 0.01 { v = 0.2 + a * (0.6 + 0.4 * sin(t * 9 + phase)) }
            else if thinking && !reduceMotion { v = 0.18 + 0.3 * max(0, sin(t * 4 - Double(i) * 0.9)) }
            else if state == .idle && !reduceMotion { v = 0.16 + 0.03 * sin(t * 1.4 + phase) }
            let h = max(bw, s.height * 0.8 * min(1, v))
            let r = CGRect(x: x0 + Double(i) * (bw + gap), y: mid - h / 2, width: bw, height: h)
            ctx.fill(Path(roundedRect: r, cornerRadius: bw / 2), with: .color(ink))
        }
    }
}

/// Settings > Appearance: light, dark or the Mac's setting; pure black; the presence form.
struct AppearancePresenceSettings: View {
    @AppStorage("junoAppearanceMode") private var mode = AppearanceMode.system.rawValue
    @AppStorage("junoBackground") private var background = "theme"
    @AppStorage("junoPresence") private var presence = PresenceForm.line.rawValue
    @AppStorage("junoShowInDock") private var showInDock = true
    @StateObject private var demo = AudioMeter.demo()

    var body: some View {
        Form {
            Section {
                ThemePicker()
            } header: { Text("Theme") } footer: {
                Text("Each theme has a dark and a light mode. Pulse keeps the grey window and colours only the voice line by state: cyan listening, violet thinking, amber speaking. The island stays black.")
            }
            Section {
                Picker("Mode", selection: $mode) {
                    Text("Light").tag("light"); Text("Dark").tag("dark"); Text("Match the Mac").tag("system")
                }
                .pickerStyle(.segmented)
                .onChange(of: mode) { _, _ in AppearanceMode.apply() }
                Toggle("Pure black when dark", isOn: Binding(get: { background == "amoled" }, set: { background = $0 ? "amoled" : "theme"; AppearanceMode.apply() }))
            } header: { Text("Appearance") } footer: {
                Text("Match the Mac follows macOS light and dark. Pure black works with every theme. Reduce Motion follows the Mac (System Settings, Accessibility, Display).")
            }
            Section {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 10)], spacing: 10) {   // all five forms on one row
                    ForEach(PresenceForm.allCases) { f in
                        Button { presence = f.rawValue } label: {
                            VStack(spacing: 6) {
                                PresenceView(meter: demo, state: .speaking, form: f).frame(width: 80, height: 52)
                                Text(f.title).font(.caption)
                            }
                            .padding(8)
                            .frame(maxWidth: .infinity)
                            .background(RoundedRectangle(cornerRadius: 10).fill(presence == f.rawValue ? Mono.sel : Color.clear))
                            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(presence == f.rawValue ? Mono.text : Mono.line))
                        }
                        .buttonStyle(.plain)
                        .help(f.title)
                    }
                }
                .padding(.vertical, 4)
            } header: { Text("Presence") } footer: {
                Text("How \(AssistantName.current) shows it's listening, thinking and speaking. All are cheap to draw and follow the voice.")
            }
            Section {
                Toggle("Show in the Dock", isOn: $showInDock)
                    .onChange(of: showInDock) { _, on in
                        NSApp.setActivationPolicy(on ? .regular : .accessory)
                        AppDelegate.shared?.prefsChangedQuickAccess()
                    }
            } footer: {
                Text("Off: \(AssistantName.current) lives in the menu bar and the notch only; closing the window never stops it.")
            }
            IslandSettingsSection()
        }
    }
}

extension AudioMeter {
    /// A meter with a gentle, changing level, for previews.
    static func demo() -> AudioMeter {
        let m = AudioMeter()
        Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak m] _ in
            let t = Date().timeIntervalSinceReferenceDate
            Task { @MainActor in m?.out = 0.25 + 0.25 * abs(sin(t * 2.3) * sin(t * 5.1 + 1)) }
        }
        return m
    }
}
