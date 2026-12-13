import AppKit
import Foundation
import Security
import SwiftUI

/// API keys live in the login Keychain only (never in defaults, files, logs or the repo).
enum Keychain {
    /// Only the installed app (/Applications, the owner's bundle ID) uses the real entries. Every other build (test
    /// copies, builds run from the build folder) keeps its own service and can never read or copy the real keys.
    static var isOwnerApp: Bool { JunoPaths.installed && Bundle.main.bundleIdentifier == "local.personaplex.juno" }
    static var service: String {
        if isOwnerApp { return "com.juno.cloud" }
        let named = UserDefaults.standard.string(forKey: "JunoKeychainService") ?? ""
        return named.hasPrefix("com.juno.cloud.test") ? named : "com.juno.cloud.test." + (Bundle.main.bundleIdentifier ?? "build")
    }
    /// Keys saved before the rename: read (and copied to Juno's service) when Juno's entry is missing; kept until the owner
    /// removes them. The installed app only.
    static var legacyService: String? { isOwnerApp ? "com.air.cloud" : nil }   // legacy Air path - keep: keys saved before the rename

    static func get(_ account: String) -> String? {
        if let v = read(service, account) { return v }
        guard let legacy = legacyService, let v = read(legacy, account) else { return nil }
        if write(service, account, v) == errSecSuccess, read(service, account) == v {
            FileHandle.standardError.write(Data("Juno: copied the \(account) key to the Juno Keychain entry (the old entry is kept)\n".utf8))
        }
        return v
    }

    /// Writes Juno's entry and keeps the old one in step, so an older build still finds the same key. Returns the
    /// Keychain's status (errSecSuccess when saved); never logs the value.
    @discardableResult
    static func set(_ account: String, _ value: String) -> OSStatus {
        let st = write(service, account, value)
        if let legacy = legacyService, read(legacy, account) != nil { _ = write(legacy, account, value) }
        return st
    }

    /// The Keychain's own words for a status code (no key material).
    static func message(_ st: OSStatus) -> String { (SecCopyErrorMessageString(st, nil) as String?) ?? "error \(st)" }

    private static func read(_ svc: String, _ account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: svc,
                                kSecAttrAccount as String: account, kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// Updates the entry in place when it exists (delete-then-add failed silently when the entry belonged to another
    /// build: the delete was refused, the add said "already exists", and the old sheet still said "saved").
    private static func write(_ svc: String, _ account: String, _ value: String) -> OSStatus {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: svc,
                                   kSecAttrAccount as String: account]
        guard !value.isEmpty else {
            let st = SecItemDelete(base as CFDictionary)
            return st == errSecItemNotFound ? errSecSuccess : st
        }
        let st = SecItemUpdate(base as CFDictionary, [kSecValueData as String: Data(value.utf8)] as CFDictionary)
        guard st == errSecItemNotFound else { return st }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrLabel as String] = "Juno cloud key (\(account))"   // how it reads in Keychain Access
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil)
    }
}

enum CloudProvider: String, CaseIterable, Identifiable {
    case anthropic, google
    var id: String { rawValue }
    var name: String { self == .anthropic ? "Claude (Anthropic)" : "Gemini (Google)" }
    var short: String { self == .anthropic ? "Claude" : "Gemini" }
    var keyHelp: String { self == .anthropic ? "From console.anthropic.com, API keys" : "From aistudio.google.com, API keys" }

    var modelKey: String { "junoCloud.\(rawValue).model" }
}

struct CloudModelInfo: Identifiable, Hashable {
    let id: String
    let name: String
}

/// Cloud brains for the heavy-brain role. Local is the default; Juno asks before each cloud use.
@MainActor
final class CloudStore: ObservableObject {
    static let shared = CloudStore()

    @Published private(set) var hasKey: [CloudProvider: Bool] = [:]
    @Published private(set) var models: [CloudProvider: [CloudModelInfo]] = [:]
    @Published private(set) var status: [CloudProvider: String] = [:]
    @Published private(set) var testing: CloudProvider?
    /// v0.19.2: what the last check found, kept across launches (never the key).
    @Published private(set) var state: [CloudProvider: KeyState] = [:]
    /// When a key was last saved or removed: the engine reads keys when it starts, so a later change needs a restart.
    @Published private(set) var changedAt: Date?

    enum KeyState: String { case unchecked, connected, invalid, offline
        var label: String {
            switch self {
            case .unchecked: return "not checked yet"
            case .connected: return "connected"
            case .invalid: return "key invalid"
            case .offline: return "offline"
            }
        }
    }

    init() {
        for p in CloudProvider.allCases {
            hasKey[p] = Keychain.get(p.rawValue) != nil
            state[p] = KeyState(rawValue: UserDefaults.standard.string(forKey: Self.stateKey(p)) ?? "") ?? .unchecked
        }
    }

    /// Per Keychain service, so a test copy's checks never show as the owner's.
    private static func stateKey(_ p: CloudProvider) -> String {
        Keychain.isOwnerApp ? "junoCloud.\(p.rawValue).state" : "junoCloud.\(p.rawValue).state.\(Keychain.service)"
    }
    private func setState(_ p: CloudProvider, _ s: KeyState) {
        state[p] = s
        UserDefaults.standard.set(s.rawValue, forKey: Self.stateKey(p))
    }

    /// Saves (or, with an empty key, removes) a key, and says so when the Keychain refuses: it used to report "saved"
    /// whatever happened. Any key is accepted (Anthropic issues sk-ant-api and sk-ant-usr keys); only the provider's
    /// own refusal marks it invalid. Returns true when the Keychain now holds what was asked.
    @discardableResult
    func saveKey(_ p: CloudProvider, _ key: String) -> Bool {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let st = Keychain.set(p.rawValue, k)
        let stored = Keychain.get(p.rawValue)
        hasKey[p] = stored != nil
        models[p] = nil
        changedAt = Date()
        guard st == errSecSuccess, k.isEmpty ? stored == nil : stored == k else {
            status[p] = "The Keychain didn't save the key: \(Keychain.message(st)). Nothing was stored."
            return false
        }
        setState(p, .unchecked)
        status[p] = k.isEmpty ? "Key removed" : "Saved in the Keychain. Checking it…"
        NotificationCenter.default.post(name: Self.keysChanged, object: nil)
        return true
    }
    static let keysChanged = Notification.Name("junoCloudKeysChanged")

    func selectedModel(_ p: CloudProvider) -> String { UserDefaults.standard.string(forKey: p.modelKey) ?? "" }
    func select(_ p: CloudProvider, _ id: String) { UserDefaults.standard.set(id, forKey: p.modelKey); objectWillChange.send() }

    /// Lists the provider's models with the stored key: that is also the connection test.
    func test(_ p: CloudProvider) async {
        guard let key = Keychain.get(p.rawValue) else { status[p] = "No key"; setState(p, .unchecked); return }
        testing = p
        defer { testing = nil }
        var req: URLRequest
        switch p {
        case .anthropic:
            req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models?limit=100")!)
            req.setValue(key, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        case .google:
            req = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=200")!)
            req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        }
        req.timeoutInterval = 15
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200, let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                if code == 401 || code == 403 || (p == .google && code == 400) {   // Google says 400 for a bad key
                    setState(p, .invalid)
                    status[p] = "\(p.short) refused this key (\(code)). Check it at \(p == .anthropic ? "console.anthropic.com" : "aistudio.google.com") > API keys."
                } else {
                    setState(p, .offline)
                    status[p] = "Couldn't reach \(p.short) (\(code)). Try again later."
                }
                return
            }
            var list: [CloudModelInfo] = []
            if p == .anthropic {
                for m in obj["data"] as? [[String: Any]] ?? [] {
                    if let id = m["id"] as? String { list.append(CloudModelInfo(id: id, name: m["display_name"] as? String ?? id)) }
                }
            } else {
                for m in obj["models"] as? [[String: Any]] ?? [] {
                    let methods = m["supportedGenerationMethods"] as? [String] ?? []
                    guard methods.contains("generateContent"), let n = m["name"] as? String, n.contains("gemini") else { continue }
                    let id = n.replacingOccurrences(of: "models/", with: "")
                    list.append(CloudModelInfo(id: id, name: m["displayName"] as? String ?? id))
                }
            }
            models[p] = list
            setState(p, .connected)
            status[p] = "Connected: \(list.count) models"
            if selectedModel(p).isEmpty || !list.contains(where: { $0.id == selectedModel(p) }), let first = list.first {
                select(p, first.id)
            }
        } catch {
            setState(p, .offline)
            status[p] = "Offline or unreachable"
        }
    }

    /// Rough cost of one heavy answer (about 8k tokens in, 1k out), from published per-million prices.
    /// Only models whose price is known here get an estimate.
    static func estimate(_ id: String) -> String? {
        let prices: [String: (Double, Double)] = [
            "claude-opus-5-5": (4, 20), "claude-sonnet-5-5": (2, 10), "claude-haiku-5-5": (0.10, 0.50),
            "claude-fable-5-2": (8, 40), "claude-opus-5": (5, 25), "claude-sonnet-5": (2, 10),
        ]
        guard let p = prices[id] else { return nil }
        let usd = 8_000 * p.0 / 1e6 + 1_000 * p.1 / 1e6
        return String(format: "about US$%.3f per answer", usd)
    }
}

/// Privacy limits for cloud use (default: nothing personal leaves the Mac).
enum CloudPolicy {
    static var allowProfile: Bool { UserDefaults.standard.bool(forKey: "junoCloud.allowProfile") }
    static var allowScreens: Bool { UserDefaults.standard.bool(forKey: "junoCloud.allowScreens") }
}

struct CloudModelsSection: View {
    @ObservedObject var store = CloudStore.shared
    @EnvironmentObject var model: ModelProcess
    @EnvironmentObject var prefs: Prefs
    @EnvironmentObject var web: WebController
    @State private var drafts: [CloudProvider: String] = [:]
    @AppStorage("junoCloud.allowProfile") private var allowProfile = false
    @AppStorage("junoCloud.allowScreens") private var allowScreens = false

    /// Save the typed key, then check it (the save button or Return; never on its own: macOS AutoFill can fill the
    /// field with a saved password, which must not be stored without the owner's say-so).
    private func commit(_ p: CloudProvider) {
        guard let d = drafts[p], !d.isEmpty else { return }
        if store.saveKey(p, d) { drafts[p] = ""; Task { await store.test(p) } }
    }

    var body: some View {
        Section {
            ForEach(CloudProvider.allCases) { p in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(p.name).font(.callout.weight(.semibold))
                        Spacer()
                        Label(store.hasKey[p] == true ? "Key set · \(store.state[p]?.label ?? "")" : "No key",
                              systemImage: store.hasKey[p] == true ? "key.fill" : "key")
                            .font(.caption).foregroundStyle(store.hasKey[p] != true ? Mono.muted : CloudStore.color(store.state[p]))
                    }
                    HStack {
                        KeyField(placeholder: store.hasKey[p] == true ? "Replace key" : "API key", text: Binding(
                            get: { drafts[p] ?? "" }, set: { drafts[p] = $0 }), onSubmit: { commit(p) })
                            .frame(height: 22)
                        Button { commit(p) } label: { Image(systemName: "tray.and.arrow.down") }
                            .help("Save in the Keychain and check it").disabled((drafts[p] ?? "").isEmpty)
                        Button { Task { await store.test(p) } } label: {
                            if store.testing == p { ProgressView().controlSize(.small) } else { Image(systemName: "bolt.horizontal") }
                        }
                        .help("Test connection and fetch the model list").disabled(store.hasKey[p] != true)
                        if store.hasKey[p] == true {
                            Button { store.saveKey(p, "") } label: { Image(systemName: "trash") }.help("Remove the key")
                        }
                    }
                    if !(drafts[p] ?? "").isEmpty {
                        Text("Not saved yet: press Return or the save button to keep this key.").font(.caption).foregroundStyle(Mono.warn)
                    }
                    if let list = store.models[p], !list.isEmpty {
                        Picker("Model", selection: Binding(get: { store.selectedModel(p) }, set: { store.select(p, $0) })) {
                            ForEach(list) { Text($0.name).tag($0.id) }
                        }
                        if let e = CloudStore.estimate(store.selectedModel(p)) {
                            Text(e).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text(store.status[p] ?? p.keyHelp).font(.caption)
                        .foregroundStyle(store.status[p] != nil && store.state[p] == .invalid ? Mono.danger : Mono.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
            }
            // The engine reads the keys when it starts.
            if let c = store.changedAt, c > model.startedAt {
                HStack {
                    Text(web.live ? "\(AssistantName.current) uses the new key after this conversation, from the next start."
                                  : "\(AssistantName.current) uses the new key from its next start.")
                        .font(.caption).foregroundStyle(Mono.muted)
                    Spacer()
                    Button("Restart \(AssistantName.current) now") { model.restart(voice: prefs.voice, persona: prefs.persona, brain: prefs.brain) }
                        .disabled(web.live)
                }
            }
        } header: { Text("Cloud models") } footer: {
            Text("Local is always the default. A cloud model can be the heavy brain; \(AssistantName.current) asks before each use (\"Use Claude for this?\"), marks replies that used it, and falls back to local when offline. Keys stay in the Keychain.")
        }
        Section {
            Toggle("Allow sending my profile (Profile.md)", isOn: $allowProfile)
            Toggle("Allow sending screenshots and images", isOn: $allowScreens)
        } header: { Text("What may leave the Mac") } footer: {
            Text("Off by default: only the question and the conversation so far are sent.")
        }
    }
}

extension CloudStore {
    /// The theme's status colour for a key state.
    static func color(_ s: KeyState?) -> Color {
        switch s ?? .unchecked {
        case .connected: return Mono.ok
        case .invalid: return Mono.danger
        case .offline: return Mono.warn
        case .unchecked: return Mono.muted
        }
    }

    /// Test copies only (never the installed app): -JunoCloudSelfTest "anthropic:<dummy>" saves a dummy key under the
    /// copy's own test service, checks it and writes what happened (never the key) to Logs/test-cloud.txt.
    func selfTest() {
        let d = UserDefaults.standard
        guard !Keychain.isOwnerApp, let spec = d.string(forKey: "JunoCloudSelfTest"),
              let colon = spec.firstIndex(of: ":"), let p = CloudProvider(rawValue: String(spec[..<colon])) else { return }
        let key = String(spec[spec.index(after: colon)...])
        Task { @MainActor in
            var log = "service=\(Keychain.service)\n"
            let saved = saveKey(p, key)
            log += "save: \(saved) hasKey=\(hasKey[p] == true) status=\(status[p] ?? "")\n"
            if saved {
                log += "engine at next start: analyst=\(ModelProcess.analystArgs().joined(separator: " ")) keyPresent=\(Keychain.get(p.rawValue) != nil)\n"
                await test(p)
                log += "test: state=\(state[p]?.rawValue ?? "") status=\(status[p] ?? "")\n"
            }
            try? log.write(to: JunoPaths.logs.appendingPathComponent("test-cloud.txt"), atomically: true, encoding: .utf8)
        }
    }
}

/// v0.19.2: the key field. A secure AppKit field with password AutoFill turned off (no content type, no completion,
/// never first responder on its own), so a password saved in Passwords never fills it by itself.
struct KeyField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    var onSubmit: () -> Void

    final class Field: NSSecureTextField {
        /// Takes focus only from a click, not when the sheet opens (focus is what invites AutoFill).
        var clicked = false
        override var acceptsFirstResponder: Bool { clicked }
        override func mouseDown(with event: NSEvent) { clicked = true; window?.makeFirstResponder(self); super.mouseDown(with: event) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let f = Field()
        f.placeholderString = placeholder
        f.contentType = nil
        f.isAutomaticTextCompletionEnabled = false
        f.bezelStyle = .roundedBezel
        f.delegate = context.coordinator
        f.target = context.coordinator
        f.action = #selector(Coordinator.submit)
        return f
    }

    func updateNSView(_ f: Field, context: Context) {
        context.coordinator.parent = self
        f.placeholderString = placeholder
        if f.stringValue != text { f.stringValue = text }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: KeyField
        init(_ p: KeyField) { parent = p }
        func controlTextDidChange(_ n: Notification) {
            if let f = n.object as? NSTextField { parent.text = f.stringValue }
        }
        @objc func submit() { parent.onSubmit() }
    }
}
