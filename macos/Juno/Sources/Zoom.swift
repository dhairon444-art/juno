import AppKit
import SwiftUI

/// v0.10 (owner, 9 Dec 2026): ⌘+ / ⌘- / ⌘0 scale the whole window's UI, like a browser zoom: about 10% a step
/// from 75% to 150%. The level is kept per Mac (UserDefaults, not synced) and lives in the View menu.
@MainActor
final class UIZoom: ObservableObject {
    static let shared = UIZoom()
    static let steps: [Double] = [0.75, 0.8, 0.9, 1.0, 1.1, 1.2, 1.3, 1.4, 1.5]
    private static let key = "junoZoom"

    @Published private(set) var scale: Double
    /// Shown briefly after a change ("110%").
    @Published private(set) var flash: Date?

    private init() {
        let v = UserDefaults.standard.double(forKey: Self.key)
        scale = Self.steps.contains(v) ? v : 1.0
    }

    var percent: Int { Int((scale * 100).rounded()) }
    var canZoomIn: Bool { scale < Self.steps.last! }
    var canZoomOut: Bool { scale > Self.steps.first! }

    func zoomIn() { set(Self.steps.first { $0 > scale + 0.001 } ?? scale) }
    func zoomOut() { set(Self.steps.last { $0 < scale - 0.001 } ?? scale) }
    func reset() { set(1.0) }

    private func set(_ v: Double) {
        let old = scale
        scale = v
        UserDefaults.standard.set(v, forKey: Self.key)
        flash = Date()
        growWindowIfNeeded(from: old)
    }

    /// The content keeps its minimum size in its own (zoomed) points, so zooming in can need a bigger window.
    private func growWindowIfNeeded(from old: Double) {
        guard scale > old, let w = NSApp.windows.first(where: { $0.frameAutosaveName == "JunoMain" }),
              let content = w.contentView else { return }
        let need = NSSize(width: ZoomRoot<EmptyView>.minSize.width * scale, height: ZoomRoot<EmptyView>.minSize.height * scale)
        let have = content.frame.size
        guard have.width < need.width || have.height < need.height else { return }
        let visible = w.screen?.visibleFrame.size ?? need
        w.setContentSize(NSSize(width: min(max(have.width, need.width), visible.width),
                                height: min(max(have.height, need.height), visible.height)))
    }
}

/// The main window's root: lays the content out at (window size / zoom) and draws it scaled, so every view,
/// font and gap scales together and clicks land where they are drawn.
struct ZoomRoot<Content: View>: View {
    static var minSize: CGSize { CGSize(width: 640, height: 560) }
    @ObservedObject private var zoom = UIZoom.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showFlash = false
    let content: Content

    init(@ViewBuilder content: () -> Content) { self.content = content() }

    var body: some View {
        let s = CGFloat(zoom.scale)
        GeometryReader { g in
            content
                .frame(width: g.size.width / s, height: g.size.height / s)
                .scaleEffect(s, anchor: .topLeading)
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: Self.minSize.width * s, minHeight: Self.minSize.height * s)
        .overlay(alignment: .top) {
            if showFlash {
                Text("\(zoom.percent)%")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Mono.text)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Capsule().fill(Mono.raised))
                    .overlay(Capsule().strokeBorder(Mono.line))
                    .padding(.top, 34)
                    .transition(.opacity)
                    .accessibilityLabel("Zoom \(zoom.percent) percent")
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: showFlash)
        .task(id: zoom.flash) {
            guard zoom.flash != nil else { return }
            showFlash = true
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            showFlash = false
        }
    }
}
