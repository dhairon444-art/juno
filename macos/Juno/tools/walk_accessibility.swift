import AppKit
import ApplicationServices

// Accessibility regression check: reads every element of every window the way VoiceOver and
// automation clients do, then opens each sidebar area (and Settings tab) and reads again.
// A recursive accessibility label in SwiftUI crashes the app on the first read, so the check
// fails if the app stops responding or exits. Private text is never printed.
//
// Usage: xcrun swift tools/walk_accessibility.swift <pid> [passes] [--areas] [--skip id,id] [--confirm] [--verbose]
// Normally run through tools/ax_check.sh, which builds a separate test copy and drives every state.
//   --areas   press each sidebar button (by AXIdentifier, e.g. waveform, checklist) and walk after each
//   --skip    identifiers not to press (e.g. calendar on a build without Calendar permission)
// Exit status: 0 pass, 1 the app crashed or hung, 2 not trusted for Accessibility / bad arguments.
let args = CommandLine.arguments
guard args.count > 1, let pid = Int32(args[1]) else {
    FileHandle.standardError.write(Data("usage: walk_accessibility <pid> [passes] [--areas] [--skip a,b]\n".utf8)); exit(2)
}
guard AXIsProcessTrusted() else {
    FileHandle.standardError.write(Data("This terminal is not allowed to use Accessibility.\n".utf8)); exit(2)
}
let passes = args.count > 2 ? Int(args[2]) ?? 1 : 1
let pressAreas = args.contains("--areas")
let skip: Set<String> = {
    guard let i = args.firstIndex(of: "--skip"), i + 1 < args.count else { return [] }
    return Set(args[i + 1].split(separator: ",").map(String.init))
}()

let application = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(application, 3)
// --confirm: press Return on the focused element first (submits text typed into Juno's field from a
// background window), so the walk reads the transcript while the new turn arrives.
if args.contains("--confirm") {
    var focused: CFTypeRef?
    if AXUIElementCopyAttributeValue(application, "AXFocusedUIElement" as CFString, &focused) == .success, let f = focused {
        AXUIElementPerformAction(f as! AXUIElement, "AXConfirm" as CFString)
        Thread.sleep(forTimeInterval: 0.3)
    }
}
// What VoiceOver and automation tools switch on before reading: AppKit and SwiftUI build a fuller tree.
AXUIElementSetAttributeValue(application, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
AXUIElementSetAttributeValue(application, "AXManualAccessibility" as CFString, kCFBooleanTrue)
let attributes = ["AXRole", "AXAttributedDescription", "AXPlaceholderValue", "AXSelectedChildren", "AXSelectedTextRange", "AXSubrole", "AXRoleDescription", "AXTitle", "AXDescription", "AXValue",
                  "AXHelp", "AXIdentifier", "AXEnabled", "AXFocused", "AXSelected", "AXPosition", "AXSize"]
let childLists = ["AXChildren", "AXChildrenInNavigationOrder", "AXVisibleChildren", "AXContents"]
/// --verbose: print each element and attribute before reading it (roles and identifiers only, no text),
/// so a crash names the element that caused it.
let verbose = args.contains("--verbose")
var currentPath = ""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("FAIL \(message)\n".utf8)); exit(1)
}
func alive() -> Bool { kill(pid, 0) == 0 }
func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    if verbose { FileHandle.standardError.write(Data("READ \(currentPath) \(name)\n".utf8)) }
    var value: CFTypeRef?
    let result = AXUIElementCopyAttributeValue(element, name as CFString, &value)
    if result == .cannotComplete || result == .invalidUIElement && !alive() {
        fail(alive() ? "no answer reading \(name) (app hung)" : "app exited while reading \(name)")
    }
    return result == .success ? value : nil
}

var seen = Set<AXUIElement>()
var count = 0
func walk(_ element: AXUIElement, _ path: String, depth: Int = 0) {
    guard depth < 80, seen.insert(element).inserted else { return }
    count += 1
    if verbose {
        currentPath = path
        var role: CFTypeRef?, id: CFTypeRef?
        AXUIElementCopyAttributeValue(element, "AXRole" as CFString, &role)
        AXUIElementCopyAttributeValue(element, "AXIdentifier" as CFString, &id)
        currentPath = "\(path) \(role as? String ?? "?") \(id as? String ?? "")"
    }
    for name in attributes { _ = attribute(element, name) }
    var names: CFArray?
    if AXUIElementCopyAttributeNames(element, &names) == .success, let all = names as? [String] {
        // Every attribute the element advertises: clients differ in what they read, and SwiftUI
        // resolves labels lazily (titles, descriptions, linked elements, custom content).
        for name in all where !childLists.contains(name) && name != "AXParent" && name != "AXTopLevelUIElement" && name != "AXWindow" {
            _ = attribute(element, name)
        }
        var params: CFArray?
        if AXUIElementCopyParameterizedAttributeNames(element, &params) == .success, let ps = params as? [String], ps.contains("AXAttributedStringForRange") {
            var len: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, "AXNumberOfCharacters" as CFString, &len) == .success, let n = len as? Int, n > 0 {
                var range = CFRange(location: 0, length: min(n, 200))
                if let r = AXValueCreate(.cfRange, &range) {
                    var out: CFTypeRef?
                    _ = AXUIElementCopyParameterizedAttributeValue(element, "AXAttributedStringForRange" as CFString, r, &out)
                }
            }
        }
    }
    var children: [AXUIElement] = []
    for list in childLists { children += (attribute(element, list) as? [AXUIElement]) ?? [] }
    for (i, child) in children.enumerated() { walk(child, "\(path)/\(i)", depth: depth + 1) }
}

/// Hit-test a grid over the window, as VoiceOver's cursor and screen readers do, and read each hit
/// element and its parents: this reaches platform views that the children lists do not.
func sweep(_ window: AXUIElement) {
    var origin = CGPoint.zero, size = CGSize.zero
    if let p = attribute(window, "AXPosition") { AXValueGetValue(p as! AXValue, .cgPoint, &origin) }
    if let z = attribute(window, "AXSize") { AXValueGetValue(z as! AXValue, .cgSize, &size) }
    guard size.width > 4, size.height > 4 else { return }
    let step: CGFloat = 24
    var y = origin.y + 2
    while y < origin.y + size.height {
        var x = origin.x + 2
        while x < origin.x + size.width {
            var hit: AXUIElement?
            let r = AXUIElementCopyElementAtPosition(application, Float(x), Float(y), &hit)
            if r == .cannotComplete { fail(alive() ? "no answer hit-testing (app hung)" : "app exited while hit-testing") }
            var e = hit, hops = 0
            while let el = e, hops < 12, seen.insert(el).inserted || hops == 0 {
                count += 1
                for name in attributes { _ = attribute(el, name) }
                e = attribute(el, "AXParent").map { $0 as! AXUIElement }
                hops += 1
            }
            x += step
        }
        y += step
    }
}

func walkAll(_ label: String) {
    for pass in 0..<passes {
        seen.removeAll(); count = 0
        let windows = attribute(application, "AXWindows") as? [AXUIElement] ?? []
        for (i, window) in windows.enumerated() { walk(window, "window\(i)") }
        for window in windows { sweep(window) }
        // Application-level entry points clients start from: the focused element (after typing, the text
        // field's field editor), the focused and main windows.
        for name in ["AXFocusedUIElement", "AXFocusedWindow", "AXMainWindow"] {
            if let e = attribute(application, name) { walk(e as! AXUIElement, name) }
        }
        if let menu = attribute(application, "AXMenuBar") { walk(menu as! AXUIElement, "menubar") }
        if let extras = attribute(application, "AXExtrasMenuBar") { walk(extras as! AXUIElement, "extras") }
        Thread.sleep(forTimeInterval: 0.2)
        guard alive() else { fail("app exited during AX walk (\(label))") }
        let titles = windows.map { (attribute($0, "AXTitle") as? String).map { $0.isEmpty ? "untitled" : $0 } ?? "untitled" }
        print("PASS \(label) walk \(pass + 1): \(windows.count) windows [\(titles.joined(separator: ", "))], \(count) elements")
    }
}

let sectionNames = ["Talk", "Day", "Calendar", "Tasks", "Journal", "History", "How Juno works", "Connections"]

/// Sidebar buttons: AXButton or AXRadioButton with an SF Symbol identifier or a section name, found in any window.
func areaButtons() -> [(String, AXUIElement)] {
    var out: [(String, AXUIElement)] = []
    var visited = Set<AXUIElement>()
    func find(_ e: AXUIElement, _ depth: Int) {
        guard depth < 6, visited.insert(e).inserted else { return }
        let role = attribute(e, "AXRole") as? String ?? ""
        var id = attribute(e, "AXIdentifier") as? String ?? ""
        // The labelled sidebar (v0.8): match its rows by name.
        let label = (attribute(e, "AXDescription") as? String ?? "") + (attribute(e, "AXTitle") as? String ?? "")
        if let name = sectionNames.first(where: { label.hasPrefix($0) }) { id = name }
        if role == "AXButton", !id.isEmpty, !out.contains(where: { $0.0 == id }) { out.append((id, e)) }
        for c in (attribute(e, "AXChildren") as? [AXUIElement]) ?? [] { find(c, depth + 1) }
    }
    for w in attribute(application, "AXWindows") as? [AXUIElement] ?? [] { find(w, 0) }
    return out
}

walkAll("start")
if pressAreas {
    let sidebar = Set(sectionNames + ["waveform", "checklist", "calendar", "book.closed", "clock.arrow.circlepath", "gearshape",
                       "brain", "sparkles", "person.crop.circle", "square.grid.2x2"])
    for (id, _) in areaButtons() where sidebar.contains(id) && !skip.contains(id) {
        // Find it again: earlier presses rebuild the view tree.
        guard let button = areaButtons().first(where: { $0.0 == id })?.1 else { continue }
        AXUIElementPerformAction(button, kAXPressAction as CFString)
        Thread.sleep(forTimeInterval: 1.2)
        walkAll("area \(id)")
    }
}
print("OK accessibility walk finished; app still running")
