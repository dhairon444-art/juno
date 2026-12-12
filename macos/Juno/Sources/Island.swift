import AppKit
import Combine
import SwiftUI

/// The Island: Juno inside the notch, like a Dynamic Island. It is pure black and flush with the top of the
/// screen, so it reads as part of the notch. At rest it is invisible. During a conversation it grows only
/// SIDEWAYS within the menu bar height (the voice line on the left wing, a status dot on the right),
/// never covering anything below the menu bar, and lets every click through to the menu bar. It drops down
/// into the compact panel only when the pointer rests on the notch (including a pending confirmation), and folds back
/// when the pointer leaves. Notched displays only (the menu bar icon covers the rest); hidden over
/// full-screen apps.
@MainActor
final class IslandController: ObservableObject {
    enum Mode: Equatable { case hidden, compact, expanded, confirm }

    @Published private(set) var mode: Mode = .hidden
    @Published var hovering = false { didSet { if oldValue != hovering { refresh() } } }
    /// The type field in the compact panel has focus: stay open.
    @Published var typing = false { didSet { refresh() } }
    /// A reply arrived while the window is away: the right wing says so until it's read (hover).
    @Published private(set) var unread = false
    private var lastCaption = ""
    /// Juno's main window is on screen.
    @Published private(set) var mainVisible = false
    /// Notch geometry of the notched screen (points): width and height of the physical notch.
    @Published private(set) var notch = CGSize(width: 200, height: 32)

    private let web: WebController
    private let prefs: Prefs
    private let open: () -> Void
    private var panel: IslandPanel?
    private var bag = Set<AnyCancellable>()
    private var timer: Timer?
    private var monitors: [Any] = []
    private var collapseWork: DispatchWorkItem?
    private var hoverWork: DispatchWorkItem?
    /// -JunoIslandDemo: keep the Island visible without a live session (screenshots).
    var demo = false

    static let wing: CGFloat = 44
    @Published private(set) var compactWing: CGFloat = 44
    static var enabled: Bool { (UserDefaults.standard.object(forKey: "junoIslandEnabled") == nil || UserDefaults.standard.bool(forKey: "junoIslandEnabled")) }
    /// The display with a notch (the island lives only there).
    static var notchedScreen: NSScreen? { NSScreen.screens.first { $0.safeAreaInsets.top > 0 } }
    static var notched: Bool { notchedScreen != nil }

    init(web: WebController, prefs: Prefs, open: @escaping () -> Void) {
        self.web = web
        self.prefs = prefs
        self.open = open
        web.$state.sink { [weak self] _ in DispatchQueue.main.async { self?.refresh() } }.store(in: &bag)
        web.$turns.sink { [weak self] turns in
            guard let self, let t = turns.last, t.speaker == .juno, !t.text.isEmpty, t.text != self.lastCaption else { return }
            self.lastCaption = t.text
            if !self.mainVisible { self.unread = true; DispatchQueue.main.async { self.refresh() } }
        }.store(in: &bag)
        web.$confirm.sink { [weak self] _ in DispatchQueue.main.async { self?.refresh() } }.store(in: &bag)
        web.$choice.sink { [weak self] _ in DispatchQueue.main.async { self?.refresh() } }.store(in: &bag)
        web.$live.sink { [weak self] _ in DispatchQueue.main.async { self?.refresh() } }.store(in: &bag)
        // v0.18: a notification shows the Island at rest (one pulse of the line, then a dot until the panel is seen).
        NoticeStore.shared.$items.sink { [weak self] _ in DispatchQueue.main.async { self?.refresh() } }.store(in: &bag)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.refresh() }.store(in: &bag)
        NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                let main = NSApp.windows.first { !($0 is NSPanel) && $0.title == "Juno" }
                self?.mainVisible = main?.occlusionState.contains(.visible) ?? false
                if self?.mainVisible == true { self?.unread = false }
                self?.refresh()
            }
            .store(in: &bag)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.refresh(); self?.place(animated: false) }.store(in: &bag)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.refresh() }.store(in: &bag)
        // Pointer on the physical notch opens the panel. Watching the pointer needs no permission; the
        // island itself ignores the mouse while compact, so the menu bar keeps every click.
        let handler: (NSEvent) -> Void = { [weak self] e in Task { @MainActor in self?.pointerMoved(clicked: e.type == .leftMouseDown) } }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown], handler: handler) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown], handler: { e in handler(e); return e }) { monitors.append(l) }
    }

    /// The physical notch on screen (bottom-left origin), from the real safe menu-bar areas.
    private func notchRect(_ s: NSScreen) -> NSRect {
        let h = s.safeAreaInsets.top
        let left = s.auxiliaryTopLeftArea?.width ?? (s.frame.width - 200) / 2
        let right = s.auxiliaryTopRightArea?.width ?? (s.frame.width - 200) / 2
        let w = max(1, s.frame.width - left - right)
        return NSRect(x: s.frame.minX + left, y: s.frame.maxY - h, width: w, height: h)
    }

    /// Opened by a click or the hotkey while another app holds the notch: stays open until the pointer leaves
    /// the panel (or the hotkey again), since hovering there belongs to the other app.
    private var openedOnPurpose = false
    /// The pointer has been over the open panel since it opened.
    private var visited = false

    /// Control-Option-J: open the panel, or close it.
    func toggleOpen() {
        guard Self.enabled, Self.notchedScreen != nil else { open(); return }
        collapseWork?.cancel(); collapseWork = nil
        if hovering { openedOnPurpose = false; visited = false; hovering = false } else { openedOnPurpose = true; visited = false; hovering = true }
    }

    /// Another app keeps a window over the physical notch (Vorssaint and the like): window bounds only,
    /// no permission needed.
    private func notchTaken(_ s: NSScreen) -> Bool {
        let n = notchRect(s)
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains { w in
            guard (w[kCGWindowOwnerPID as String] as? pid_t) != ProcessInfo.processInfo.processIdentifier,
                  (w[kCGWindowLayer as String] as? Int ?? 0) >= Int(NSWindow.Level.mainMenu.rawValue),
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { return false }
            let r = CGRect(x: b["X"] ?? 0, y: primaryH - (b["Y"] ?? 0) - (b["Height"] ?? 0), width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            guard r.width < s.frame.width * 0.75 else { return false }   // not the menu bar's own backing window
            return r.intersection(n).width > n.width * 0.6
        }
    }

    private func pointerMoved(clicked: Bool = false) {
        guard Self.enabled, let s = Self.notchedScreen else { return }
        updateHitTesting()
        let p = NSEvent.mouseLocation
        let target = notchRect(s)
        if target.contains(p), !hovering {
            guard hoverWork == nil, !frontIsFullScreen(s) else { return }
            if clicked { openedOnPurpose = true; visited = true; hovering = true; return }
            // The other app owns hover on a shared notch; Juno opens on a click (above it) or the hotkey.
            if notchTaken(s) { return }
            let work = DispatchWorkItem { [weak self] in
                self?.hoverWork = nil
                guard target.contains(NSEvent.mouseLocation) else { return }
                self?.hovering = true
            }
            hoverWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
        } else if !target.contains(p) {
            hoverWork?.cancel(); hoverWork = nil
            if hovering, let f = panel?.frame {
                if f.contains(p) { visited = true }
                // Opened by the hotkey away from the notch: it waits for the pointer to visit before folding.
                else if !openedOnPurpose || visited { pointerLeft() }
            }
        }
    }

    private func updateHitTesting() {
        guard let panel, let s = Self.notchedScreen else { return }
        let p = NSEvent.mouseLocation, n = notchRect(s)
        // Even when open, menu bar items outside the physical notch keep their clicks.
        panel.ignoresMouseEvents = mode == .compact || (p.y >= n.minY && !n.contains(p))
    }

    /// The island's own content reports the pointer leaving: fold back after a moment.
    func pointerLeft() {
        guard collapseWork == nil else { return }
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.collapseWork = nil
            self.typing = false
            self.hovering = false
            self.openedOnPurpose = false
            self.visited = false
        }
        collapseWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: w)
    }
    func pointerEntered() { collapseWork?.cancel(); collapseWork = nil }

    /// A full-screen app is in front on that display (its window covers the whole screen): stay out of the way.
    private func frontIsFullScreen(_ s: NSScreen) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return false }
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        return info.contains { w in
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == front.processIdentifier, (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { return false }
            let r = NSRect(x: b["X"] ?? 0, y: primaryH - (b["Y"] ?? 0) - (b["Height"] ?? 0), width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            return abs(r.width - s.frame.width) < 2 && abs(r.height - s.frame.height) < 2 && abs(r.minX - s.frame.minX) < 2 && abs(r.minY - s.frame.minY) < 2
        }
    }

    func refresh() {
        let next: Mode
        if demo, let f = UserDefaults.standard.string(forKey: "JunoIslandMode"),
           let m = ["idle": Mode.hidden, "compact": Mode.compact, "pill": .compact, "expanded": .expanded, "confirm": .confirm][f] {
            next = m
        } else if !Self.enabled || Self.notchedScreen == nil {
            next = .hidden   // no notch: the menu bar icon's panel does this job
        } else if Self.notchedScreen.map(frontIsFullScreen) == true {
            next = .hidden
        } else if hovering || typing {
            next = web.confirm != nil || (web.choice != nil && web.choice?.answered == nil) ? .confirm : .expanded
        } else if web.live || web.confirm != nil || (web.choice != nil && web.choice?.answered == nil) || NoticeStore.shared.islandDot {
            next = .compact
        } else {
            next = .hidden   // at rest: just the notch
        }
        let wingsChanged = next == .compact ? refreshCompactSpace() : false
        if next == .expanded { unread = false }
        guard wingsChanged || next != mode || (next != .hidden && panel?.isVisible != true) else { return }
        mode = next
        apply()
    }

    /// Window bounds are available without asking for Accessibility or Screen Recording access.
    /// Some menu extras share a screen-wide system window, so this is deliberately best effort.
    private func refreshCompactSpace() -> Bool {
        guard let screen = Self.notchedScreen else { return false }
        let n = notchRect(screen)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let occupied: [CGRect] = windows.compactMap { w in
            guard (w[kCGWindowOwnerPID as String] as? pid_t) != ProcessInfo.processInfo.processIdentifier,
                  (w[kCGWindowLayer as String] as? Int ?? 0) >= Int(NSWindow.Level.mainMenu.rawValue),
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
            let r = CGRect(x: b["X"] ?? 0, y: primaryHeight - (b["Y"] ?? 0) - (b["Height"] ?? 0),
                           width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            // The menu bar backing window provides no per-item information.
            guard r.width < screen.frame.width * 0.75 else { return nil }
            return r
        }
        let width = CompactIslandSpace.wing(notch: n, occupied: occupied, maximum: Self.wing)
        guard width != compactWing else { return false }
        compactWing = width
        return true
    }

    private func apply() {
        if mode == .hidden {
            timer?.invalidate(); timer = nil
            panel?.orderOut(nil)
            return
        }
        if panel == nil { makePanel() }
        if timer == nil {
            // Cheap: one check a second while the island is up (full-screen apps, Space changes).
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
        }
        // Compact: clicks go through to the menu bar. Open: the panel takes the mouse.
        place(animated: panel?.isVisible == true)
        updateHitTesting()
        // Open, Juno's panel goes above other notch apps (Vorssaint draws its own hover panel one level up
        // from ours, which hid Juno's); compact it stays below them, where it already steps aside.
        let open = mode == .expanded || mode == .confirm
        panel?.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + (open ? 3 : 1))
        panel?.orderFrontRegardless()
        // A text-field click may make this nonactivating panel key; presenting it never does.
    }

    /// Height of what drops below the notch.
    private var dropHeight: CGFloat {
        switch mode {
        case .expanded: return 128
        case .confirm: return web.choice != nil && web.confirm == nil ? 76 + CGFloat(min(web.choice?.options.count ?? 0, 6)) * 30 : 132
        default: return 0
        }
    }

    func size(for m: Mode) -> CGSize {
        switch m {
        case .hidden: return .zero
        case .compact: return CGSize(width: notch.width + 2 * compactWing, height: notch.height)
        case .expanded: return CGSize(width: max(420, notch.width + 156), height: notch.height + 128)
        case .confirm: return CGSize(width: max(420, notch.width + 156), height: notch.height + dropHeight)
        }
    }

    private func makePanel() {
        let p = IslandPanel(contentRect: NSRect(origin: .zero, size: CGSize(width: 300, height: 32)),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .mainMenu + 1   // above the menu bar, like the notch itself
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        p.hidesOnDeactivate = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.isMovable = false
        p.becomesKeyOnlyIfNeeded = true
        p.appearance = NSAppearance(named: .darkAqua)   // always black with light ink
        let root = IslandView(controller: self, openJuno: open)
            .environmentObject(web).environmentObject(prefs)
            // Window-wide AMOLED backgrounds would fill the transparent curved corners.
            .environment(\.junoTheme, .mono)
            .tint(.white)
            .environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: root)
        // The native window owns the animated bounds; content must not impose its expanded minimum.
        host.sizingOptions = []
        host.wantsLayer = true
        host.layer?.backgroundColor = .clear
        p.contentView = host
        panel = p
    }

    func place(animated: Bool) {
        guard let panel, let s = Self.notchedScreen, mode != .hidden else { return }
        let n = notchRect(s)
        if notch != n.size { notch = n.size }
        let size = size(for: mode)
        // Flush with the top of the screen, centred on the notch.
        let frame = NSRect(x: n.midX - size.width / 2, y: s.frame.maxY - size.height, width: size.width, height: size.height)
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let growing = frame.width * frame.height > panel.frame.width * panel.frame.height
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = growing ? 0.45 : 0.35
                ctx.timingFunction = growing ? CAMediaTimingFunction(controlPoints: 0.32, 1.2, 0.6, 1)
                                             : CAMediaTimingFunction(controlPoints: 0.25, 1.0, 0.35, 1)
                ctx.allowsImplicitAnimation = true
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true)
        }
    }
}

/// A borderless panel that can take key focus (for Return/Esc on confirmations) without
/// activating Juno.
final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - Views

struct IslandView: View {
    @ObservedObject var controller: IslandController
    let openJuno: () -> Void
    @EnvironmentObject var web: WebController
    @EnvironmentObject var prefs: Prefs
    @Environment(\.junoTheme) private var theme
    @Environment(\.amoled) private var amoled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// v0.18: notifications (the line brightens once when one lands; the dot stays until the panel is seen).
    @ObservedObject private var notices = NoticeStore.shared
    @State private var flash = false

    /// What the Island shows, in priority order.
    private var look: (text: String, symbol: String, tint: Color) {
        if web.error != nil && !web.live { return ("Something went wrong", "exclamationmark.triangle.fill", .orange) }
        if web.micMuted && (web.state == .listening || web.state == .hearing) { return ("Mic muted", "mic.slash.fill", .orange) }
        switch web.state {
        case .idle, .connecting: return ("Starting", "ellipsis", .gray)
        case .listening: return ("Listening", "waveform", .green)
        case .hearing: return ("Hearing you", "waveform", .green)
        case .thinking: return ("Thinking", "sparkles", .purple)
        case .checking:
            if let r = web.research { return (r.text.hasPrefix("Reading") ? shortReading(r.text) : "Researching", "globe", .blue) }
            return (web.online ? "Checking online" : "Offline", web.online ? "globe" : "wifi.slash", web.online ? .blue : .orange)
        case .working: return ("Working", "gearshape.fill", .blue)
        case .speaking: return web.voiceMuted ? ("Replying in text", "text.bubble.fill", .white) : ("Speaking", "waveform", .white)
        case .paused: return ("Paused", "pause.fill", .gray)
        }
    }

    private func shortReading(_ s: String) -> String {
        // "Reading 6 pages: a, b, c" -> "Reading 6 pages"
        String(s.split(separator: ":").first ?? Substring(s))
    }

    var body: some View {
        let l = look
        Group {
            switch controller.mode {
            case .confirm:
                dropDown { if web.confirm == nil, let ch = web.choice { choiceCard(ch) } else { confirmCard } }
            case .expanded:
                dropDown { JunoCompactPanel(openJuno: openJuno) { controller.typing = $0 } }
            default:
                wings(l)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            GeometryReader { g in
                NotchShape(radius: min(26, max(18, g.size.height * 0.17))).fill(.black)
            }
        }
        .clipShape(NotchShape(radius: controller.mode == .compact ? 18 : 26))
        .onHover { inside in if inside { controller.pointerEntered() } else { controller.pointerLeft() } }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: web.state)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(AssistantName.current): \(l.text)")
    }

    /// Compact: black wings either side of the notch, within the menu bar height.
    private func wings(_ l: (text: String, symbol: String, tint: Color)) -> some View {
        let n = controller.notch, w = controller.compactWing
        return HStack(spacing: 0) {
            if w > 0 {
                PresenceView(meter: web.meter, state: web.live ? (web.paused ? .paused : web.state) : .idle,
                             form: .line, compact: true)
                    .frame(width: w - 20, height: min(18, n.height * 0.45))
                    // v0.18: at rest (shown only for a notification) the line is dim; it brightens once when one lands.
                    .opacity(web.live || flash ? 1 : 0.4)
                    .brightness(flash ? 0.25 : 0)
                    .shadow(color: .white.opacity(flash ? 0.7 : 0), radius: flash ? 4 : 0)
                    .frame(width: w, height: n.height)
            }
            Color.clear.frame(width: n.width, height: n.height)
            if w > 0 {
                // A fixed-size dot cannot truncate or compete with another app's label.
                // v0.18: a notification not yet seen makes it a little larger and full white.
                let dot = notices.islandDot
                Circle().fill(.white.opacity(dot ? 1 : (web.paused ? 0.35 : 0.8)))
                    .frame(width: dot ? 6 : 4, height: dot ? 6 : 4)
                    .frame(width: w, height: n.height)
            }
        }
        .frame(width: n.width + 2 * w, height: n.height)
        .onChange(of: notices.pulse) { _, _ in
            guard !reduceMotion else { return }
            withAnimation(.easeOut(duration: 0.25)) { flash = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { withAnimation(.easeInOut(duration: 0.5)) { flash = false } }
        }
        .accessibilityHidden(true)
    }

    /// Open: the black notch shape grows down into a panel.
    private func dropDown<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: controller.notch.height)
            content()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func choiceCard(_ ch: ChoicePrompt) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(ch.question).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white).lineLimit(2)
            ForEach(Array(ch.options.prefix(6).enumerated()), id: \.offset) { i, o in
                Button { web.choose(i) } label: {
                    HStack(spacing: 8) {
                        Text(String(Array("ABCDEF")[i])).font(.caption.weight(.bold)).foregroundStyle(theme.accent)
                        Text(o).font(.callout).foregroundStyle(.white).lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Color.white.opacity(0.1), in: Capsule())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(KeyEquivalent(Character(String(i + 1))), modifiers: [])
            }
        }
        .padding(12)
    }

    private var confirmCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("\(AssistantName.current) wants to", systemImage: "checkmark.shield.fill")
                .font(.caption.weight(.semibold)).foregroundStyle(theme.accent)
            Text(web.confirm?.text ?? "")
                .font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
                .lineLimit(3).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            HStack {
                Text("Say yes or no, or press Return / Esc").font(.caption2).foregroundStyle(.white.opacity(0.6))
                Spacer()
                Button { web.answer(false) } label: { Label("Cancel", systemImage: "xmark") }
                    .keyboardShortcut(.cancelAction)
                Button { web.answer(true) } label: { Label("Confirm", systemImage: "checkmark") }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(theme.accent)
            }
            .controlSize(.small)
        }
        .padding(12)
        .environment(\.colorScheme, .dark)
    }
}

/// Content cross-fade while the Island morphs: fade, blur and a slight scale.
struct IslandMorph: ViewModifier {
    let t: Double
    func body(content: Content) -> some View {
        content.opacity(1 - t).blur(radius: 6 * t).scaleEffect(1 - 0.06 * t)
    }
}

/// Checking online: a small moon circles the tiny orb (10 fps, only while checking).
struct MoonDot: View {
    let tint: Color
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { ctx in
            let a = ctx.date.timeIntervalSinceReferenceDate * 2.4
            Circle().fill(tint).frame(width: 4, height: 4)
                .shadow(color: tint, radius: 2)
                .offset(x: cos(a) * 15, y: sin(a) * 6)
        }
        .allowsHitTesting(false)
    }
}

/// Thinking: a soft highlight sweeps across the label.
struct Shimmer: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        if on {
            content.overlay {
                TimelineView(.animation(minimumInterval: 1 / 30)) { ctx in
                    let p = (ctx.date.timeIntervalSinceReferenceDate * 0.8).truncatingRemainder(dividingBy: 1.6) - 0.3
                    LinearGradient(stops: [.init(color: .clear, location: p - 0.15), .init(color: .white.opacity(0.85), location: p),
                                           .init(color: .clear, location: p + 0.15)], startPoint: .leading, endPoint: .trailing)
                        .mask(content)
                        .blendMode(.plusLighter)
                }
                .allowsHitTesting(false)
            }
        } else {
            content
        }
    }
}

/// Five bars: follow the live level while listening or speaking, ripple gently while busy.
struct LevelBars: View {
    @ObservedObject var meter: AudioMeter
    let speaking: Bool
    let muted: Bool
    private var level: Double { speaking ? meter.out : (muted ? 0 : meter.mic) }
    let tint: Color
    let active: Bool
    let busy: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase = false
    private let weights: [Double] = [0.55, 0.85, 1.0, 0.8, 0.5]

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<5, id: \.self) { i in
                Capsule().fill(tint)
                    .frame(width: 3, height: height(i))
            }
        }
        .frame(height: 18)
        .onAppear { if busy && !reduceMotion { withAnimation(.easeInOut(duration: 0.7).repeatForever()) { phase = true } } }
        .onChange(of: busy) { _, b in
            phase = false
            if b && !reduceMotion { withAnimation(.easeInOut(duration: 0.7).repeatForever()) { phase = true } }
        }
        .accessibilityHidden(true)
    }

    private func height(_ i: Int) -> CGFloat {
        if active {
            // Real spectrum: bars 0-4 take bands 1-5 (voice range), scaled by the overall level.
            let b = meter.bands
            let band = b.count == 8 ? b[i + 1] : weights[i]
            return CGFloat(4 + min(1, level * 6) * 14 * (0.35 + 0.65 * min(1, band)))
        }
        if busy { return CGFloat(phase ? (i % 2 == 0 ? 14 : 6) : (i % 2 == 0 ? 6 : 14)) }
        return 4
    }
}

struct IslandEye: View {
    @ObservedObject private var watch = ScreenWatch.shared
    var body: some View {
        if watch.watching {
            Button { _ = watch.stop() } label: { Image(systemName: "eye.fill").font(.caption).foregroundStyle(.blue) }
                .buttonStyle(.plain).help("Watching your screen. Click to stop.")
        }
    }
}

struct IslandButton: View {
    let symbol: String
    let on: Bool
    var tint: Color = .white
    let help: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(on ? .black : tint)
                .frame(width: 30, height: 26)
                .background(on ? AnyShapeStyle(Color.orange) : AnyShapeStyle(Color.white.opacity(0.14)), in: Capsule())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Settings › Appearance › Island.
struct IslandSettingsSection: View {
    @AppStorage("junoIslandEnabled") private var enabled = true
    var body: some View {
        Section {
            Toggle("Show Juno in the notch", isOn: $enabled)
        } header: {
            Text("Island")
        } footer: {
            Text("During a conversation the notch widens: the voice line on the left, a status dot on the right. Rest the pointer on the notch (or click it) for the panel. Hidden at rest and over full-screen apps. Without a notch, click the menu bar icon.")
        }
    }
}

/// Reserve the same space on each side, leaving six points before another menu extra.
/// A competing notch overlay leaves no room; keep Juno inside the physical notch in that case.
struct CompactIslandSpace {
    static func wing(notch: CGRect, occupied: [CGRect], maximum: CGFloat) -> CGFloat {
        var available = maximum
        let band = notch.insetBy(dx: -maximum - 6, dy: 0)
        for r in occupied where r.intersects(band) {
            if r.intersects(notch) { return 0 }
            if r.maxX <= notch.minX { available = min(available, notch.minX - r.maxX - 6) }
            if r.minX >= notch.maxX { available = min(available, r.minX - notch.maxX - 6) }
        }
        // Below this width the line would be cramped by the curved shoulder: hide both wings.
        return available >= 36 ? available : 0
    }
}

/// Inverse fillets at the screen edge and circular bottom corners, one continuous silhouette.
struct NotchShape: Shape {
    var radius: CGFloat
    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }
    func path(in r: CGRect) -> Path {
        let shoulder: CGFloat = min(12, r.height / 3)
        let left = r.minX + shoulder, right = r.maxX - shoulder
        let c = min(radius, max(0, r.height - shoulder), (right - left) / 2)
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: right, y: r.minY + shoulder),
                       control: CGPoint(x: right, y: r.minY))
        p.addLine(to: CGPoint(x: right, y: r.maxY - c))
        p.addArc(center: CGPoint(x: right - c, y: r.maxY - c), radius: c,
                 startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        p.addLine(to: CGPoint(x: left + c, y: r.maxY))
        p.addArc(center: CGPoint(x: left + c, y: r.maxY - c), radius: c,
                 startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        p.addLine(to: CGPoint(x: left, y: r.minY + shoulder))
        p.addQuadCurve(to: CGPoint(x: r.minX, y: r.minY), control: CGPoint(x: left, y: r.minY))
        p.closeSubpath()
        return p
    }
}
