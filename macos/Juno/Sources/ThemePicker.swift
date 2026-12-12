import SwiftUI

/// Settings › Appearance › Theme (v0.15): the four themes as cards, each showing its dark and light halves.
/// Choosing one applies it at once to every open window; nothing else changes.
struct ThemePicker: View {
    @AppStorage(JunoPalette.key) private var paletteID = JunoPalette.pulse.rawValue

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 128), spacing: 10)], spacing: 10) {
            ForEach(JunoPalette.allCases) { p in
                Button { JunoPalette.set(p); paletteID = p.rawValue } label: { ThemeCardView(palette: p, selected: paletteID == p.rawValue) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(p.name) theme")
                    .accessibilityAddTraits(paletteID == p.rawValue ? .isSelected : [])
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
                           style: StrokeStyle(lineWidth: palette == .paper ? 1.1 : 1.6, lineCap: .round))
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

/// Replies are drawn by ui/vendor/reply.html in a web view: the theme reaches them as CSS variables (Grid, Paper)
/// and a serif face (Paper). Monochrome and Pulse keep the page's own colours.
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
        if !observing {
            observing = true
            NotificationCenter.default.addObserver(forName: changed, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    views.removeAll { $0.view == nil }
                    for b in views { b.view?.evaluateJavaScript("(function(){\(replyJS(current))})();") }
                }
            }
        }
    }

    /// Sets (or clears) a <style id="junoPalette"> whose :root:root rules win over the page's own.
    static func replyJS(_ p: JunoPalette) -> String {
        "var s=document.getElementById('junoPalette');if(!s){s=document.createElement('style');s.id='junoPalette';document.head.appendChild(s);}s.textContent=\(jsString(replyCSS(p)));"
    }

    static func replyCSS(_ p: JunoPalette) -> String {
        func vars(_ dark: Bool) -> String {
            let t = p.tokens(dark: dark)
            let link = p == .grid ? t.accent : t.text
            return "--text:\(css(t.text));--muted:\(css(t.muted));--faint:\(css(t.faint));--line:\(css(t.line));--card:\(css(t.surface));"
                + "--accent:\(css(p == .grid ? t.accent : t.text));--th-text:\(css(t.text));--th-bg:\(css(t.raised));--row-alt:\(css(t.surface));"
                + "--row-hover:\(css(t.hover));--quote:\(css(t.muted));--icode:\(css(t.raised));--btn-hover:\(css(t.hover));--kv-bg:\(css(t.surface));"
                + "--kv-line:\(css(t.line));--edge:\(css(t.muted));--link:\(css(link));"
        }
        switch p {
        case .mono, .pulse: return ""
        case .grid:
            return ":root:root{\(vars(true))}@media (prefers-color-scheme: light){:root:root{\(vars(false))}}"
                + "td,th,code{font-variant-numeric:tabular-nums}"
        case .paper:
            return ":root:root{\(vars(true))}@media (prefers-color-scheme: light){:root:root{\(vars(false))}}"
                + "body{font-family:'New York','Iowan Old Style',Georgia,serif !important;font-size:14.5px}"
                + "table{font-family:-apple-system,BlinkMacSystemFont,sans-serif}"
        }
    }

    private static func jsString(_ s: String) -> String {
        String(data: try! JSONSerialization.data(withJSONObject: [s]), encoding: .utf8)!.dropFirst().dropLast().description
    }
}
