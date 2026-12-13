import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// One of Juno's replies rendered with the bundled offline renderer (ui/vendor/reply.html): Markdown with
/// tables, checklists, callouts, code, maths, Mermaid, charts and cards. Height follows the content; links
/// open in the default browser; diagrams, charts and tables can be enlarged and saved (PNG / CSV).
struct ReplyView: View {
    let markdown: String
    var final = true
    /// v0.13: links with the juno: scheme (History's transcript times) go here instead of the browser.
    var onLink: ((String) -> Void)? = nil
    @State private var height: CGFloat = 24

    var body: some View {
        ReplyWebView(markdown: markdown, final: final, height: $height, onLink: onLink)
            .frame(height: height)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A reply's text plus its on-screen blocks, as one Markdown document.
    static func document(_ text: String, _ blocks: [DisplayBlock]) -> String {
        ([text] + blocks.map { b in
            switch b.kind {
            case "table", "markdown", "links": return b.body
            case "code": return "```\n\(b.body)\n```"
            default: return "```\(b.kind)\n\(b.body)\n```"
            }
        }).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n\n")
    }
}

struct ReplyWebView: NSViewRepresentable {
    let markdown: String
    let final: Bool
    @Binding var height: CGFloat
    var onLink: ((String) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(height: $height) }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(WeakHandler(context.coordinator), name: "juno")
        let v = NoScrollWebView(frame: .zero, configuration: cfg)
        v.setValue(false, forKey: "drawsBackground")
        JunoPalette.attach(v)   // v0.15: the theme's colours and type
        v.keepPaintingInBackgroundTest()
        v.navigationDelegate = context.coordinator
        context.coordinator.view = v
        context.coordinator.onLink = onLink
        if let page = Bundle.main.url(forResource: "reply", withExtension: "html", subdirectory: "ui/vendor") {
            v.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())   // local files only
        }
        context.coordinator.set(markdown, final)
        return v
    }

    func updateNSView(_ v: WKWebView, context: Context) {
        context.coordinator.onLink = onLink
        context.coordinator.set(markdown, final)
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        @Binding var height: CGFloat
        weak var view: WKWebView?
        var onLink: ((String) -> Void)?
        private var ready = false
        private var shown: (String, Bool)?
        private var want: (String, Bool) = ("", true)

        init(height: Binding<CGFloat>) { _height = height }

        func set(_ md: String, _ final: Bool) {
            want = (md, final)
            push()
        }

        private func push() {
            guard ready, let v = view, shown?.0 != want.0 || shown?.1 != want.1 else { return }
            shown = want
            let arg = String(data: try! JSONSerialization.data(withJSONObject: [want.0], options: []), encoding: .utf8)!
            v.evaluateJavaScript("junoRender(\(arg)[0], \(want.1 ? "true" : "false"))")
        }

        func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let m = message.body as? [String: Any], let type = m["type"] as? String else { return }
            switch type {
            case "ready":
                ready = true; push()
            case "height":
                if let h = m["h"] as? Double, abs(CGFloat(h) - height) > 1 {
                    DispatchQueue.main.async { self.height = max(20, CGFloat(h)) }
                }
            case "open":
                if let s = m["url"] as? String, s.hasPrefix("juno:"), let onLink {
                    DispatchQueue.main.async { onLink(String(s.dropFirst(5))) }
                } else if let s = m["url"] as? String, let u = URL(string: s), ["http", "https", "mailto"].contains(u.scheme ?? "") {
                    NSWorkspace.shared.open(u)
                }
            case "copy":
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString((m["text"] as? String) ?? "", forType: .string)
            case "save":
                save(m)
            case "enlarge":
                ReplyEnlarge.show(kind: (m["kind"] as? String) ?? "", png: m["png"] as? String, tableHTML: m["html"] as? String)
            default:
                break
            }
        }

        private func save(_ m: [String: Any]) {
            let p = NSSavePanel()
            p.nameFieldStringValue = (m["name"] as? String) ?? "export"
            let isPNG = (m["kind"] as? String) == "png"
            p.allowedContentTypes = [isPNG ? .png : .commaSeparatedText]
            guard p.runModal() == .OK, let url = p.url else { return }
            if isPNG, let s = m["data"] as? String, let comma = s.firstIndex(of: ","),
               let d = Data(base64Encoded: String(s[s.index(after: comma)...])) {
                try? d.write(to: url)
            } else if let t = m["text"] as? String {
                try? t.write(to: url, atomically: true, encoding: .utf8)
            }
        }

        // Links inside the page never navigate the page itself.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.request.url?.isFileURL == true ? .allow : .cancel)
        }
    }
}

/// The reply scrolls with its conversation, not inside itself.
extension WKWebView {
    /// Test copies screenshotted behind other windows (-JunoBackgroundTest): WebKit stops painting an occluded
    /// window, so replies and maps came out blank. Only in that mode; the app itself is unchanged.
    func keepPaintingInBackgroundTest() {
        guard UserDefaults.standard.bool(forKey: "JunoBackgroundTest"),
              responds(to: Selector(("_setWindowOcclusionDetectionEnabled:"))) else { return }
        setValue(false, forKey: "windowOcclusionDetectionEnabled")
    }
}

final class NoScrollWebView: WKWebView {
    override func scrollWheel(with event: NSEvent) { nextResponder?.scrollWheel(with: event) }
}

/// A diagram, chart or table opened larger in its own window.
enum ReplyEnlarge {
    @MainActor private static var windows: [NSWindow] = []

    @MainActor static func show(kind: String, png: String?, tableHTML: String?) {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 680),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = kind == "table" ? "Table" : (kind == "chart" ? "Chart" : "Diagram")
        w.isReleasedWhenClosed = false
        w.backgroundColor = Mono.nsWindowBackground   // the theme, in light or dark like every other window
        if let png, let comma = png.firstIndex(of: ","), let d = Data(base64Encoded: String(png[png.index(after: comma)...])),
           let img = NSImage(data: d) {
            let iv = NSImageView(image: img)
            iv.imageScaling = .scaleProportionallyUpOrDown
            w.contentView = iv
        } else if let html = tableHTML {
            let md = "<div>" + html + "</div>"
            w.contentView = NSHostingView(rootView: ScrollView { ReplyView(markdown: md).padding(16) }.junoThemed())
        }
        w.center()
        w.makeKeyAndOrderFront(nil)
        windows.append(w)
    }
}
