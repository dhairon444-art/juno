import AppKit
import SwiftUI

/// App-wide actions the views can trigger (set up by the AppDelegate).
@MainActor
enum AppActions {
    static var openSettings: (SettingsTab) -> Void = { _ in }
    static var showOnboarding: () -> Void = {}
    static var showMarketplace: () -> Void = {}
    static var showTalk: () -> Void = {}
    static var showAssistant: () -> Void = {}
}

// MARK: - Talk screen

struct TalkView: View {
    @EnvironmentObject var prefs: Prefs
    @AppStorage("junoThinkingWidth") private var width: Double = 340

    var body: some View {
        GeometryReader { geo in
            // Too narrow for a side-by-side inspector: the panel floats over the right edge instead.
            let overlay = geo.size.width - width < 440
            HStack(spacing: 0) {
                TalkColumn()
                    .overlay(alignment: .topTrailing) { PanelCards().padding(.top, 56).padding(.trailing, 16) }
                    .overlay(alignment: .top) { ContinuingChip().padding(.top, 16) }   // v0.17: a topic continued from History
                if prefs.showThinking && !overlay {
                    ResizeHandle(width: $width, total: geo.size.width)
                    ThinkingSidebar().frame(width: width)
                        .transition(.move(edge: .trailing))
                }
            }
            .overlay(alignment: .trailing) {
                if prefs.showThinking && overlay {
                    ThinkingSidebar()
                        .frame(width: min(width, geo.size.width - 48))
                        .surface(.regularMaterial)
                        .shadow(color: .black.opacity(0.25), radius: 12, x: -2)
                        .transition(.move(edge: .trailing))
                }
            }
        }
        .animation(.snappy(duration: 0.25), value: prefs.showThinking)
    }
}

/// Panel mode: one compact card per specialist in the corner (icon, name, one-line take); tap to
/// expand. They collapse to a single line once Juno has answered.
struct PanelCards: View {
    @EnvironmentObject var web: WebController
    @State private var open: Set<String> = []
    var body: some View {
        if !web.panel.isEmpty {
            VStack(alignment: .trailing, spacing: 6) {
                if web.panelDone {
                    Button { web.panelDone = false } label: {
                        Label("Panel: " + web.panel.map(\.name).joined(separator: ", "), systemImage: "person.3")
                            .font(.caption.weight(.medium)).lineLimit(1)
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.regularMaterial, in: Capsule())
                } else {
                    ForEach(web.panel) { take in
                        let isOpen = open.contains(take.id)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(take.emoji) \(take.name)").font(.caption.weight(.semibold))
                            Text(take.take).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(isOpen ? nil : 1)
                        }
                        .frame(width: 240, alignment: .leading)
                        .padding(8)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                        .onTapGesture { if isOpen { open.remove(take.id) } else { open.insert(take.id) } }
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                        .accessibilityElement(children: .combine)
                        .accessibilityHint("Tap to show the whole take")
                    }
                }
            }
            .animation(.snappy(duration: 0.25), value: web.panel.count)
            .animation(.snappy(duration: 0.25), value: web.panelDone)
        }
    }
}

/// Drag to resize the Thinking sidebar; the width is remembered.
struct ResizeHandle: View {
    @Binding var width: Double
    let total: CGFloat
    @State private var start: Double?
    var body: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: 7)
            .overlay(Divider())
            .contentShape(Rectangle())
            .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { g in
                    if start == nil { start = width }
                    width = min(max(240, (start ?? width) - g.translation.width), max(260, Double(total) - 440))
                }
                .onEnded { _ in start = nil })
            .accessibilityHidden(true)
    }
}

struct TalkColumn: View {
    @EnvironmentObject var web: WebController
    @EnvironmentObject var prefs: Prefs
    @EnvironmentObject var model: ModelProcess

    var body: some View {
        // Home: the presence large and centred. Once the conversation has lines it docks into the bar.
        let docked = !web.turnsFor("").isEmpty
        VStack(spacing: 0) {
            if let err = web.error {
                Banner(symbol: "exclamationmark.triangle.fill", tint: .orange, text: err) { web.error = nil }
                    .padding(.horizontal, 20).padding(.top, 52)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            if docked {
                StatusExtras().padding(.top, web.error == nil ? 52 : 8)
                CaptionsView()
                    .frame(maxHeight: .infinity)
            } else {
                Spacer(minLength: 40)
                JunoHome()
                Spacer(minLength: 20)
            }
            JunoReceipt().padding(.horizontal, 20).padding(.bottom, 8)
            if let ch = web.choice {
                ChoiceCardView(choice: ch)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let card = web.confirm {
                ConfirmCardView(card: card)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            JunoControlBar(docked: docked)
        }
        .animation(.snappy(duration: 0.35), value: docked)
        .animation(.snappy(duration: 0.25), value: web.confirm)
        .animation(.snappy(duration: 0.25), value: web.error)
    }
}

/// Type to Juno (works with the mic muted).
struct TypeBox: View {
    @EnvironmentObject var web: WebController
    @State private var text = ""
    @FocusState private var focused: Bool
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "keyboard").foregroundStyle(.secondary)
            TextField(web.micMuted ? "Mic muted. Type to \(AssistantName.current)…" : "Or type to \(AssistantName.current)…", text: $text)
                .textFieldStyle(.plain)
                .focused($focused)
                .onSubmit(send)
            if !text.isEmpty {
                Button(action: send) { Image(systemName: "arrow.up.circle.fill").font(.title3) }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityLabel("Send")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.quaternary.opacity(0.5), in: Capsule())
        .onChange(of: web.micMuted) { _, muted in if muted { focused = true } }
    }
    private func send() {
        web.say(text)
        text = ""
    }
}

// MARK: Top bar: personality, voice, status chips

struct TalkTopBar: View {
    @Environment(\.junoTheme) private var theme
    @EnvironmentObject var web: WebController
    @EnvironmentObject var prefs: Prefs
    @State private var showVoice = false

    var body: some View {
        HStack(spacing: 8) {
            PickerButton(symbol: "waveform", title: Voices.name(prefs.voice), help: "Voice") { showVoice.toggle() }
                .popover(isPresented: $showVoice, arrowEdge: .bottom) { VoicePopover() }
                .disabled(web.live)
            Spacer()
            StatusChip(symbol: "cpu", text: JunoModels.chipText(),
                       help: "\(AssistantName.current)'s models: \(JunoModels.chipHelp()). Click to change.") { AppActions.openSettings(.brain) }
            if prefs.thinkFirst && !ModelProcess.thinkerArgs().isEmpty {
                StatusChip(symbol: "brain", text: "Think first", help: "\(AssistantName.current) reasons before answering. Click to change.") {
                    AppActions.openSettings(.brain)
                }
            }
            StatusChip(symbol: !prefs.factCheck ? "globe.badge.chevron.backward" : (web.online ? "checkmark.seal" : "wifi.slash"),
                       text: !prefs.factCheck ? "Fact-check off" : (web.online ? "Fact-check" : "Offline"),
                       tint: prefs.factCheck && !web.online ? .orange : nil,
                       help: !prefs.factCheck ? "Online fact-check is off." :
                             (web.online ? "Facts are checked online; only search words leave your Mac."
                                         : "Offline: \(AssistantName.current) answers from what she knows and says so.")) {
                AppActions.openSettings(.online)
            }
        }
    }
}

struct PickerButton: View {
    let symbol: String
    let title: String
    let help: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol).foregroundStyle(.secondary)
                Text(title).fontWeight(.medium)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.quaternary.opacity(0.6), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel("\(help): \(title)")
        .accessibilityHint("Opens a list to choose")
    }
}

struct StatusChip: View {
    let symbol: String
    let text: String
    var tint: Color? = nil
    let help: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Label(text, systemImage: symbol)
                .font(.caption.weight(.medium))
                .foregroundStyle(tint ?? .secondary)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background((tint ?? .secondary).opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

struct VoicePopover: View {
    @EnvironmentObject var prefs: Prefs
    @EnvironmentObject var web: WebController
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Voice").font(.headline).padding(.bottom, 4)
            ForEach(Voices.all, id: \.id) { v in
                HStack {
                    ChoiceRow(title: v.name, subtitle: v.note, selected: prefs.voice == v.id) { prefs.voice = v.id }
                    PreviewButton(voice: v.id)
                }
            }
        }
        .padding(14)
        .frame(width: 320)
    }
}

struct PreviewButton: View {
    @Environment(\.junoTheme) private var theme
    @EnvironmentObject var web: WebController
    let voice: String
    var body: some View {
        Button { web.preview(voice) } label: {
            Image(systemName: web.previewing == voice ? "stop.circle.fill" : "play.circle.fill")
                .font(.title3)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(theme.accent)
        }
        .buttonStyle(.plain)
        .disabled(!web.engineReady)
        .help(web.previewing == voice ? "Stop preview" : "Hear this voice")
        .accessibilityLabel(web.previewing == voice ? "Stop preview" : "Play a sample of \(Voices.name(voice))")
    }
}

struct ChoiceRow: View {
    @Environment(\.junoTheme) private var theme
    let title: String
    let subtitle: String
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "checkmark").font(.caption.weight(.bold))
                    .foregroundStyle(theme.accent).opacity(selected ? 1 : 0)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).fontWeight(selected ? .semibold : .regular)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 5).padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: Hero: orb + state

/// The orb is the main button: click to start, click to pause, click to resume. Right-click or a
/// long press opens End conversation and the mutes. Space and ⌃⌥Space do the same as a click.
struct OrbButton: View {
    @EnvironmentObject var web: WebController
    @Environment(\.junoTheme) private var theme
    let fps: Int
    @State private var hover = false
    @State private var pressing = false
    @State private var menu = false

    private var hint: String {
        if !web.live { return web.engineReady ? "Click to start" : "Getting ready…" }
        return web.paused ? "Click to carry on" : "Click to pause"
    }

    var body: some View {
        ZStack {
            Orb3DView(state: web.state, meter: web.meter, muted: web.micMuted, fps: fps)
                .frame(width: 220, height: 220)
                .scaleEffect(pressing ? 0.97 : 1)
            Circle()
                .strokeBorder(theme.accent.opacity(hover ? 0.55 : 0), lineWidth: 2)
                .frame(width: 196, height: 196)
                .allowsHitTesting(false)
            if web.paused {
                Image(systemName: "play.fill")
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .frame(width: 72, height: 72)
                    .background(.black.opacity(0.35), in: Circle())
                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
                    .allowsHitTesting(false)
            }
            if hover {
                Text(hint)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.ultraThinMaterial, in: Capsule())
                    .offset(y: 102)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: 220, height: 220)
        .contentShape(Circle().inset(by: 14))
        .onHover { h in
            withAnimation(.easeOut(duration: 0.15)) { hover = h }
            if h { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
        .onTapGesture { if web.engineReady && web.state != .connecting { web.orbAction() } }
        .onLongPressGesture(minimumDuration: 0.5, pressing: { p in withAnimation(.easeOut(duration: 0.12)) { pressing = p } }) {
            if web.live { menu = true }
        }
        .contextMenu { OrbMenuItems() }
        .popover(isPresented: $menu, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 2) { OrbMenuItems(close: { menu = false }) }
                .buttonStyle(.borderless)
                .padding(10)
        }
        .animation(.easeInOut(duration: 0.2), value: web.paused)
        .accessibilityElement()
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(!web.live ? "Start talking" : (web.paused ? "Resume" : "Pause"))
        .accessibilityHint("Right-click for End conversation and mute options")
        .accessibilityAction { web.orbAction() }
    }
}

/// End conversation and the mutes, from the orb's right-click menu or long press.
struct OrbMenuItems: View {
    @EnvironmentObject var web: WebController
    var close: () -> Void = {}
    var body: some View {
        if web.live {
            Button { close(); web.togglePause() } label: {
                Label(web.paused ? "Resume" : "Pause", systemImage: web.paused ? "play.fill" : "pause.fill")
            }
            Button { close(); web.stop() } label: { Label("End conversation", systemImage: "xmark.circle") }
            Button { close(); web.newConversation() } label: { Label("New conversation", systemImage: "plus.bubble") }
        } else {
            Button { close(); web.start() } label: { Label("Start talking", systemImage: "play.fill") }
                .disabled(!web.engineReady)
        }
        Divider()
        Button { close(); AppActions.showAssistant() } label: { Label("Assistant mode", systemImage: "checklist") }
        Divider()
        Button { close(); web.toggleMicMute() } label: {
            Label(web.micMuted ? "Unmute mic" : "Mute mic", systemImage: web.micMuted ? "mic.fill" : "mic.slash.fill")
        }
        Button { close(); web.toggleVoiceMute() } label: {
            Label(web.voiceMuted ? "Unmute voice" : "Mute voice", systemImage: web.voiceMuted ? "speaker.wave.2.fill" : "speaker.slash.fill")
        }
    }
}

struct StateHero: View {
    @EnvironmentObject var web: WebController
    @AppStorage("junoOrbFPS") private var orbFPS = 30
    var body: some View {
        VStack(spacing: 14) {
            OrbButton(fps: orbFPS)
            ScreenWatchBadge()
            if let what = web.looking {
                Label("Looking at \(what)", systemImage: "eye.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Color.red.gradient, in: Capsule())
                    .accessibilityLabel("\(AssistantName.current) is looking at \(what)")
                    .transition(.scale.combined(with: .opacity))
            }
            VStack(spacing: 4) {
                let mutedMic = web.live && web.micMuted && (web.state == .listening || web.state == .hearing)
                Label(mutedMic ? "Mic muted" : web.state.title,
                      systemImage: mutedMic ? "mic.slash.fill" : web.state.symbol)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(mutedMic ? Color.orange : Color.primary)
                    .contentTransition(.opacity)
                Text(mutedMic ? "\(AssistantName.current) isn't listening. Type below, or unmute with ⇧⌘M." : web.state.hint)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if web.musicNote != nil, web.live, !web.paused {
                    Label("Music detected; I'll keep talking", systemImage: "music.note")
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        .transition(.opacity)
                }
                if web.voiceMuted && web.live {
                    Label("Voice off: captions only (⇧⌘V)", systemImage: "speaker.slash.fill")
                        .font(.caption.weight(.medium)).foregroundStyle(.orange)
                }
                if let r = web.research {
                    ResearchProgressRow(progress: r)
                }
                if web.lag >= 0.8 {
                    Label(String(format: "Running %.1f s behind", web.lag), systemImage: "tortoise")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(AssistantName.current): \(web.state.title). \(web.state.hint)")
        }
        .animation(.easeInOut(duration: 0.2), value: web.state)
    }
}

/// Research in progress: the current step and the time so far.
struct ResearchProgressRow: View {
    let progress: ResearchProgress
    var body: some View {
        TimelineView(.periodic(from: progress.started, by: 1)) { ctx in
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(progress.text).lineLimit(1).truncationMode(.tail)
                Text("\(Int(ctx.date.timeIntervalSince(progress.started))) s").monospacedDigit().foregroundStyle(.tertiary)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: 460)
            .padding(.top, 4)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Researching: \(progress.text)")
    }
}

/// Show thinking, as a right-side inspector: Juno's reasoning text (never spoken) and the activity
/// trace (what she heard, tool calls, searches, pages, sources, memory), one group per turn, the
/// current turn open at the bottom and earlier turns collapsed above.
struct ThinkingSidebar: View {
    @EnvironmentObject var web: WebController
    @EnvironmentObject var prefs: Prefs

    struct Group: Identifiable { let id: UUID; let title: String; let items: [TraceItem] }

    private var groups: [Group] {
        var out: [Group] = []
        var cur: [TraceItem] = []
        func flush() {
            guard let first = cur.first else { return }
            out.append(Group(id: first.id, title: first.kind == "heard" ? first.text : "Session", items: cur))
            cur = []
        }
        for t in web.trace {
            if t.kind == "heard" { flush() }
            cur.append(t)
        }
        flush()
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Label("Thinking", systemImage: "brain.head.profile").font(.headline)
                Spacer()
                Button("Clear") { web.clearTrace() }
                    .buttonStyle(.borderless).font(.caption)
                    .disabled(web.trace.isEmpty)
                Button { prefs.showThinking = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Hide thinking (⌥⌘T)")
                    .accessibilityLabel("Hide thinking")
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if web.trace.isEmpty {
                            Text("\(AssistantName.current)'s reasoning and activity appear here as she works. Reasoning text needs Thinker reasons first (Settings › Brain map).")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        let gs = groups
                        ForEach(gs) { g in
                            TurnTraceGroup(group: g, isCurrent: g.id == gs.last?.id)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(14)
                    .textSelection(.enabled)
                }
                .onChange(of: web.trace.last?.text) { _, _ in
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                .onChange(of: web.trace.count) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
        .frame(maxHeight: .infinity)
        .panelBackground(in: Rectangle())
    }
}

struct TurnTraceGroup: View {
    let group: ThinkingSidebar.Group
    let isCurrent: Bool
    @State private var open: Bool?
    var body: some View {
        DisclosureGroup(isExpanded: Binding(get: { open ?? isCurrent }, set: { open = $0 })) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(group.items.filter { $0.kind != "heard" || group.title == "Session" }) { item in
                    TraceRow(item: item)
                }
            }
            .padding(.top, 6)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "ear").foregroundStyle(.blue)
                Text(group.title).font(.callout.weight(.medium)).lineLimit(2)
            }
        }
        .accessibilityElement(children: .contain)
    }
}

struct TraceRow: View {
    let item: TraceItem
    @State private var more = false
    private var meta: (String, String, Color) {
        switch item.kind {
        case "heard": return ("ear", "Heard", .blue)
        case "reasoning": return ("brain", "Reasoning", .purple)
        case "call": return ("hammer", "Tool call", .orange)
        case "result": return ("checkmark.circle", "Result", .green)
        case "research": return ("magnifyingglass", "Research", .teal)
        case "sources": return ("link", "Sources", .teal)
        case "memory": return ("books.vertical", "Memory", .pink)
        case "route": return ("arrow.triangle.branch", "Route", .secondary)
        default: return ("circle", item.kind.capitalized, .secondary)
        }
    }
    var body: some View {
        let (symbol, label, tint) = meta
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(tint).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(label).font(.caption.weight(.semibold)).foregroundStyle(tint)
                Text(item.text.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(item.kind == "call" ? .caption.monospaced() : .caption)
                    .foregroundStyle(item.kind == "reasoning" ? .secondary : .primary)
                    .italic(item.kind == "reasoning")
                    .lineLimit(item.kind == "reasoning" && !more ? 4 : nil)
                    .fixedSize(horizontal: false, vertical: true)
                if item.kind == "reasoning" && item.text.count > 260 {
                    Button(more ? "Less" : "More") { more.toggle() }
                        .buttonStyle(.link).font(.caption)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A calm orb: breathes when idle, follows your voice while listening, swirls while thinking,
/// orbits while checking online, and pulses with Juno's voice while she speaks.
struct OrbView: View {
    @Environment(\.junoTheme) private var theme
    let state: TalkState
    let mic: Double
    let out: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var tint: Color {
        switch state {
        case .checking: return .teal
        case .working: return .orange
        case .speaking: return theme.accent
        case .thinking: return .purple
        default: return theme.accent
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            Canvas { g, size in
                let c = CGPoint(x: size.width / 2, y: size.height / 2)
                let base = min(size.width, size.height) / 2 * 0.62
                let level = state == .speaking ? out : (state == .listening || state == .hearing ? mic : 0)
                let amp = reduceMotion ? 0 : min(1, level * 5)
                let breathe = reduceMotion ? 0 : (state.isLive ? 0.015 : 0.03) * sin(t * 1.3)
                // halo rings
                for i in 0..<3 {
                    let k = Double(i)
                    let r = base * (1.18 + 0.16 * k + amp * 0.35 * (1 - k * 0.25) + breathe)
                    g.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)),
                           with: .color(tint.opacity(0.10 - 0.025 * k)))
                }
                // core with a soft wobble
                var core = Path()
                let n = 96
                for j in 0...n {
                    let a = Double(j) / Double(n) * 2 * .pi
                    let wobble = reduceMotion ? 0 :
                        (0.025 + amp * 0.08) * sin(3 * a + t * (state == .thinking ? 2.4 : 1.1))
                        + (0.015 + amp * 0.05) * sin(5 * a - t * 1.7)
                    let r = base * (1 + breathe + wobble)
                    let p = CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
                    if j == 0 { core.move(to: p) } else { core.addLine(to: p) }
                }
                core.closeSubpath()
                let semantic = state == .thinking || state == .checking || state == .working
                if semantic {
                    g.fill(core, with: .radialGradient(
                        Gradient(colors: [tint.opacity(0.55), tint, tint.opacity(0.85)]),
                        center: CGPoint(x: c.x - base * 0.35, y: c.y - base * 0.4),
                        startRadius: 0, endRadius: base * 1.6))
                } else {
                    // The theme's gradient, slowly turning, with a soft glass highlight.
                    let spin = reduceMotion ? 0 : t * 0.25
                    let d = CGPoint(x: cos(spin) * base, y: sin(spin) * base)
                    g.fill(core, with: .linearGradient(Gradient(colors: theme.colors),
                                                       startPoint: CGPoint(x: c.x - d.x, y: c.y - d.y),
                                                       endPoint: CGPoint(x: c.x + d.x, y: c.y + d.y)))
                    g.fill(core, with: .radialGradient(
                        Gradient(colors: [.white.opacity(0.38), .white.opacity(0)]),
                        center: CGPoint(x: c.x - base * 0.35, y: c.y - base * 0.42),
                        startRadius: 0, endRadius: base * 1.1))
                }
                // thinking: rotating arc; checking: orbiting dot
                if state == .thinking || state == .connecting {
                    let r = base * 1.22
                    var arc = Path()
                    let start = reduceMotion ? 0 : t * 2.2
                    arc.addArc(center: c, radius: r, startAngle: .radians(start), endAngle: .radians(start + 1.6), clockwise: false)
                    g.stroke(arc, with: .color(tint.opacity(0.9)), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                }
                if state == .checking || state == .working {
                    let r = base * 1.25
                    let a = reduceMotion ? 0 : t * 2.6
                    let p = CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
                    g.fill(Path(ellipseIn: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)), with: .color(tint))
                }
            }
        }
    }
}

// MARK: Captions

struct CaptionsView: View {
    @EnvironmentObject var web: WebController
    /// Whose conversation: "" (Talk) or "assistant".
    var mode = ""
    private var lines: [Turn] { web.turnsFor(mode) }
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if lines.isEmpty {
                        Text((web.live && web.mode == mode) ? "Your words and \(AssistantName.current)'s replies appear here as you talk."
                                      : "Captions of both sides appear here. Conversations are saved to your Obsidian vault.")
                            .font(.callout).foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 8)
                    }
                    ForEach(lines) { turn in
                        TurnView(turn: turn).id(turn.id)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: lines) { _, turns in
                if let last = turns.last {
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
    }
}

struct TurnView: View {
    @Environment(\.junoTheme) private var theme
    @EnvironmentObject var web: WebController
    let turn: Turn
    private var saidLabel: String {
        var parts = ["\(AssistantName.current) said: \(turn.text)"]
        if let lens = turn.lens { parts.insert("\(lens) lens.", at: 0) }
        if turn.interrupted { parts.append("Interrupted.") }
        return parts.joined(separator: " ")
    }
    var body: some View {
        if turn.speaker == .you {
            // Accessibility labels never go directly on selectable text: .textSelection makes the Text an
            // AppKit element, SwiftUI pushes the label onto it, and resolving that label asks the same element
            // again until the stack overflows (crash on any accessibility read, 6 Dec). The label lives on a
            // SwiftUI-only element that ignores its children instead.
            HStack {
                Spacer(minLength: 80)
                Text(turn.text)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(theme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("You said: \(turn.text)")
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "sparkle").foregroundStyle(theme.accent).padding(.top, 3)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        if let lens = turn.lens {
                            Text("\(lens) lens")
                                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                .padding(.horizontal, 8).padding(.vertical, 2)
                                .background(.quaternary.opacity(0.5), in: Capsule())
                                .help("\(AssistantName.current) answered through this specialist's expertise (Settings › Orchestrator)")
                        }
                        Text(turn.text.trimmingCharacters(in: .whitespaces))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        if turn.interrupted {
                            Text("Interrupted").font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                    // Ignore, not combine: combining would resolve the selectable text's AppKit label (see above).
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(saidLabel)
                }
                ForEach(turn.blocks) { DisplayBlockView(block: $0).padding(.leading, 24) }
                if web.doItText != nil, turn.id == web.turns.last?.id {
                    Button { web.doIt() } label: { Label("Do it", systemImage: "bolt.fill") }
                        .buttonStyle(.borderedProminent).controlSize(.small).padding(.leading, 24)
                        .help("Ask \(AssistantName.current) to do it now")
                }
                if !turn.sources.isEmpty { SourcesRow(sources: turn.sources).padding(.leading, 24) }
                ForEach(turn.files, id: \.self) { FileRow(url: $0).padding(.leading, 24) }
            }
        }
    }
}

struct SourcesRow: View {
    let sources: [Source]
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Text("Sources").font(.caption).foregroundStyle(.secondary)
                ForEach(Array(sources.enumerated()), id: \.element.id) { i, s in
                    Link(destination: s.url) {
                        HStack(spacing: 4) {
                            Text("\(i + 1)").font(.caption2.weight(.bold)).monospacedDigit()
                                .padding(.horizontal, 4).background(.quaternary, in: Capsule())
                            Text(s.host).font(.caption)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.quaternary.opacity(0.5), in: Capsule())
                    }
                    .help(s.title)
                    .accessibilityLabel("Source \(i + 1): \(s.title). Opens in your browser.")
                }
            }
        }
    }
}

struct FileRow: View {
    let url: URL
    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 28, height: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                Text("Saved in \(url.deletingLastPathComponent().lastPathComponent)").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Open") { NSWorkspace.shared.open(url) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        .controlSize(.small)
        .padding(10)
        .panelBackground(in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.separator))
    }
}

// MARK: Tool confirmation

struct ConfirmCardView: View {
    @Environment(\.junoTheme) private var theme
    @EnvironmentObject var web: WebController
    let card: ConfirmCard
    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: "hand.raised.circle.fill")
                .font(.system(size: 30))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(theme.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(AssistantName.current) wants to").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(card.text.replacingOccurrences(of: "I'm about to ", with: "").capitalizedFirst)
                    .font(.body.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                Text("Say yes or no, or choose below.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Button("Cancel") { web.answer(false) }
                .keyboardShortcut(.cancelAction)
            Button("Confirm") { web.answer(true) }
                .keyboardShortcut(.defaultAction)
        }
        .controlSize(.large)
        .padding(16)
        .panelBackground(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(theme.accent.opacity(0.35)))
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Confirmation needed: \(AssistantName.current) wants to \(card.text)")
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

// MARK: Controls

struct ControlBar: View {
    @Environment(\.junoTheme) private var theme
    @EnvironmentObject var web: WebController
    var body: some View {
        HStack(spacing: 16) {
            HStack(spacing: 8) {
                MuteButton(on: web.micMuted, onSymbol: "mic.slash.fill", offSymbol: "mic.fill",
                           title: web.micMuted ? "Unmute mic" : "Mute mic", shortcut: "⇧⌘M") { web.toggleMicMute() }
                MuteButton(on: web.voiceMuted, onSymbol: "speaker.slash.fill", offSymbol: "speaker.wave.2.fill",
                           title: web.voiceMuted ? "Unmute voice" : "Mute voice", shortcut: "⇧⌘V") { web.toggleVoiceMute() }
                PlayPauseButton()
                if !web.live {
                    Image(systemName: "headphones").foregroundStyle(.secondary)
                        .help("Headphones recommended: \(AssistantName.current) stops talking when she hears you, so through speakers she may interrupt herself.")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                if web.live {
                    Button { web.stop() } label: { Label("End", systemImage: "xmark.circle") }
                        .help("End the conversation (Esc)")
                }
                if web.state == .speaking {
                    Button { web.interrupt() } label: { Label("Interrupt", systemImage: "hand.raised") }
                        .help("Stop \(AssistantName.current) and listen (⌘.)")
                } else if web.live && !web.micMuted && (web.state == .listening || web.state == .hearing) {
                    Button { web.endTurn() } label: { Label("Done talking", systemImage: "return") }
                        .help("End your turn now instead of waiting for the pause (⌘D)")
                }
                Text(web.live ? (web.paused ? "Space to carry on · Esc to end" : "Space to pause · Esc to end") : "Space to talk")
                    .font(.caption).foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}

/// "Watching your screen" while Live Screen is on, with an instant stop.
struct ScreenWatchBadge: View {
    @ObservedObject private var watch = ScreenWatch.shared
    @MainActor static var visible: Bool { ScreenWatch.shared.watching }
    var body: some View {
        if watch.watching {
            HStack(spacing: 6) {
                Image(systemName: "eye.fill")
                Text("Watching your screen" + (watch.current.map { ": \($0.app)" } ?? ""))
                Button { _ = watch.stop() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).help("Stop watching (nothing is kept)")
            }
            .font(.callout.weight(.semibold)).foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Color.blue.gradient, in: Capsule())
            .accessibilityLabel("\(AssistantName.current) is watching your screen")
        }
    }
}

/// Start, pause and resume, next to the mutes (same as clicking the orb).
struct PlayPauseButton: View {
    @EnvironmentObject var web: WebController
    var body: some View {
        let playing = web.live && !web.paused
        MuteButton(on: web.paused, onSymbol: "play.fill", offSymbol: playing ? "pause.fill" : "play.fill",
                   title: !web.live ? "Start" : (web.paused ? "Resume" : "Pause"), shortcut: "Space") { web.orbAction() }
            .disabled(!web.engineReady || web.state == .connecting)
    }
}

struct MuteButton: View {
    let on: Bool
    let onSymbol: String
    let offSymbol: String
    let title: String
    let shortcut: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: on ? onSymbol : offSymbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(on ? Color.white : Color.secondary)
                .frame(width: 34, height: 34)
                .background(on ? AnyShapeStyle(Color.orange.gradient) : AnyShapeStyle(.quaternary.opacity(0.6)), in: Circle())
        }
        .buttonStyle(.plain)
        .help("\(title) (\(shortcut))")
        .accessibilityLabel(title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Multiple choice: big options with letters, keys 1-6, an optional free answer; quiz results inline.
struct ChoiceCardView: View {
    let choice: ChoicePrompt
    @EnvironmentObject var web: WebController
    @Environment(\.junoTheme) private var theme
    @State private var other = ""
    private let letters = Array("ABCDEF")

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(choice.quiz ? "Quiz" : "Choose one", systemImage: choice.quiz ? "graduationcap" : "list.bullet.circle")
                .font(.caption.weight(.semibold)).foregroundStyle(theme.accent)
            Text(choice.question).font(.headline).fixedSize(horizontal: false, vertical: true)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 8)], spacing: 8) {
                ForEach(Array(choice.options.enumerated()), id: \.offset) { i, opt in
                    Button { web.choose(i) } label: {
                        HStack(spacing: 10) {
                            Text(String(letters[i])).font(.callout.weight(.bold))
                                .frame(width: 26, height: 26)
                                .background(badge(i).opacity(0.18), in: Circle())
                            Text(opt).multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                            if let mark = mark(i) { Image(systemName: mark).foregroundStyle(badge(i)) }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(fill(i), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(badge(i).opacity(0.5)))
                        .contentShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(KeyEquivalent(Character(String(i + 1))), modifiers: [])
                    .disabled(choice.answered != nil)
                    .help("Option \(String(letters[i])) (key \(i + 1), or say it)")
                }
            }
            if choice.allowOther && choice.answered == nil {
                HStack {
                    TextField("Other…", text: $other).textFieldStyle(.roundedBorder).onSubmit(sendOther)
                    Button("Send", action: sendOther).disabled(other.isEmpty)
                }
            }
            if let ok = choice.correct {
                Label(ok ? "Correct" : "Not quite", systemImage: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(ok ? .green : .red).font(.callout.weight(.semibold))
                if !choice.explanation.isEmpty { Text(choice.explanation).font(.callout).foregroundStyle(.secondary) }
            }
            if choice.answered == nil {
                Text("Click, press 1–\(choice.options.count), or say the letter or the answer.").font(.caption).foregroundStyle(.tertiary)
            }
        }
        .padding(14)
        .panelBackground(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(theme.accent.opacity(0.35)))
        .accessibilityElement(children: .contain)
    }

    private func sendOther() { web.choose(-1, text: other); other = "" }
    private func badge(_ i: Int) -> Color {
        guard choice.answered == i else { return theme.accent }
        if let ok = choice.correct { return ok ? .green : .red }
        return theme.accent
    }
    private func fill(_ i: Int) -> Color { choice.answered == i ? badge(i).opacity(0.15) : Color.secondary.opacity(0.08) }
    private func mark(_ i: Int) -> String? {
        guard choice.answered == i else { return nil }
        if let ok = choice.correct { return ok ? "checkmark.circle.fill" : "xmark.circle.fill" }
        return "checkmark"
    }
}

struct Banner: View {
    let symbol: String
    let tint: Color
    let text: String
    let dismiss: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .accessibilityLabel("Dismiss")
        }
        .padding(12)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
