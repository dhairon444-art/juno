import SwiftUI

/// Settings › Appearance › Theme (v0.16): the three themes as cards, each showing its dark and light halves.
/// Choosing one applies it at once to every open window; nothing else changes.
struct ThemePicker: View {
    @AppStorage(JunoPalette.key) private var paletteID = JunoPalette.mono.rawValue

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 128), spacing: 10)], spacing: 10) {
            ForEach(JunoPalette.allCases) { p in
                Button { JunoPalette.set(p); paletteID = p.rawValue } label: { ThemeCardView(palette: p, selected: JunoPalette.saved(paletteID) == p) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(p.name) theme")
                    .accessibilityAddTraits(JunoPalette.saved(paletteID) == p ? .isSelected : [])
            }
        }
        .padding(.vertical, 4)
    }
}

struct ThemeCardView: View {
    let palette: JunoPalette
    let selected: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                ThemeSwatch(palette: palette, dark: true)
                ThemeSwatch(palette: palette, dark: false)
            }
            Text(palette.name).font(.system(size: 12.5, weight: .semibold))
            Text(palette.blurb).font(.system(size: 10.5)).foregroundStyle(Mono.muted).lineLimit(1)
        }
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 11).fill(selected ? Mono.sel : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(selected ? Mono.text : Mono.line, lineWidth: selected ? 1.5 : 1))
        .contentShape(RoundedRectangle(cornerRadius: 11))
    }
}

/// A small fixed-colour picture of one mode of a theme: background, the voice line, two text rows and a control.
struct ThemeSwatch: View {
    let palette: JunoPalette
    let dark: Bool
    var body: some View {
        let t = palette.tokens(dark: dark)
        let c = { (h: UInt32) in Color(nsColor: JunoPalette.nsColor(h)) }
        VStack(alignment: .leading, spacing: 4) {
            Canvas { ctx, s in
                var p = Path()
                for i in 0...40 {
                    let x = Double(i) / 40, env = pow(sin(.pi * x), 1.6)
                    let pt = CGPoint(x: x * s.width, y: s.height / 2 - env * sin(x * 16) * s.height * 0.4)
                    if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                }
                ctx.stroke(p, with: .color(c(palette.voiceInk(.speaking, dark: dark))),
                           style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
            }
            .frame(height: 14)
            RoundedRectangle(cornerRadius: 2).fill(c(t.line)).frame(height: 4)
            RoundedRectangle(cornerRadius: 2).fill(c(t.line)).frame(width: 34, height: 4)
            Spacer(minLength: 0)
            RoundedRectangle(cornerRadius: palette == .grid ? 1.5 : 4).fill(c(t.accent)).frame(width: 22, height: 7)
        }
        .padding(6)
        .frame(maxWidth: .infinity, minHeight: 58, maxHeight: 58, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(c(t.bg)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.gray.opacity(0.3)))
    }
}

import WebKit

/// Replies are drawn by ui/vendor/reply.html in a web view: the theme reaches them as CSS variables (every theme)
/// and its type (Atomic: typewriter; Grid: monospaced with a "juno>" prompt). Light or dark follows the app's one
/// Appearance setting through prefers-color-scheme; diagrams and charts re-draw when either changes.
extension JunoPalette {
    private final class Box { weak var view: WKWebView?; init(_ v: WKWebView) { view = v } }
    @MainActor private static var views: [Box] = []
    @MainActor private static var observing = false

    /// Call once when a reply web view is made (before its page loads).
    @MainActor static func attach(_ v: WKWebView) {
        v.configuration.userContentController.addUserScript(
            WKUserScript(source: "(function(){\(replyJS(current))})();", injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        views.removeAll { $0.view == nil }
        views.append(Box(v))
        observe()
    }


    @MainActor private static var maps: [Box] = []

    /// v0.16: the topic map (ui/vendor/topicmap.html) in the theme: its colour variables, the theme's type, square
    /// boxes (Grid) or dashed links (Atomic). Mermaid reads the variables once, so a theme change reloads the map
    /// (it asks the app for its source again when ready).
    @MainActor static func attachTopicMap(_ v: WKWebView) {
        v.configuration.userContentController.addUserScript(
            WKUserScript(source: "(function(){\(styleJS(mapCSS(current)))})();", injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        maps.removeAll { $0.view == nil }
        maps.append(Box(v))
        observe()
    }

    @MainActor private static func observe() {
        guard !observing else { return }
        observing = true
        NotificationCenter.default.addObserver(forName: changed, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                views.removeAll { $0.view == nil }
                for b in views { b.view?.evaluateJavaScript("(function(){\(replyJS(current))})();") }
                maps.removeAll { $0.view == nil }
                for b in maps {
                    guard let v = b.view else { continue }
                    v.configuration.userContentController.removeAllUserScripts()
                    v.configuration.userContentController.addUserScript(
                        WKUserScript(source: "(function(){\(styleJS(mapCSS(current)))})();", injectionTime: .atDocumentEnd, forMainFrameOnly: true))
                    v.reload()
                }
            }
        }
    }

    static func mapCSS(_ p: JunoPalette) -> String {
        guard p.styled else { return "" }
        func vars(_ dark: Bool) -> String {
            let t = p.tokens(dark: dark)
            return "--bg:\(css(t.bg));--surface:\(css(t.raised));--raised:\(css(t.raised));--line:\(css(t.frame));--text:\(css(t.text));"
                + "--muted:\(css(t.muted));--faint:\(css(t.frame));"
        }
        let type = p == .atomic ? "'American Typewriter','Courier New',serif" : "'SF Mono',ui-monospace,Menlo,monospace"
        return ":root:root{\(vars(true))}@media (prefers-color-scheme: light){:root:root{\(vars(false))}}"
            + "body,#m svg text,#m svg tspan{font-family:\(type) !important}"
            + (p == .grid ? "#m svg rect{rx:0 !important;ry:0 !important}" : "#m svg path.flowchart-link,#m svg .edge-pattern-solid{stroke-dasharray:4 3}")
            + "@media (prefers-color-scheme: dark){#m svg text{filter:drop-shadow(0 0 3px \(css(p.tokens(dark: true).trace)))}}"
    }

    static func styleJS(_ css: String) -> String {
        "var s=document.getElementById('junoPalette');if(!s){s=document.createElement('style');s.id='junoPalette';document.head.appendChild(s);}s.textContent=\(jsString(css));"
    }

    /// Sets (or clears) a <style id="junoPalette"> whose :root:root rules win over the page's own.
    /// Then asks the page to re-draw its diagrams and charts in the new colours (v0.19.2).
    static func replyJS(_ p: JunoPalette) -> String {
        "var s=document.getElementById('junoPalette');if(!s){s=document.createElement('style');s.id='junoPalette';document.head.appendChild(s);}s.textContent=\(jsString(replyCSS(p)));"
            + "if(window.junoRetheme)window.junoRetheme();"
    }

    static func replyCSS(_ p: JunoPalette) -> String {
        func vars(_ dark: Bool) -> String {
            let t = p.tokens(dark: dark)
            return "--text:\(css(t.text));--muted:\(css(t.muted));--faint:\(css(t.faint));--line:\(css(t.frame));--card:\(css(t.surface));"
                + "--accent:\(css(t.accent));--th-text:\(css(t.text));--th-bg:\(css(t.raised));--row-alt:\(css(t.surface));"
                + "--row-hover:\(css(t.hover));--quote:\(css(t.muted));--icode:\(css(t.raised));--btn-hover:\(css(t.hover));--kv-bg:\(css(t.surface));"
                + "--kv-line:\(css(t.line));--edge:\(css(t.muted));--link:\(css(p == .atomic ? t.trace : p == .grid ? t.accent : t.info));"
                + (dark && p.styled ? "--code:\(css(t.bg));" : "")
        }
        let colours = ":root:root{\(vars(true))}@media (prefers-color-scheme: light){:root:root{\(vars(false))}}"
        switch p {
        case .mono: return colours   // v0.19.2: greys too (the page's own colours had a violet accent)
        case .atomic:
            // A typewriter face for the reply, monospaced tables and code; phosphor glow in dark mode.
            return colours
                + "body{font-family:'American Typewriter','Courier New',serif !important;font-size:14px}"
                + "table,code,pre{font-family:'SF Mono',ui-monospace,Menlo,monospace}th{text-transform:uppercase;letter-spacing:.06em}"
                + "@media (prefers-color-scheme: dark){body{text-shadow:0 0 6px rgba(150,232,255,.35)}}"
        case .grid:
            // A terminal: monospaced, a "juno>" prompt before the reply, glow in dark mode.
            return colours
                + "body{font-family:'SF Mono',ui-monospace,Menlo,monospace !important;font-size:13px}"
                + "#r>:first-child::before{content:'juno> ';color:var(--accent)}td,th,code{font-variant-numeric:tabular-nums}"
                + "@media (prefers-color-scheme: dark){body{text-shadow:0 0 6px rgba(80,240,140,.35)}}"
        }
    }

    /// Colours for a Mermaid block drawn by ui/vendor/mermaid.html (RichBlocks): the theme's tokens for one mode.
    static func mermaidVars(_ p: JunoPalette, dark: Bool) -> String {
        let t = p.tokens(dark: dark)
        let d: [String: String] = ["background": "transparent", "primaryColor": css(t.raised), "primaryTextColor": css(t.text),
                                   "primaryBorderColor": css(t.muted), "lineColor": css(t.muted), "textColor": css(t.text),
                                   "mainBkg": css(t.raised), "nodeBorder": css(t.muted), "clusterBkg": css(t.surface),
                                   "clusterBorder": css(t.line), "titleColor": css(t.text), "edgeLabelBackground": css(t.surface),
                                   "noteBkgColor": css(t.surface), "noteTextColor": css(t.text), "actorBkg": css(t.raised),
                                   "actorTextColor": css(t.text), "signalColor": css(t.text), "signalTextColor": css(t.text)]
        return String(data: try! JSONSerialization.data(withJSONObject: d, options: [.sortedKeys]), encoding: .utf8)!
    }
    static func mermaidFont(_ p: JunoPalette) -> String {
        p == .atomic ? "'American Typewriter','Courier New',serif" : p == .grid ? "'SF Mono',ui-monospace,Menlo,monospace" : "-apple-system,sans-serif"
    }

    private static func jsString(_ s: String) -> String {
        String(data: try! JSONSerialization.data(withJSONObject: [s]), encoding: .utf8)!.dropFirst().dropLast().description
    }
}
