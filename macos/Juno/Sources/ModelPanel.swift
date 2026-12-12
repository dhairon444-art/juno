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
    }

    /// The rows, straight from the Brain map (re-read whenever Settings changes a role).
    private var rows: [Row] {
        _ = (talkerKey, thinkerKey, heavyKey)
        var out = [Row(id: .auto, name: "Auto", tier: nil, role: "", help: "The router picks the talker or the thinker for each turn")]
        let t = ModelProcess.voiceTalker()
        out.append(Row(id: .talker, name: JunoModels.model(t)?.name ?? JunoModels.short(t), tier: JunoModels.tier(t), role: "Talker",
                       help: help(t)))
        let k = ModelProcess.thinkerArgs()
        if k.count >= 2 {
            out.append(Row(id: .thinker, name: JunoModels.model(k[1])?.name ?? JunoModels.short(k[1]), tier: JunoModels.tier(k[1]),
                           role: "Thinker", help: help(k[1])))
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
        return [m.map { "\($0.name): \(String(format: "%.1f", $0.ramGB)) GB loaded" }, "\(tier.rawValue): \(tier.help)", m?.note]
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
        return Button { pick(r.id) } label: {
            HStack(alignment: .center, spacing: 8) {
                ZStack {
                    Circle().strokeBorder(selected ? Mono.accent : Mono.faint,
                                          style: StrokeStyle(lineWidth: 1.4, dash: isPending ? [2, 2] : []))
                    if selected && !isPending { Circle().fill(Mono.accent).padding(3) }
                }
                .frame(width: 12, height: 12)
                Text(r.name).font(.system(size: 12)).foregroundStyle(Mono.text).lineLimit(1).layoutPriority(2)
                if live {
                    Circle().fill(liveInk).frame(width: 6, height: 6)
                        .help("Answered your last turn")
                        .accessibilityLabel("answered last")
                }
                if let t = r.tier {
                    Text(t.rawValue).font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Mono.muted)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Mono.line))
                        .fixedSize().layoutPriority(1)
                }
                Spacer(minLength: 4)
                if !r.role.isEmpty { Text(r.role).font(.system(size: 10)).foregroundStyle(Mono.faint).lineLimit(1).layoutPriority(0) }
            }
            .padding(.horizontal, 6).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Mono.sel : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(r.help)
        .accessibilityLabel("\(r.name)\(r.tier.map { ", \($0.rawValue)" } ?? "")\(r.role.isEmpty ? "" : ", \(r.role)")")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var liveInk: Color { Mono.text }

    private func footer(_ list: [Row]) -> some View {
        let t = ModelProcess.voiceTalker()
        let k = ModelProcess.thinkerArgs()
        let gb = JunoModels.residentGB(talker: t, thinker: k.count >= 2 ? k[1] : "")
        let who = answered.flatMap { a in list.first { $0.id == a }?.name }
        return HStack(spacing: 4) {
            Text(pin == .auto || list.first(where: { $0.id == pin }) == nil ? (who.map { "Answering: \($0)" } ?? "Auto")
                 : "Pinned: \(list.first { $0.id == pin }?.name ?? "")")
                .lineLimit(1)
            Text("·").foregroundStyle(Mono.faint)
            Text(String(format: "%.1f GB", gb)).monospacedDigit().fixedSize()
                .help("Talker and thinker loaded, plus speech, voice and router (the thinker sleeps after 5 idle minutes)")
        }
        .font(.system(size: 10.5)).foregroundStyle(Mono.muted)
        .padding(.top, 6).padding(.horizontal, 2)
        .overlay(alignment: .top) { Rectangle().fill(Mono.line).frame(height: 1).padding(.top, 2) }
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
}
