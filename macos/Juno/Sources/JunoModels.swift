import Foundation
import SwiftUI

/// Juno's brains by role. The talker is the voice everyone hears (chat and simple actions); the thinker
/// sits behind it for deep answers, research and multi-step plans; the heavy brain loads only on demand.
/// The router is fixed (bge-small on the CPU, the talker breaks ties), so it is shown as info, not a choice.
enum ModelRole: String, CaseIterable, Identifiable {
    case talker, thinker, heavy
    var id: String { rawValue }
    var title: String {
        switch self {
        case .talker: return "Talker"
        case .thinker: return "Thinker"
        case .heavy: return "Heavy brain"
        }
    }
    var footer: String {
        switch self {
        case .talker: return "The voice you hear: conversation and simple actions, fast."
        case .thinker: return "Deep answers, research and multi-step plans. It works behind the talker and speaks in the same voice."
        case .heavy: return "Claude or Gemini in the cloud, used only for big tasks and only after \(AssistantName.current) asks."
        }
    }
    var key: String { "junoModel." + rawValue }
}

struct JunoModel: Identifiable, Hashable {
    let id: String          // Hugging Face repo
    let name: String
    let diskGB: Double      // weights
    let ramGB: Double       // loaded, with its working cache
    let roles: Set<ModelRole>
    let note: String

    var installed: Bool { JunoModels.isInstalled(id) }
}

enum JunoModels {
    /// Measured on this Mac (M4, 24 GB) where noted in the release notes; RAM includes a working KV cache.
    static let all: [JunoModel] = [
        JunoModel(id: "mlx-community/gemma-4-e4b-it-4bit", name: "Gemma 4 E4B", diskGB: 4.8, ramGB: 5.6,
                  roles: [.talker], note: "Conversational and quick"),
        JunoModel(id: "mlx-community/Qwen3-4B-Instruct-2507-4bit", name: "Qwen3 4B", diskGB: 2.1, ramGB: 2.9,
                  roles: [.talker], note: "Lightest; fastest first word"),
        JunoModel(id: "mlx-community/Qwen3-8B-4bit", name: "Qwen3 8B", diskGB: 4.3, ramGB: 4.9,
                  roles: [.thinker, .talker], note: "Reliable tools; can reason first"),
        JunoModel(id: "mlx-community/Qwen3.5-9B-4bit", name: "Qwen3.5 9B", diskGB: 5.5, ramGB: 5.3,
                  roles: [.thinker], note: "Stronger answers; also sees images"),
    ]
    static let defaults: [ModelRole: String] = [
        .talker: "mlx-community/gemma-4-e4b-it-4bit",
        .thinker: "mlx-community/Qwen3.5-9B-4bit",
        .heavy: "",
    ]
    /// Speech recognition, the voice and the router, plus macOS headroom are counted separately.
    static let pipelineGB = 2.2
    static let budgetGB = 24.0
    /// Keep this much for macOS and the owner's other apps.
    static let headroomGB = 6.0

    static func model(_ id: String) -> JunoModel? { all.first { $0.id == id } }
    static func choices(for role: ModelRole) -> [JunoModel] { all.filter { $0.roles.contains(role) && $0.installed } }

    static func isInstalled(_ repo: String) -> Bool {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub/models--" + repo.replacingOccurrences(of: "/", with: "--") + "/snapshots")
        let snaps = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return !snaps.isEmpty
    }

    struct Preset: Identifiable {
        let id: String
        let name: String
        let talker: String
        let thinker: String
        let heavy: String
        let note: String
    }
    static let presets: [Preset] = [
        Preset(id: "light", name: "Light", talker: "mlx-community/Qwen3-4B-Instruct-2507-4bit",
               thinker: "mlx-community/Qwen3-8B-4bit", heavy: "", note: "Qwen3 4B + Qwen3 8B"),
        Preset(id: "balanced", name: "Balanced", talker: "mlx-community/gemma-4-e4b-it-4bit",
               thinker: "mlx-community/Qwen3-8B-4bit", heavy: "", note: "Gemma 4 E4B + Qwen3 8B"),
        Preset(id: "best", name: "Best", talker: "mlx-community/gemma-4-e4b-it-4bit",
               thinker: "mlx-community/Qwen3.5-9B-4bit", heavy: "",
               note: "Gemma 4 E4B + Qwen3.5 9B; add Claude or Gemini as the heavy brain"),
    ]

    /// The short label on the Talk screen's brain chip: "E4B + 8B".
    static func short(_ id: String) -> String {
        guard let m = model(id) else { return id.split(separator: "/").last.map(String.init) ?? id }
        return m.name.split(separator: " ").last.map(String.init) ?? m.name
    }

    static func chipText() -> String {
        let t = ModelProcess.voiceTalker()
        let k = ModelProcess.thinkerArgs()
        return k.count >= 2 ? "\(short(t)) + \(short(k[1]))" : short(t)
    }

    static func chipHelp() -> String {
        let t = ModelProcess.voiceTalker()
        let k = ModelProcess.thinkerArgs()
        return "talker \(model(t)?.name ?? t)" + (k.count >= 2 ? ", thinker \(model(k[1])?.name ?? k[1])" : ", no thinker")
    }

    /// Memory for the always-loaded part (talker + thinker + pipeline). The heavy brain is checked when it loads.
    static func residentGB(talker: String, thinker: String) -> Double {
        (model(talker)?.ramGB ?? 0) + (thinker.isEmpty || thinker == talker ? 0 : (model(thinker)?.ramGB ?? 0)) + pipelineGB
    }
}

extension Prefs {
    func model(for role: ModelRole) -> String {
        UserDefaults.standard.string(forKey: role.key) ?? JunoModels.defaults[role] ?? ""
    }
}

// MARK: - v0.15 Model panel: capacity labels and the pinned brain

/// How big a brain is, by parameter count (not a speed or quality score). Shown on the Model panel's rows.
enum ModelTier: String {
    case light = "Light", medium = "Medium", high = "High", ultra = "Ultra"
    var help: String {
        switch self {
        case .light: return "About 4B active parameters or fewer"
        case .medium: return "About 8 to 9B parameters"
        case .high: return "A local model of 14B parameters or more"
        case .ultra: return "A cloud model"
        }
    }
}

extension JunoModels {
    /// Light: ~4B active or fewer; Medium: 8-9B; High: local 14B+ (mixture-of-experts included); Ultra: cloud.
    static func tier(_ id: String) -> ModelTier {
        if id.hasPrefix("cloud:") { return .ultra }
        let s = id.lowercased()
        // The first "<n>b" in the repo name: Gemma "e4b" is 4B effective, "30b-a3b" counts its total size.
        if let r = s.range(of: #"\d+(\.\d+)?b"#, options: .regularExpression), let n = Double(s[r].dropLast()) {
            return n <= 4.5 ? .light : (n < 14 ? .medium : .high)
        }
        return .medium
    }
}

/// Who answers: Auto (the router decides each turn, as before) or one brain from the Brain map, pinned until Auto is
/// picked again. Roles themselves are only set in Settings › Brain map. A pin reaches the running engine as a
/// {"type":"route"} message and takes effect from the next turn; the reply in progress is never switched.
enum RoutePin: String, CaseIterable {
    case auto, talker, thinker, heavy
    static let key = "junoRoutePin"

    /// The cloud pin lasts only while Juno runs (every turn would leave the Mac); local pins are kept.
    nonisolated(unsafe) static var heavyThisRun = false

    static var chosen: RoutePin {
        if heavyThisRun { return .heavy }
        let p = RoutePin(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .auto
        return p == .heavy ? .auto : p
    }

    static func choose(_ p: RoutePin) {
        heavyThisRun = p == .heavy
        UserDefaults.standard.set(p == .heavy ? RoutePin.auto.rawValue : p.rawValue, forKey: key)
    }

    /// The pin that can actually apply with the current Brain map (a pinned role that is gone falls back to Auto).
    static func effective() -> RoutePin {
        switch chosen {
        case .thinker: return ModelProcess.thinkerArgs().isEmpty ? .auto : .thinker
        case .heavy: return ModelProcess.heavyArgs().isEmpty ? .auto : .heavy
        case let p: return p
        }
    }

    static func launchValue() -> String { effective().rawValue }
}

// MARK: - v0.16 per-model memory (real figures, not the planning table)

extension JunoModels {
    private static func memKey(_ repo: String) -> String { "junoModelGB." + repo }

    /// The engine's measurement of a model's weight memory when it last loaded it.
    static func measuredGB(_ repo: String) -> Double? {
        let v = UserDefaults.standard.double(forKey: memKey(repo))
        return v > 0 ? v : nil
    }
    static func setMeasuredGB(_ repo: String, _ gb: Double) { UserDefaults.standard.set(gb, forKey: memKey(repo)) }

    nonisolated(unsafe) private static var diskCache: [String: Double] = [:]
    /// The size of the model's weight files on disk (what loading them takes), until the engine has measured it.
    static func diskGB(_ repo: String) -> Double? {
        if let v = diskCache[repo] { return v > 0 ? v : nil }
        let snaps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub/models--" + repo.replacingOccurrences(of: "/", with: "--") + "/snapshots")
        var total = 0.0
        if let dirs = try? FileManager.default.contentsOfDirectory(at: snaps, includingPropertiesForKeys: nil), let snap = dirs.first {
            for f in (try? FileManager.default.contentsOfDirectory(at: snap, includingPropertiesForKeys: nil)) ?? []
            where f.pathExtension == "safetensors" {
                let real = f.resolvingSymlinksInPath()
                total += Double((try? FileManager.default.attributesOfItem(atPath: real.path)[.size] as? Int) ?? 0)
            }
        }
        diskCache[repo] = total / 1e9
        return total > 0 ? total / 1e9 : nil
    }

    /// This model's real memory figure: measured by the engine, else its weights on disk. Nil for cloud models.
    static func realGB(_ repo: String) -> (gb: Double, measured: Bool)? {
        if let m = measuredGB(repo) { return (m, true) }
        if let d = diskGB(repo) { return (d, false) }
        return nil
    }
}
