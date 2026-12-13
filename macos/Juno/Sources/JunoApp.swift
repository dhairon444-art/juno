import AVFoundation
import AppKit
import Combine
import Carbon.HIToolbox
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let model = ModelProcess()
    let web = WebController()
    let prefs = Prefs()
    let ui = UIState()
    let settingsNav = SettingsNav()
    private var window: NSWindow!
    private var settingsWindow: NSWindow?
    private var assistantWindow: NSWindow?
    private var engineWindow: NSPanel?
    private var engineSubs: [AnyCancellable] = []
    var island: IslandController?
    private var liveSub: Any?
    private var statusItem: NSStatusItem?
    private var hotKeyRef: EventHotKeyRef?
    private var islandHotKeyRef: EventHotKeyRef?
    private var assistantHotKeyRef: EventHotKeyRef?
    private var keyMonitor: Any?
    private var signalSources: [DispatchSourceSignal] = []
    static var shared: AppDelegate!

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        if UserDefaults.standard.bool(forKey: "JunoIslandPreview") {
            // Isolated UI review: no engine, sync, tracking, windows or permission requests.
            web.loadDemo(UserDefaults.standard.string(forKey: "JunoDemo") ?? "speaking")
            island = IslandController(web: web, prefs: prefs, open: {})
            island?.demo = true
            island?.refresh()
            return
        }
        installSignalHandlers()
        NoticeStore.shared.start(web: web, model: model)   // v0.18: the Notifications panel listens from launch
        if let d = UserDefaults.standard.string(forKey: "JunoNoticesDemo") { NoticeStore.shared.loadDemo(d) }   // screenshots
        AppearanceMode.apply()
        IconArt.applyDockIcon()
        ScreenLook.startTracking()
        web.onSessionEnded = { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self?.model.noteSessionsChanged() }
        }
        AppActions.openSettings = { [weak self] tab in self?.showSettings(tab) }
        AppActions.showOnboarding = { [weak self] in self?.ui.showOnboarding = true; self?.showMain() }
        AppActions.showMarketplace = { [weak self] in self?.showSettings(.voice) }   // Voices live in Settings > Voice
        AppActions.showTalk = { [weak self] in self?.showTalk() }
        AppActions.showAssistant = { [weak self] in self?.showAssistant(start: true) }
        web.onAssistantMode = { [weak self] in self?.showAssistant(start: true) }
        web.onCheckin = { kind, time in AssistantStore.shared.setCheckin(kind, time) }
        AssistantStore.shared.onCheckinDue = { [weak self] kind in
            TaskBook.shared.checkin(kind)   // v0.11: each check-in is a task in the list
            self?.showAssistant(start: false)
            AssistantStore.shared.briefShown = kind
            if kind == "wrapup" { self?.web.finaliseDay() }
            Task { await AssistantStore.shared.reload() }
        }
        AssistantStore.shared.startCheckins()
        AssistantStore.shared.startLiveSync()
        // Test hooks (launch arguments only).
        let ud = UserDefaults.standard
        if ud.bool(forKey: "JunoCloseTalk") {
            // Talk window closed (not just hidden): the Assistant must work on its own.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.window.close() }
        }
        if ud.bool(forKey: "JunoAssistant") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.showAssistant(start: false) }
        }
        // Test copies: switch light/dark mid-run (what macOS does at sunset under "Match the Mac"), or the theme.
        if let flip = ud.string(forKey: "JunoAppearanceFlip") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { NSApp.appearance = NSAppearance(named: flip == "dark" ? .darkAqua : .aqua) }
        }
        if let p = ud.string(forKey: "JunoPaletteFlip"), let to = JunoPalette(rawValue: p) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { JunoPalette.set(to) }
        }
        CloudStore.shared.selfTest()   // test copies only (-JunoCloudSelfTest; never the installed app)
        if let dir = ud.string(forKey: "JunoSnapDir") { startSnapshots(dir, every: max(2, ud.double(forKey: "JunoSnapEvery"))) }
        if let title = ud.string(forKey: "JunoSyncTest"), title.hasPrefix("JUNO TEST") {
            // Two-way sync check: wait for an item made in Reminders to arrive (change notification),
            // then rename and complete it from here. Only touches items titled "JUNO TEST...".
            Task { @MainActor in
                var log = ""
                func note(_ s: String) { log += "\(Date()) \(s)\n"; FileHandle.standardError.write(Data("SYNCTEST \(s)\n".utf8)) }
                let store = AssistantStore.shared
                var found: OpenTask?
                for _ in 0..<60 {
                    found = store.tasks.first { $0.title == title }
                    if found != nil { break }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                guard let t = found else { note("not seen: \(title)"); return }
                note("seen in Juno: \(t.title) [\(t.list)]")
                try? await Task.sleep(nanoseconds: 4_000_000_000)   // a snapshot of the Day panel
                await store.rename(t.id, to: title + " renamed")
                note("renamed from Juno: \(store.lastError ?? "ok")")
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await store.complete(t.id)
                note("completed from Juno: \(store.lastError ?? "ok")")
                let u = JunoPaths.logs.appendingPathComponent("test-sync.txt")
                try? log.write(to: u, atomically: true, encoding: .utf8)
            }
        }
        if ud.bool(forKey: "JunoCalendarSyncTest") {
            Task { await CalendarSyncTest.run() }
        }
        if ud.bool(forKey: "JunoCleanupTest") {
            Task {
                let r = await ToolRunner.shared.run(name: "assistant_cleanup_test", args: [:])
                let line = "\(Date()) \(r["summary"] ?? r["error"] ?? "")\n"
                let u = JunoPaths.logs.appendingPathComponent("test-cleanup.txt")
                try? line.write(to: u, atomically: true, encoding: .utf8)
            }
        }
        prefs.onUIPrefsChanged = { [weak self] in self?.applyQuickAccess() }

        let root = ZoomRoot { ContentView() }   // v0.10: ⌘+ / ⌘- / ⌘0 scale the whole window
            .junoThemed()
            .environmentObject(model).environmentObject(web).environmentObject(prefs).environmentObject(ui)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 720),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.title = "Juno"
        window.toolbarStyle = .unified
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none   // in light mode the rule cut through the top of the side panels
        window.contentView = NSHostingView(rootView: root)
        window.setFrameAutosaveName("JunoMain")
        if !window.setFrameUsingName("JunoMain") { window.center() }
        window.isReleasedWhenClosed = false
        if UserDefaults.standard.bool(forKey: "JunoBackgroundTest") {
            // Test copies screenshotted in the background: behind every other window, never active or key.
            window.orderBack(nil)
            AppearanceMode.apply()
        } else {
            window.makeKeyAndOrderFront(nil)
            AppearanceMode.apply()  // window colour for AMOLED, now that the window exists
            NSApp.activate(ignoringOtherApps: true)
        }

        installEngineHost()
        NotificationCenter.default.addObserver(self, selector: #selector(conversationWindowClosed(_:)),
                                               name: NSWindow.willCloseNotification, object: window)
        installKeyMonitor()
        applyQuickAccess()
        island = IslandController(web: web, prefs: prefs) { [weak self] in self?.showTalk() }
        ScreenWatch.shared.send = { [weak self] msg in self?.web.sendToEngine(msg) }
        // Always aware: the light screen context runs whenever a conversation is live; it stops with it.
        liveSub = web.$live.removeDuplicates().sink { live in
            Task { @MainActor in
                if live && ScreenWatch.mode == "always" { _ = ScreenWatch.shared.start() }
                if !live && ScreenWatch.shared.watching { _ = ScreenWatch.shared.stop() }
            }
        }
        if UserDefaults.standard.bool(forKey: "JunoIslandDemo") { island?.demo = true; island?.refresh() }
        installKeepReady()

        let args = UserDefaults.standard
        if args.string(forKey: "JunoDemo") == "loading" {
            model.demoLoading { [weak self] in self?.web.loadDemo("idle") }
        } else if let demo = args.string(forKey: "JunoDemo") {
            web.loadDemo(demo)
            model.showDemoReady()
        } else {
            model.start(voice: prefs.voice, persona: prefs.persona, brain: prefs.brain)
        }
        if let tab = args.string(forKey: "JunoSettings"), let t = SettingsTab(rawValue: tab) { showSettings(t) }
        if !args.bool(forKey: "junoOnboarded") || args.bool(forKey: "JunoShowOnboarding") {
            ui.showOnboarding = true
        }
    }

    /// The engine's own tiny window never closes, so "last window" is decided here: with no menu bar
    /// icon, Juno quits when both Talk and the Assistant window are closed (as before).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    @objc private func conversationWindowClosed(_ n: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.statusItem == nil, !IslandController.enabled,
                  UserDefaults.standard.object(forKey: "junoShowInDock") as? Bool ?? true else { return }
            if !self.window.isVisible && !(self.assistantWindow?.isVisible ?? false) && self.settingsWindow?.isVisible != true {
                NSApp.terminate(nil)
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMain()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Juno keeps running without its window (notch island, menu bar). Utilities that quit apps with
        // no open windows send a quit Apple Event; refuse those while the window is closed. Logout, restart
        // and shutdown, the Dock, Finder, Activity Monitor, scripts, ⌘Q and the menu bar Quit still quit.
        if let ev = NSAppleEventManager.shared().currentAppleEvent, !window.isVisible,
           let pid = ev.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value,
           pid != ProcessInfo.processInfo.processIdentifier,
           let sender = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
           !["com.apple.loginwindow", "com.apple.dock", "com.apple.finder", "com.apple.ActivityMonitor",
             "com.apple.systemuiserver", "com.apple.controlcenter"].contains(sender),
           statusItem != nil || IslandController.enabled {
            FileHandle.standardError.write(Data("Juno: ignored a quit request from \(sender) (no window open by design)\n".utf8))
            return .terminateCancel
        }
        // Close any sheet or open panel first so nothing can veto quitting.
        for w in NSApp.windows { if let sheet = w.attachedSheet { w.endSheet(sheet) } }
        if NSApp.modalWindow != nil { NSApp.abortModal() }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        web.webView.evaluateJavaScript("window.junoStop && window.junoStop()")
        model.stop()
    }

    // MARK: the engine host (independent of Talk and Assistant windows)

    /// The engine's web view (mic in, voice out) lives in a tiny, always-present, click-through window,
    /// so Talk and Assistant both work with any window closed, and WebKit never pauses it as hidden.
    /// Connecting to the engine when it starts and pushing settings also happen here, not in a window.
    private func installEngineHost() {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 2, height: 2), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.alphaValue = 0.02
        p.ignoresMouseEvents = true
        p.hasShadow = false
        p.level = .normal
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        p.isReleasedWhenClosed = false
        p.title = "Juno engine"
        p.contentView = NSHostingView(rootView: EngineHost(controller: web).frame(width: 2, height: 2))
        if let s = NSScreen.main?.frame { p.setFrameOrigin(NSPoint(x: s.minX, y: s.minY)) }
        p.orderFrontRegardless()
        engineWindow = p

        engineSubs.append(model.$state.removeDuplicates().sink { [weak self] s in
            guard let self else { return }
            switch s {
            case .ready(let port):
                EngineTasks.port = port
                var cfg = self.prefs.engineConfig
                cfg["chat"] = self.model.chatModel != nil
                self.web.load(port: port, config: cfg)
            default:
                self.web.unload()
            }
        })
        var lastKey = prefs.engineConfigKey
        engineSubs.append(prefs.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self else { return }
            let k = self.prefs.engineConfigKey
            if k != lastKey { lastKey = k; self.web.updateConfig(self.prefs.engineConfig) }
        })
        engineSubs.append(web.$engineReady.removeDuplicates().sink { [weak self] ready in
            guard let self, ready, self.pendingAssistantStart else { return }
            self.pendingAssistantStart = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { if !self.web.live { self.web.start() } }
        })
        engineSubs.append(prefs.$personality.removeDuplicates().dropFirst().sink { [weak self] _ in
            guard let self else { return }
            DispatchQueue.main.async { self.web.prime(persona: self.prefs.persona) }
        })
    }

    /// Talk or Assistant is on screen (either counts as in use).
    private var anyConversationWindowVisible: Bool {
        window.isVisible || (assistantWindow?.isVisible ?? false)
    }

    // MARK: keep ready in the background

    private var idleTimer: Timer?
    private var lastActive = Date()
    private var unloaded = false
    private var activitySub: AnyCancellable?

    /// Keep Juno ready: the engine stays loaded while the window is closed, until it has been idle for
    /// N hours (Settings > General). Off: closing the window unloads it. It comes back on open or hotkey.
    private func installKeepReady() {
        activitySub = web.$state.removeDuplicates().sink { [weak self] _ in self?.lastActive = Date() }
        idleTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkIdle() }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.prefs.keepReady, !self.web.live, self.statusItem != nil,
                      !(self.assistantWindow?.isVisible ?? false) else { return }
                self.unloadEngine(reason: "window closed")
            }
        }
    }

    private func checkIdle() {
        guard prefs.keepReady, !unloaded, !web.live, !anyConversationWindowVisible else { return }
        if Date().timeIntervalSince(lastActive) > prefs.idleUnloadHours * 3600 {
            unloadEngine(reason: "idle for \(Int(prefs.idleUnloadHours)) h")
        }
    }

    private func unloadEngine(reason: String) {
        guard !unloaded, UserDefaults.standard.string(forKey: "JunoDemo") == nil else { return }
        web.unload()
        model.stop()
        unloaded = true
        NSLog("Juno: engine unloaded (\(reason)) to free memory")
    }

    /// Reload after an unload (window opened, hotkey, menu).
    func wakeEngine() {
        lastActive = Date()
        guard unloaded else { return }
        unloaded = false
        model.start(voice: prefs.voice, persona: prefs.persona, brain: prefs.brain)
    }

    // MARK: windows

    func showMain() {
        wakeEngine()
        window.makeKeyAndOrderFront(nil)
        AppearanceMode.apply()  // window colour for AMOLED, now that the window exists
        NSApp.activate(ignoringOtherApps: true)
    }

    func showSettings(_ tab: SettingsTab) {
        settingsNav.tab = tab
        if settingsWindow == nil {
            let view = SettingsView().junoThemed()
                .environmentObject(settingsNav).environmentObject(prefs).environmentObject(model).environmentObject(web)
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Settings"
            w.toolbarStyle = .unified
            w.contentView = NSHostingView(rootView: view)
            w.isReleasedWhenClosed = false
            w.setFrameAutosaveName("JunoSettings")
            if !w.setFrameUsingName("JunoSettings") { w.center() }
            settingsWindow = w
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Assistant mode in its own window (gold orb, tasks, filing). start: begin an assistant conversation,
    /// ending a Talk conversation first if one is live.
    /// One assistant: the old Assistant window is now the Day panel of the main window.
    func showAssistant(start: Bool) {
        ui.tab = .day
        showMain()
        if model.chatModel != nil {
            web.stop()
            model.restart(voice: prefs.voice, persona: prefs.persona, brain: prefs.brain)
            if start { pendingAssistantStart = true }
            return
        }
        if start && !web.live { web.start() }
    }

    func legacyAssistantWindow(start: Bool) {
        wakeEngine()
        if assistantWindow == nil {
            let view = AssistantView().junoThemed()
                .environmentObject(model).environmentObject(web).environmentObject(prefs).environmentObject(ui)
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 720),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Assistant"
            w.toolbarStyle = .unified
            w.contentView = NSHostingView(rootView: view)
            w.isReleasedWhenClosed = false
            w.setFrameAutosaveName("JunoAssistant")
            if !w.setFrameUsingName("JunoAssistant") { w.center() }
            assistantWindow = w
            NotificationCenter.default.addObserver(self, selector: #selector(conversationWindowClosed(_:)),
                                                   name: NSWindow.willCloseNotification, object: w)
        }
        assistantWindow?.makeKeyAndOrderFront(nil)
        AppearanceMode.apply()
        NSApp.activate(ignoringOtherApps: true)
        if model.chatModel != nil {
            // Chat runs a text-only engine: the Assistant needs the voice one (Talk's tab follows).
            ui.tab = .talk
            web.stop()
            model.restart(voice: prefs.voice, persona: prefs.persona, brain: prefs.brain)
            if start { pendingAssistantStart = true }
            return
        }
        if start { web.switchMode("assistant") }
    }

    private var snapTimer: Timer?
    private var snapN = 0

    /// Test hook: save each visible Juno window as a PNG every few seconds (no screen recording needed).
    private func startSnapshots(_ dir: String, every: Double) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        snapTimer = Timer.scheduledTimer(withTimeInterval: every, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.snapN += 1
                for (i, w) in NSApp.windows.enumerated() where w.isVisible {
                    guard let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                    v.cacheDisplay(in: v.bounds, to: rep)
                    let name = (w.title.isEmpty ? "window\(i)" : w.title).replacingOccurrences(of: " ", with: "_")
                    try? rep.representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: dir).appendingPathComponent(String(format: "%03d-%@.png", self.snapN, name)))
                }
            }
        }
    }

    private var pendingAssistantStart = false

    @objc func openAssistant() { showAssistant(start: false) }

    @objc func openSettingsMenu() { showSettings(settingsNav.tab) }
    @objc func showTalk() { ui.tab = .talk; showMain() }
    @objc func showHistory() { ui.tab = .history; showMain() }
    @objc func showJournal() { ui.tab = .journal; showMain() }
    /// About Juno: the name, the version, and the credit to the upstream project.
    @objc func showAbout() {
        let credits = NSAttributedString(string: "A private voice assistant that runs on this Mac.\n"
            + "Built on personaplex-mlx (MIT licence).",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        NSApp.orderFrontStandardAboutPanel(options: [.applicationName: "Juno", .credits: credits])
        NSApp.activate(ignoringOtherApps: true)
    }
    @objc func showCalendar() { ui.tab = .calendar; showMain() }
    @objc func showDay() { ui.tab = .day; showMain() }
    @objc func toggleTalking() { ui.tab = .talk; showMain(); web.toggle() }
    @objc func togglePause() { web.orbAction() }
    @objc func doneTalking() { web.endTurn() }
    @objc func interruptJuno() { web.interrupt() }
    @objc func confirmAction() { if web.confirm != nil { web.answer(true) } }
    @objc func cancelAction() { if web.confirm != nil { web.answer(false) } }
    @objc func showWelcome() { AppActions.showOnboarding() }
    @objc func toggleMicMute() { web.toggleMicMute() }
    @objc func toggleScreenWatch() {
        if ScreenWatch.shared.watching { _ = ScreenWatch.shared.stop() } else { _ = ScreenWatch.shared.start() }
    }
    @objc func toggleVoiceMute() { web.toggleVoiceMute() }
    @objc func zoomIn() { UIZoom.shared.zoomIn() }
    @objc func zoomOut() { UIZoom.shared.zoomOut() }
    @objc func zoomReset() { UIZoom.shared.reset() }
    /// v0.10: one action clears the running talk and starts fresh; the talk stays in History and the vault.
    @objc func startFresh() { ui.tab = .talk; showMain(); web.newConversation() }
    /// v0.15.1: ⌥⌘T shows and hides the left sidebar (it used to fold the right column, which now hides by itself).
    @objc func toggleSidebar() { showMain(); PanelLayout.shared.toggleLeft() }
    @objc func pickVoice(_ sender: NSMenuItem) { if let id = sender.representedObject as? String { prefs.voice = id } }

    // MARK: keyboard on the Talk screen: Space, Esc, Return

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, e.window === self.window, self.ui.tab == .talk, !self.ui.showOnboarding,
                  e.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return e }
            if e.window?.firstResponder is NSText { return e }  // typing in a text field
            switch Int(e.keyCode) {
            case kVK_Space:
                if self.web.confirm != nil { return e }
                self.web.primaryAction(); return nil
            case kVK_Escape:
                if self.web.confirm != nil { self.web.answer(false); return nil }
                if self.web.state == .speaking { self.web.interrupt(); return nil }
                if self.web.live { self.web.stop(); return nil }
                return e
            case kVK_Return:
                if self.web.confirm != nil { self.web.answer(true); return nil }
                return e
            default:
                return e
            }
        }
    }

    // MARK: global hotkey and menu bar icon

    func prefsChangedQuickAccess() { applyQuickAccess() }

    private func applyQuickAccess() {
        if prefs.globalHotkey { registerHotKey() } else { unregisterHotKey() }
        let dockHidden = !(UserDefaults.standard.object(forKey: "junoShowInDock") as? Bool ?? true)
        if prefs.menuBarIcon || dockHidden { installStatusItem() } else if let s = statusItem {
            NSStatusBar.system.removeStatusItem(s); statusItem = nil
        }
    }

    private func registerHotKey() {
        guard hotKeyRef == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let which = hk.id
            Task { @MainActor in
                switch which {
                case 2: AppDelegate.shared?.showAssistant(start: true)
                case 3: AppDelegate.shared?.island?.toggleOpen()
                default: AppDelegate.shared?.hotKeyPressed()
                }
            }
            return noErr
        }, 1, &spec, nil, nil)
        // Control-Option-A from anywhere: Assistant mode (Shift-Command-A stays an in-app shortcut, since
        // Finder uses it for Applications).
        RegisterEventHotKey(UInt32(kVK_ANSI_A), UInt32(controlKey | optionKey), EventHotKeyID(signature: OSType(0x4A554E31), id: 2),
                            GetApplicationEventTarget(), 0, &assistantHotKeyRef)
        // Control-Option-J: open or close Juno's notch panel (needed when another app holds the notch).
        RegisterEventHotKey(UInt32(kVK_ANSI_J), UInt32(controlKey | optionKey), EventHotKeyID(signature: OSType(0x4A554E31), id: 3),
                            GetApplicationEventTarget(), 0, &islandHotKeyRef)
        let id = EventHotKeyID(signature: OSType(0x4A554E31), id: 1)  // 'JUN1'
        RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey | optionKey), id, GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    private func unregisterHotKey() {
        if let r = hotKeyRef { UnregisterEventHotKey(r); hotKeyRef = nil }
        if let r = assistantHotKeyRef { UnregisterEventHotKey(r); assistantHotKeyRef = nil }
        if let r = islandHotKeyRef { UnregisterEventHotKey(r); islandHotKeyRef = nil }
    }

    /// ⌃⌥Space from anywhere: bring Juno forward and start talking, then pause and resume (like the orb).
    func hotKeyPressed() {
        wakeEngine()
        // With the Island on, talking can happen with the main window hidden.
        if !IslandController.enabled || !web.engineReady {
            ui.tab = .talk
            showMain()
        }
        web.orbAction()
    }

    private func installStatusItem() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = IconArt.menuBarGlyph()
        item.button?.image?.accessibilityDescription = AssistantName.current
        // Left click: the compact panel (Juno without the window). Right click: the menu.
        item.button?.target = self
        item.button?.action = #selector(statusClicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.toolTip = AssistantName.current
        statusMenu.delegate = self
        statusItem = item
    }

    private let statusMenu = NSMenu()
    private lazy var statusPopover: NSPopover = {
        let p = NSPopover()
        p.behavior = .transient
        p.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // The panel is drawn for the black notch (light ink, no background of its own): keep it dark and
        // opaque here too, or it shows as unreadable white-on-translucent over whatever is behind it.
        p.appearance = NSAppearance(named: .darkAqua)
        let root = JunoCompactPanel(openJuno: { [weak self] in self?.statusPopover.performClose(nil); self?.showTalk() })
            .environmentObject(web).environmentObject(prefs)
            .environment(\.colorScheme, .dark)
            .padding(.top, 10)
            .frame(width: 420)
            .background(Color.black)
        p.contentViewController = NSHostingController(rootView: root)
        return p
    }()

    @objc private func statusClicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp || NSApp.currentEvent?.modifierFlags.contains(.control) == true {
            statusItem?.menu = statusMenu
            sender.performClick(nil)
            statusItem?.menu = nil
        } else if statusPopover.isShown {
            statusPopover.performClose(nil)
        } else if IslandController.enabled && IslandController.notched, let island {
            // A notched Mac: the panel belongs at the notch. (The menu bar icon may also sit in the overflow
            // behind the notch, where a popover attached to it lands in the middle of a window.)
            wakeEngine()
            island.toggleOpen()
        } else {
            wakeEngine()
            statusPopover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusMenu else { return }
        menu.removeAllItems()
        if web.live {
            menu.addItem(withTitle: web.paused ? "Resume" : "Pause", action: #selector(togglePause), keyEquivalent: "").target = self
            menu.addItem(withTitle: "End Conversation", action: #selector(toggleTalking), keyEquivalent: "").target = self
        } else {
            menu.addItem(withTitle: "Start Talking", action: #selector(toggleTalking), keyEquivalent: "").target = self
        }
        let ws = menu.addItem(withTitle: ScreenWatch.shared.watching ? "Stop Watching Screen" : "Watch My Screen",
                              action: #selector(toggleScreenWatch), keyEquivalent: "")
        ws.target = self
        ws.isEnabled = web.live
        let mm = menu.addItem(withTitle: "Mute Microphone", action: #selector(toggleMicMute), keyEquivalent: "")
        mm.target = self; mm.state = web.micMuted ? .on : .off
        let mv = menu.addItem(withTitle: "Mute \(AssistantName.current)'s Voice", action: #selector(toggleVoiceMute), keyEquivalent: "")
        mv.target = self; mv.state = web.voiceMuted ? .on : .off
        menu.addItem(.separator())
        let vItem = NSMenuItem(title: "Voice", action: nil, keyEquivalent: "")
        let vMenu = NSMenu()
        for v in Voices.all {
            let it = NSMenuItem(title: "\(v.name) – \(v.note)", action: #selector(pickVoice(_:)), keyEquivalent: "")
            it.representedObject = v.id; it.target = self; it.state = prefs.voice == v.id ? .on : .off
            vMenu.addItem(it)
        }
        vItem.submenu = vMenu
        menu.addItem(vItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Open \(AssistantName.current)", action: #selector(showTalk), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Day", action: #selector(showDay), keyEquivalent: "").target = self
        menu.addItem(withTitle: "History", action: #selector(showHistory), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Juno Settings…", action: #selector(openSettingsMenu), keyEquivalent: "").target = self
        menu.addItem(.separator())
        // Asks first: it sits right under Settings and was easy to hit by accident (⌘Q in the app menu stays direct).
        menu.addItem(withTitle: "Quit \(AssistantName.current)…", action: #selector(confirmQuit), keyEquivalent: "").target = self
    }

    @objc func confirmQuit() {
        let a = NSAlert()
        a.messageText = "Quit \(AssistantName.current)?"
        a.informativeText = "The notch, the hotkeys and the check-ins stop until you open \(AssistantName.current) again."
        a.addButton(withTitle: "Quit")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn { NSApp.terminate(nil) }
    }

    // MARK: misc

    /// `kill <pid>` / logout: stop the child before exiting.
    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                NSApp.terminate(nil)
                // If something (a modal sheet or panel) holds up termination, don't hang: stop the
                // engine and exit anyway, and leave a note for diagnosis.
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    FileHandle.standardError.write(Data("Juno: terminate stalled (modal: \(NSApp.modalWindow?.title ?? "none"), windows: \(NSApp.windows.filter(\.isVisible).map { $0.title + ":" + String(describing: type(of: $0)) }))\n".utf8))
                    self?.model.stop()
                    exit(0)
                }
            }
            src.resume()
            signalSources.append(src)
        }
    }
}

@main
struct JunoMain {
    static func main() {
        // Before anything reads settings or files: Juno's settings and folders become Juno's (nothing deleted).
        DefaultsMigration.run()
        if CommandLine.arguments.contains("-JunoMigrateOnly") {
            let migrated = JunoPaths.migrate()
            // Test hook: run the data migration (under a test JUNO_HOME) and exit before any UI or permission prompt.
            print(migrated.joined(separator: "\n"))
            exit(0)
        }
        JunoPaths.migrateInBackground()
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        // Settings > Appearance > Show in the Dock (off: menu bar and notch only).
        app.setActivationPolicy((UserDefaults.standard.object(forKey: "junoShowInDock") as? Bool ?? true) ? .regular : .accessory)
        app.mainMenu = buildMenu(delegate)
        withExtendedLifetime(delegate) { app.run() }
    }

    @MainActor static func buildMenu(_ d: AppDelegate) -> NSMenu {
        let main = NSMenu()
        func item(_ title: String, _ action: Selector, _ key: String, _ mods: NSEvent.ModifierFlags = .command,
                  target: AnyObject? = nil) -> NSMenuItem {
            let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
            it.keyEquivalentModifierMask = mods
            it.target = target
            return it
        }
        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(item("About Juno", #selector(AppDelegate.showAbout), "", target: d))
        appMenu.addItem(item("Welcome to Juno…", #selector(AppDelegate.showWelcome), "", target: d))
        appMenu.addItem(.separator())
        appMenu.addItem(item("Settings…", #selector(AppDelegate.openSettingsMenu), ",", target: d))
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Juno", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Juno", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit

        let talkItem = NSMenuItem(); main.addItem(talkItem)
        let talk = NSMenu(title: "Conversation")
        talk.addItem(item("Start or End Conversation", #selector(AppDelegate.toggleTalking), "t", target: d))
        talk.addItem(item("Pause or Resume", #selector(AppDelegate.togglePause), "p", target: d))
        talk.addItem(item("Done Talking", #selector(AppDelegate.doneTalking), "d", target: d))
        talk.addItem(item("New Talk", #selector(AppDelegate.startFresh), "k", target: d))
        talk.addItem(item("Interrupt \(AssistantName.current)", #selector(AppDelegate.interruptJuno), ".", target: d))
        talk.addItem(.separator())
        talk.addItem(item("Mute Microphone", #selector(AppDelegate.toggleMicMute), "m", [.command, .shift], target: d))
        talk.addItem(item("Mute \(AssistantName.current)'s Voice", #selector(AppDelegate.toggleVoiceMute), "v", [.command, .shift], target: d))
        talk.addItem(.separator())
        talk.addItem(item("Confirm Action", #selector(AppDelegate.confirmAction), "\r", target: d))
        talk.addItem(item("Cancel Action", #selector(AppDelegate.cancelAction), "\u{8}", target: d))
        talkItem.submenu = talk

        let viewItem = NSMenuItem(); main.addItem(viewItem)
        let view = NSMenu(title: "View")
        view.addItem(item("Talk", #selector(AppDelegate.showTalk), "1", target: d))
        view.addItem(item("Day", #selector(AppDelegate.showDay), "2", target: d))
        view.addItem(item("Calendar", #selector(AppDelegate.showCalendar), "3", target: d))
        view.addItem(item("Journal", #selector(AppDelegate.showJournal), "4", target: d))
        view.addItem(item("History", #selector(AppDelegate.showHistory), "5", target: d))
        view.addItem(item("Day and Habits", #selector(AppDelegate.showDay), "a", [.command, .shift], target: d))
        view.addItem(.separator())
        view.addItem(item("Show Sidebar", #selector(AppDelegate.toggleSidebar), "t", [.command, .option], target: d))
        view.addItem(.separator())
        view.addItem(item("Actual Size", #selector(AppDelegate.zoomReset), "0", target: d))
        view.addItem(item("Zoom In", #selector(AppDelegate.zoomIn), "+", target: d))
        // ⌘= (no Shift) zooms in too, as in browsers; hidden, it still answers its key.
        let zoomInAlt = item("Zoom In", #selector(AppDelegate.zoomIn), "=", target: d)
        zoomInAlt.isHidden = true
        zoomInAlt.allowsKeyEquivalentWhenHidden = true
        view.addItem(zoomInAlt)
        view.addItem(item("Zoom Out", #selector(AppDelegate.zoomOut), "-", target: d))
        viewItem.submenu = view

        let winItem = NSMenuItem(); main.addItem(winItem)
        let win = NSMenu(title: "Window")
        win.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        winItem.submenu = win
        NSApp.windowsMenu = win
        return main
    }
}

extension AppDelegate: NSMenuItemValidation {
    /// Checkmarks for the toggles in the menus.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleMicMute): item.state = web.micMuted ? .on : .off
        case #selector(toggleVoiceMute): item.state = web.voiceMuted ? .on : .off
        case #selector(toggleSidebar): item.state = PanelLayout.shared.leftShown ? .on : .off
        case #selector(zoomIn): return UIZoom.shared.canZoomIn
        case #selector(zoomOut): return UIZoom.shared.canZoomOut
        case #selector(zoomReset): return UIZoom.shared.scale != 1
        case #selector(startFresh): return web.engineReady
        default: break
        }
        return true
    }
}
