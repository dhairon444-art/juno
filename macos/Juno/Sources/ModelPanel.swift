import SwiftUI

/// v0.15 (owner's pick, 12 Dec 2026): the Model panel. It chooses WHO answers, not which model holds a role (that
/// stays in Settings › Brain map). Rows: Auto (the router decides each turn, as before) and every brain the Brain
/// map has assigned that can hold a conversation: the talker, the thinker, and a cloud heavy brain with a key.
/// - Only a click changes anything; opening, hovering or scrolling the panel sends nothing.
/// - A pick reaches the engine at once as {"type":"route"}; the engine applies it at the next turn's routing step,
///   so a reply in progress finishes on the brain that started it. Nothing reloads or restarts, and the
///   conversation is kept.
/// - The filled dot is the engine's own report of who answered last (its "brain" event).
struct ModelPanel: View {
    @EnvironmentObject var web: WebController
    @EnvironmentObject var model: ModelProcess
    @ObservedObject private var ram = RAMMonitor.shared
    @ObservedObject private var cloud = CloudStore.shared
    @AppStorage("junoCloudNotes") private var cloudNotes = true
    @AppStorage("junoCloudNotesProvider") private var notesProvider = "anthropic"
    @Environment(\.junoPalette) private var palette
    @AppStorage(ModelRole.talker.key) private var talkerKey = JunoModels.defaults[.talker] ?? ""
    @AppStorage(ModelRole.thinker.key) private var thinkerKey = JunoModels.defaults[.thinker] ?? ""
    @AppStorage(ModelRole.heavy.key) private var heavyKey = ""
    @AppStorage(RoutePin.key) private var savedPin = RoutePin.auto.rawValue
    @State private var pin: RoutePin = RoutePin.chosen
    /// A pick made while Juno was answering: shown as "from your next turn" until that reply ends.
    @State private var pending: RoutePin?
    @State private var askCloud = false
    @State private var note: String?

    private struct Row: Identifiable {
        let id: RoutePin
        let name: String
        let tier: ModelTier?
        let role: String
        let help: String
        var repo: String? = nil
    }

    /// The rows, straight from the Brain map (re-read whenever Settings changes a role).
    private var rows: [Row] {
        _ = (talkerKey, thinkerKey, heavyKey)
        var out = [Row(id: .auto, name: "Auto", tier: nil, role: "", help: "The router picks the talker or the thinker for each turn")]
        let t = ModelProcess.voiceTalker()
        out.append(Row(id: .talker, name: JunoModels.model(t)?.name ?? JunoModels.short(t), tier: JunoModels.tier(t), role: "Talker",
                       help: help(t), repo: t))
        let k = ModelProcess.thinkerArgs()
        if k.count >= 2 {
            out.append(Row(id: .thinker, name: JunoModels.model(k[1])?.name ?? JunoModels.short(k[1]), tier: JunoModels.tier(k[1]),
                           role: "Thinker", help: help(k[1]), repo: k[1]))
        }
        let h = ModelProcess.heavyArgs()
        if h.count >= 2, let ref = CloudRef(h[1]) {
            out.append(Row(id: .heavy, name: "\(ref.provider.short) (cloud)", tier: .ultra, role: "Heavy",
                           help: "\(ref.provider.name), \(ref.model). Every turn goes to the cloud while it is pinned."))
        }
        return out
    }

    private func help(_ id: String) -> String {
        let m = JunoModels.model(id)
        let tier = JunoModels.tier(id)
        let mem = JunoModels.realGB(id).map { r in
            String(format: "%.1f GB", r.gb) + (r.measured ? ", measured when Juno loaded it" : ", the size of its weights (Juno measures it when it loads)")
        }
        return [m.map { $0.name + (mem.map { ": " + $0 } ?? "") }, "\(tier.rawValue): \(tier.help)", m?.note]
            .compactMap { $0 }.joined(separator: ". ")
    }

    private var busy: Bool {
        guard web.live else { return false }
        switch web.state {
        case .thinking, .checking, .working, .speaking: return true
        default: return false
        }
    }

    /// Who the engine says answered last.
    private var answered: RoutePin? {
        if web.lastPath.contains("heavy") { return .heavy }
        if web.lastPath.contains("thinker") { return .thinker }
        if web.lastPath.contains("talker") { return .talker }
        return nil
    }

    var body: some View {
        let list = rows
        VStack(alignment: .leading, spacing: 2) {
            ForEach(list) { r in row(r) }
            if let p = pending, let r = list.first(where: { $0.id == p }) {
                HStack(spacing: 6) {
                    Circle().strokeBorder(Mono.accent, style: StrokeStyle(lineWidth: 1.2, dash: [2, 2])).frame(width: 10, height: 10)
                    Text("From your next turn: \(r.name)").font(.system(size: 11)).lineLimit(1)
                    Spacer(minLength: 4)
                    Button("Undo") { undo() }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Mono.muted)
                        .accessibilityLabel("Undo the switch to \(r.name)")
                }
                .padding(.horizontal, 7).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).strokeBorder(Mono.accent.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
                .padding(.top, 3)
            }
            if askCloud, let r = list.first(where: { $0.id == .heavy }) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Pinning \(r.name) sends every turn to the cloud until you switch back or quit Juno.")
                        .font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        Button("Pin \(r.name)") { askCloud = false; apply(.heavy) }.controlSize(.small)
                        Button("Cancel") { askCloud = false }.controlSize(.small)
                    }
                }
                .padding(7)
                .background(RoundedRectangle(cornerRadius: 6).fill(Mono.raised))
                .padding(.top, 3)
            }
            cloudSection
            if let note {
                Text(note).font(.system(size: 10.5)).foregroundStyle(Mono.muted).fixedSize(horizontal: false, vertical: true).padding(.top, 2)
            }
            footer(list)
        }
        .onAppear(perform: reconcile)
        .onChange(of: thinkerKey) { _, _ in reconcile() }
        .onChange(of: heavyKey) { _, _ in reconcile() }
        .onChange(of: savedPin) { _, _ in if pending == nil { pin = RoutePin.chosen } }
        .onChange(of: busy) { _, now in   // that reply ended: the pick is now in effect
            if !now, let p = pending { pin = p; pending = nil }
        }
    }

    private func row(_ r: Row) -> some View {
        let selected = (pending == nil ? pin : pending!) == r.id
        let isPending = pending == r.id
        let live = answered == r.id
        _ = model.modelMemTick   // redraw when the engine reports a measurement
        let mem = r.repo.flatMap(JunoModels.realGB)
        return Button { pick(r.id) } label: {
            HStack(alignment: .top, spacing: 8) {
                radio(selected: selected, pending: isPending).padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(r.name).font(.system(size: 12)).foregroundStyle(Mono.text).lineLimit(1).layoutPriority(2)
                        if live {
                            Circle().fill(palette.styled ? Mono.trace : Mono.text).frame(width: 6, height: 6)
                                .help("Answered your last turn")
                                .accessibilityLabel("answered last")
                        }
                        Spacer(minLength: 4)
                        if let mem {
                            // v0.16: this model's own memory: measured by the engine, or its weights on disk (~).
                            Text((mem.measured ? "" : "~") + String(format: "%.1f GB", mem.gb))
                                .font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Mono.muted).fixedSize()
                        }
                    }
                    if r.tier != nil || !r.role.isEmpty {
                        HStack(spacing: 6) {
                            if let t = r.tier { tierTag(t) }
                            if !r.role.isEmpty { Text(r.role).font(.system(size: 10)).foregroundStyle(Mono.faint).lineLimit(1) }
                        }
                    }
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: palette.styled ? 0 : 6).fill(selected ? Mono.sel : Color.clear))
            .overlay(alignment: .leading) {
                if selected && palette == .atomic { Rectangle().fill(Mono.accent).frame(width: 3) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(r.help)
        .accessibilityLabel("\(r.name)\(r.tier.map { ", \($0.rawValue)" } ?? "")\(r.role.isEmpty ? "" : ", \(r.role)")"
                            + (mem.map { String(format: ", %.1f gigabytes", $0.gb) } ?? ""))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Monochrome and Atomic: a radio dot (Atomic's fills yellow); Grid: (*) and ( ).
    @ViewBuilder private func radio(selected: Bool, pending: Bool) -> some View {
        if palette == .grid {
            Text(selected && !pending ? "(*)" : (pending ? "(~)" : "( )"))
                .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                .foregroundStyle(selected ? Mono.accent : Mono.muted)
        } else {
            ZStack {
                Circle().strokeBorder(selected ? Mono.accent : (palette == .atomic ? Mono.frame : Mono.faint),
                                      style: StrokeStyle(lineWidth: palette == .atomic ? 2 : 1.4, dash: pending ? [2, 2] : []))
                if selected && !pending { Circle().fill(Mono.accent).padding(palette == .atomic ? 3.5 : 3) }
            }
            .frame(width: palette == .atomic ? 14 : 12, height: palette == .atomic ? 14 : 12)
        }
    }

    @ViewBuilder private func tierTag(_ t: ModelTier) -> some View {
        switch palette {
        case .grid:
            Text("<\(t.rawValue.uppercased())>").font(.system(size: 9.5, weight: .bold, design: .monospaced)).foregroundStyle(Mono.muted).fixedSize()
        case .atomic:
            Text(t.rawValue.uppercased()).font(.system(size: 9, weight: .bold, design: .monospaced)).tracking(0.6).foregroundStyle(Mono.muted)
                .padding(.horizontal, 4).padding(.vertical, 1)
                .overlay(Rectangle().strokeBorder(Mono.frame))
                .fixedSize()
        case .mono:
            Text(t.rawValue).font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Mono.muted)
                .padding(.horizontal, 4).padding(.vertical, 1)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Mono.line))
                .fixedSize()
        }
    }

    private func footer(_ list: [Row]) -> some View {
        _ = ram.reading   // refresh every few seconds
        let engineGB = model.enginePID.map(RAMMonitor.footprint) ?? 0
        let who = answered.flatMap { a in list.first { $0.id == a }?.name }
        return HStack(spacing: 4) {
            Text(pin == .auto || list.first(where: { $0.id == pin }) == nil ? (who.map { "Answering: \($0)" } ?? "Auto")
                 : "Pinned: \(list.first { $0.id == pin }?.name ?? "")")
                .lineLimit(1)
            if engineGB > 0.05 {
                Spacer(minLength: 4)
                Text(String(format: "Juno %.1f GB now", engineGB)).monospacedDigit().fixedSize()
                    .help("What Juno's engine uses right now: the loaded models, speech recognition, the voice and their working memory (the thinker sleeps after 5 idle minutes)")
            }
        }
        .font(.system(size: 10.5)).foregroundStyle(Mono.muted)
        .padding(.top, 6).padding(.horizontal, 2)
        .overlay(alignment: .top) {
            if palette == .mono { Rectangle().fill(Mono.line).frame(height: 1).padding(.top, 2) }
            else { Line().stroke(Mono.frame, style: StrokeStyle(lineWidth: 1, dash: [3, 3])).frame(height: 1).padding(.top, 2) }
        }
    }

    // MARK: choosing

    private func pick(_ p: RoutePin) {
        note = nil
        let current = pending ?? pin
        guard p != current else { return }   // the row already chosen: nothing happens
        if p == .heavy { askCloud = true; return }
        askCloud = false
        apply(p)
    }

    private func apply(_ p: RoutePin) {
        RoutePin.choose(p)
        savedPin = RoutePin.chosen.rawValue
        if busy { pending = p == pin ? nil : p } else { pin = p; pending = nil }
        send(p)
    }

    private func undo() {
        guard pending != nil else { return }
        pending = nil
        RoutePin.choose(pin)
        savedPin = RoutePin.chosen.rawValue
        send(pin)
    }

    private func send(_ p: RoutePin) {
        web.sendToEngine(["type": "route", "route": p.rawValue])
    }

    /// The Brain map changed: a pinned role that no longer exists falls back to Auto (said once).
    private func reconcile() {
        let chosen = RoutePin.chosen
        if pending == nil { pin = chosen }
        if RoutePin.effective() != chosen {
            let gone = chosen == .heavy ? "The cloud heavy brain" : "The thinker"
            RoutePin.choose(.auto)
            savedPin = RoutePin.auto.rawValue
            pin = .auto
            pending = nil
            note = "\(gone) is no longer in the Brain map, so Auto is back on."
            send(.auto)
        }
    }

    // MARK: cloud models (v0.19.2)

    private struct CloudUse: Identifiable {
        let id: String
        let provider: CloudProvider
        let name: String
        let use: String
    }

    /// The cloud models Juno uses, from the saved keys and the Brain map: the notes model behind the talker, a cloud
    /// heavy brain, and any key saved without a role. Nothing is sent to check them unless the bolt is clicked.
    private var cloudUses: [CloudUse] {
        var out: [CloudUse] = []
        let want = CloudProvider(rawValue: notesProvider) ?? .anthropic
        if cloudNotes, let a = cloud.hasKey[want] == true ? want : CloudProvider.allCases.first(where: { cloud.hasKey[$0] == true }) {
            out.append(CloudUse(id: "notes", provider: a, name: a == .anthropic ? "Claude Haiku" : "Gemini",
                                use: "Notes behind the talker, and hard requests"))
        }
        if let ref = CloudRef(heavyKey), cloud.hasKey[ref.provider] == true {
            let m = ref.model == "default" ? cloud.selectedModel(ref.provider) : ref.model
            out.append(CloudUse(id: "heavy", provider: ref.provider, name: m.isEmpty || m == "default" ? ref.provider.short : m,
                                use: "Heavy brain: asks before each use"))
        }
        for p in CloudProvider.allCases where cloud.hasKey[p] == true && !out.contains(where: { $0.provider == p }) {
            out.append(CloudUse(id: "key-" + p.rawValue, provider: p, name: p.short, use: "Key saved, no role yet (Brain map)"))
        }
        return out
    }

    @ViewBuilder private var cloudSection: some View {
        let uses = cloudUses
        if !uses.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text(palette == .grid ? "> cloud" : palette == .atomic ? "CLOUD" : "Cloud")
                    .font(.system(size: 10, weight: .semibold)).tracking(palette == .atomic ? 1 : 0).foregroundStyle(Mono.faint)
                    .padding(.top, 6).padding(.horizontal, 6)
                ForEach(uses) { u in cloudRow(u) }
            }
        }
    }

    private func cloudRow(_ u: CloudUse) -> some View {
        let restart = (cloud.changedAt ?? .distantPast) > model.startedAt
        let st: (String, Color) = !web.online ? ("offline", Mono.warn)
            : restart ? ("used from the next start", Mono.warn)
            : (cloud.state[u.provider]?.label ?? "not checked yet", CloudStore.color(cloud.state[u.provider]))
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: "cloud").font(.system(size: 10, weight: .semibold)).foregroundStyle(Mono.muted).frame(width: 12).padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(u.name).font(.system(size: 12)).foregroundStyle(Mono.text).lineLimit(1)
                    cloudBadge
                    Spacer(minLength: 4)
                    if cloud.testing == u.provider { ProgressView().controlSize(.mini) } else {
                        Button { Task { await cloud.test(u.provider) } } label: { Image(systemName: "bolt.horizontal").font(.system(size: 10)) }
                            .buttonStyle(.plain).foregroundStyle(Mono.muted).help("Check the \(u.provider.short) key now")
                            .accessibilityLabel("Check the \(u.provider.short) key")
                    }
                }
                HStack(spacing: 4) {
                    Circle().fill(st.1).frame(width: 5, height: 5)
                    Text(st.0).foregroundStyle(st.1)
                    Text("· " + u.use).foregroundStyle(Mono.faint).lineLimit(1)
                }
                .font(.system(size: 10))
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .help("\(u.provider.name): \(u.use). Status: \(st.0).")
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var cloudBadge: some View {
        switch palette {
        case .grid:
            Text("<CLOUD>").font(.system(size: 9.5, weight: .bold, design: .monospaced)).foregroundStyle(Mono.accent).fixedSize()
        case .atomic:
            Text("CLOUD").font(.system(size: 9, weight: .bold, design: .monospaced)).tracking(0.6).foregroundStyle(Mono.accentInk)
                .padding(.horizontal, 4).padding(.vertical, 1).background(Rectangle().fill(Mono.accent)).fixedSize()
        case .mono:
            Text("Cloud").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Mono.muted)
                .padding(.horizontal, 4).padding(.vertical, 1)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Mono.line)).fixedSize()
        }
    }
}
