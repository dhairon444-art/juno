import SwiftUI
import QuartzCore

/// Juno's presence: one small drawing driven by the conversation state and the audio level.
/// Five forms (Settings > Appearance > Presence); the voice line is the default. Drawn with a SwiftUI
/// Canvas (PresenceRender.swift) at up to 60 fps while it moves; the clock stops once it has settled at
/// rest, and under Reduce Motion it is calm (the line thickens with the voice, nothing travels).
struct PresenceView: View {
    @ObservedObject var meter: AudioMeter
    let state: TalkState
    var form: PresenceForm = .current
    /// Small (control bar, island): fewer details, same motion.
    var compact = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @AppStorage(JunoPalette.key) private var paletteID = ""
    /// The eased motion (a plain class: stepping it per frame must not invalidate the view).
    @State private var motion = PresenceMotion()
    /// True for a moment after a state change, so the form eases into rest before the clock stops.
    @State private var settling = false
    @State private var settleID = 0

    private var moving: Bool { state != .idle && state != .paused }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: reduceMotion || !(moving || settling))) { _ in
            Canvas { ctx, size in
                let raw = mode == .listening ? meter.mic : mode == .speaking ? meter.out : 0
                motion.step(now: CACurrentMediaTime(), mode: mode, raw: raw, bands: meter.bands,
                            ink: inkRGB, still: reduceMotion)
                PresenceRenderer.draw(form, &ctx, size, motion, style)
            }
        }
        .opacity(state == .paused ? 0.5 : 1)
        .onChange(of: state) { _, _ in
            settleID += 1
            let id = settleID
            settling = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { if settleID == id { settling = false } }
        }
        .accessibilityElement()
        .accessibilityLabel("\(AssistantName.current), \(state.title)")
    }

    private var mode: PresenceMode {
        switch state {
        case .listening, .hearing: return .listening
        case .thinking, .checking, .working, .connecting: return .thinking
        case .speaking: return .speaking
        case .paused: return .paused
        case .idle: return .rest
        }
    }

    /// The theme's voice ink (by state where the theme has state colours), for every form; the motion eases between them.
    private var palette: JunoPalette { JunoPalette(rawValue: paletteID) ?? .current }
    private var tone: PresenceTone {
        switch mode {
        case .listening: return .listening
        case .thinking: return .thinking
        case .speaking: return .speaking
        case .rest, .paused: return .rest
        }
    }
    private var inkRGB: (r: Double, g: Double, b: Double) {
        let hex = palette.voiceInk(tone, dark: scheme == .dark)
        return (Double((hex >> 16) & 0xFF) / 255, Double((hex >> 8) & 0xFF) / 255, Double(hex & 0xFF) / 255)
    }
    private var style: PresenceStyle {
        // By raw value, so this reads the same before and after the v0.16 theme set (Atomic and Grid glow in the dark).
        PresenceStyle(thin: palette.rawValue == "paper", glow: scheme == .dark && ["grid", "atomic"].contains(palette.rawValue), compact: compact,
                      dashed: state == .paused, reduceMotion: reduceMotion)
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
                Text("Each theme has a dark and a light mode. Atomic is a retro terminal in cyan and yellow; Grid is a green phosphor terminal; Monochrome is the plain default. The island stays black.")
            }
            Section {
                Picker("Mode", selection: $mode) {
                    Text("Light").tag("light"); Text("Dark").tag("dark"); Text("Match the Mac").tag("system")
                }
                .pickerStyle(.segmented)
                .onChange(of: mode) { _, _ in AppearanceMode.apply() }
                Toggle("Pure black when dark", isOn: Binding(get: { background == "amoled" }, set: { background = $0 ? "amoled" : "theme"; JunoPalette.refreshWindows() }))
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
