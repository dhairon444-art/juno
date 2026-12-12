import SwiftUI
import QuartzCore

/// The presence forms (Settings > Appearance > Presence); the voice line is the default.
enum PresenceForm: String, CaseIterable, Identifiable {
    case line, dots, pebble, rings, bars
    var id: String { rawValue }
    var title: String {
        switch self {
        case .line: return "Voice line"
        case .dots: return "Dot sphere"
        case .pebble: return "Pebble"
        case .rings: return "Rings"
        case .bars: return "Four bars"
        }
    }
    static var current: PresenceForm { PresenceForm(rawValue: UserDefaults.standard.string(forKey: "junoPresence") ?? "") ?? .line }
}

/// What the presence shows, reduced from the conversation state.
enum PresenceMode { case rest, listening, thinking, speaking, paused }

/// v0.16: the motion behind every form. One instance per presence view, stepped once per frame.
///
/// Why: the forms used to read the wall clock (seconds since 2001, about 8.5e8) times a speed that changed
/// with the voice or the state, so any speed change threw the phase to a random place (rings flickered,
/// the dot sphere and pebble jumped when thinking started). Levels arrived in 16 Hz steps and states
/// switched instantly. Here every phase is accumulated (phase += speed * dt), the voice level is smoothed
/// with a fast attack and slower release, and the state is a set of weights that ease into each other,
/// so all changes are continuous.
final class PresenceMotion {
    /// Voice level on the voice line's scale (raw RMS * 1.8, 0...1), smoothed.
    private(set) var level = 0.0
    /// Perceptual energy for the shapes: a soft-knee curve, so ordinary speech moves them visibly, but with a
    /// finite slope at zero (a square root would make every syllable onset a jump).
    var energy: Double { min(1, level * 4 / (1 + level * 2.5)) }
    /// State weights, eased; they add up to 1.
    private(set) var rest = 1.0, listen = 0.0, think = 0.0, speak = 0.0
    var voice: Double { listen + speak }
    /// Local clock (seconds since this view started moving) and phase accumulators.
    private(set) var t = 0.0
    private(set) var spin = 0.0, morph = 0.0, ring = 0.0, scan = 0.0, wave = 0.0
    /// Four bar heights (0...1), each with its own spring.
    private(set) var bars = [Double](repeating: 0.16, count: 4)
    /// The ink colour, eased between the theme's state colours.
    private(set) var ink: (r: Double, g: Double, b: Double) = (0, 0, 0)
    private var last: CFTimeInterval?
    private var bandAvg = [Double](repeating: 0, count: 4)

    /// Settled: the clock can stop without a visible jump.
    var settled: Bool { level < 0.002 && max(listen, think, speak) < 0.003 }

    func step(now: CFTimeInterval, mode: PresenceMode, raw: Double, bands: [Double],
              ink target: (r: Double, g: Double, b: Double), still: Bool) {
        let first = last == nil
        // A long gap means the clock was stopped (at rest, off screen): resume with one frame, not a catch-up leap.
        let gap = first ? 0 : max(0, now - (last ?? now))
        let dt = gap > 0.25 ? 1.0 / 60 : min(1.0 / 15, gap)
        last = now
        let tl = min(1, max(0, raw) * 1.8)
        let (wr, wl, wt, ws): (Double, Double, Double, Double) = {
            switch mode {
            case .rest, .paused: return (1, 0, 0, 0)
            case .listening: return (0, 1, 0, 0)
            case .thinking: return (0, 0, 1, 0)
            case .speaking: return (0, 0, 0, 1)
            }
        }()
        if first || still {
            level = mode == .listening || mode == .speaking ? tl : 0
            rest = wr; listen = wl; think = wt; speak = ws
            ink = target
            bars = barTargets(bands: bands)
            return
        }
        let ease = { (tau: Double) in 1 - exp(-dt / tau) }
        // Fast attack, slower release: syllables punch, silences fall softly; 16 Hz steps become curves.
        let lt = mode == .listening || mode == .speaking ? tl : 0
        level += (lt - level) * ease(lt > level ? 0.06 : 0.18)
        let ks = ease(0.2)
        rest += (wr - rest) * ks; listen += (wl - listen) * ks; think += (wt - think) * ks; speak += (ws - speak) * ks
        let kc = ease(0.25)
        ink = (ink.r + (target.r - ink.r) * kc, ink.g + (target.g - ink.g) * kc, ink.b + (target.b - ink.b) * kc)
        let e = energy
        t += dt
        spin += dt * (0.3 + 0.9 * think + 0.35 * e)
        morph += dt * (0.5 + 1.1 * think + 0.6 * e)
        ring += dt * (0.32 + 0.5 * think + 0.75 * e)
        scan += dt * 1.6
        wave += dt * 4
        // Bands: four pairs of the eight log bands, smoothed and normalised to their own peak.
        for i in 0..<4 {
            let b = bands.count == 8 ? (bands[2 * i] + bands[2 * i + 1]) / 2 : 0
            bandAvg[i] += (b - bandAvg[i]) * ease(0.06)
        }
        let goals = barTargets(bands: bands)
        for i in 0..<4 {
            bars[i] += (goals[i] - bars[i]) * ease(goals[i] > bars[i] ? 0.05 : 0.13)
        }
    }

    private func barTargets(bands: [Double]) -> [Double] {
        let e = energy
        let peak = max(0.05, bandAvg.max() ?? 0)
        let haveBands = (bandAvg.max() ?? 0) > 0.03
        return (0..<4).map { i in
            let ph = Double(i)
            let restV = 0.16
            let thinkV = 0.18 + 0.32 * max(0, sin(wave - ph * 0.9))
            let shape = haveBands ? 0.45 + 0.55 * (bandAvg[i] / peak) : 0.7 + 0.3 * sin(t * 9 + ph * 1.3)
            let voiceV = 0.18 + 0.82 * min(1, e * shape * 1.05)
            return rest * restV + think * thinkV + (listen + speak) * voiceV
        }
    }
}

/// Theme touches that every form shares.
struct PresenceStyle {
    /// Paper: a finer stroke.
    var thin = false
    /// Grid in the dark: a phosphor glow.
    var glow = false
    var compact = false
    var dashed = false
    var reduceMotion = false
}

/// Draws one frame of a form from the motion state. No clock, no state: harness-friendly.
enum PresenceRenderer {
    static func draw(_ form: PresenceForm, _ ctx: inout GraphicsContext, _ s: CGSize, _ m: PresenceMotion, _ st: PresenceStyle) {
        let ink = Color(.sRGB, red: m.ink.r, green: m.ink.g, blue: m.ink.b, opacity: 1)
        if st.glow { ctx.addFilter(.shadow(color: ink.opacity(0.6), radius: st.compact ? 2 : 3)) }
        switch form {
        case .line: line(&ctx, s, m, st, ink)
        case .dots: dots(&ctx, s, m, st, ink)
        case .pebble: pebble(&ctx, s, m, st, ink)
        case .rings: rings(&ctx, s, m, st, ink)
        case .bars: bars(&ctx, s, m, st, ink)
        }
    }

    // MARK: voice line: flat at rest, a tapered waveform with the voice, a dot travelling while thinking
    static func line(_ ctx: inout GraphicsContext, _ s: CGSize, _ m: PresenceMotion, _ st: PresenceStyle, _ ink: Color) {
        let w = s.width, h = s.height, mid = h / 2, t = m.t
        let a = st.reduceMotion ? 0 : m.level
        let lw = max(1.5, h / (st.compact ? 14 : 40)) * (st.reduceMotion ? 1 + m.level : 1) * (st.thin ? 0.75 : 1)
        var p = Path()
        let n = st.compact ? 60 : 140
        for i in 0...n {
            let x = Double(i) / Double(n)
            let env = pow(sin(.pi * x), 1.6)
            let y = env * a * (sin(x * 18 + t * 7) * 0.55 + sin(x * 31 - t * 11) * 0.3 + sin(x * 7 + t * 3) * 0.25)
            let pt = CGPoint(x: w * 0.04 + x * w * 0.92, y: mid - y * h * 0.42)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        ctx.stroke(p, with: .color(ink), style: StrokeStyle(lineWidth: lw, lineCap: .round, lineJoin: .round,
                                                           dash: st.dashed ? [lw * 2, lw * 3] : []))
        if m.think > 0.01 {
            let ph = st.reduceMotion ? 0.5 : (sin(m.scan) + 1) / 2
            let x = w * 0.04 + ph * w * 0.92, r = lw * 2.4 * (0.4 + 0.6 * m.think)
            ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: mid - r, width: 2 * r, height: 2 * r)), with: .color(ink.opacity(m.think)))
        }
    }

    // MARK: dot sphere: a turning globe of dots; it swells and ripples with the voice and spins up when thinking
    static func dots(_ ctx: inout GraphicsContext, _ s: CGSize, _ m: PresenceMotion, _ st: PresenceStyle, _ ink: Color) {
        let c = CGPoint(x: s.width / 2, y: s.height / 2), R = min(s.width, s.height) * 0.4
        let n = Int(min(st.compact ? 160 : 420, max(70, R * R * 0.09)))
        let e = st.reduceMotion ? 0 : m.energy, t = m.t
        let rot = st.reduceMotion ? 0.3 : m.spin
        let cs = cos(rot), sn = sin(rot), tilt = 0.35, ct = cos(tilt), stl = sin(tilt)
        let breathe = 1 + 0.025 * m.think * sin(t * 3.2)
        // Eight depth buckets, one fill each: a few hundred dots cost eight draw calls.
        let buckets = 8
        var paths = [Path](repeating: Path(), count: buckets)
        for i in 0..<n {
            let y = 1 - Double(i) / Double(n - 1) * 2, r = (max(0, 1 - y * y)).squareRoot(), th = Double(i) * 2.399963
            let x0 = cos(th) * r, z0 = sin(th) * r
            let x = x0 * cs + z0 * sn, z = -x0 * sn + z0 * cs
            let y2 = y * ct - z * stl, z2 = y * stl + z * ct
            let ripple = e * (0.05 + 0.07 * sin(y * 9 - t * 6.5) * sin(x * 4 + t * 2.1))
            let rr = R * (1 + 0.07 * e + ripple) * breathe
            let d = (z2 + 1) / 2
            let dot = max(0.6, R * (0.012 + d * 0.022) * (1 + 0.35 * e * d))
            let p = CGPoint(x: c.x + x * rr, y: c.y + y2 * rr)
            let b = min(buckets - 1, Int(d * Double(buckets)))
            paths[b].addEllipse(in: CGRect(x: p.x - dot, y: p.y - dot, width: dot * 2, height: dot * 2))
        }
        for b in 0..<buckets {
            let d = (Double(b) + 0.5) / Double(buckets)
            ctx.fill(paths[b], with: .color(ink.opacity(0.15 + d * 0.8)))
        }
    }

    // MARK: pebble: a solid, softly morphing blob that swells and ripples with the voice
    static func pebble(_ ctx: inout GraphicsContext, _ s: CGSize, _ m: PresenceMotion, _ st: PresenceStyle, _ ink: Color) {
        let c = CGPoint(x: s.width / 2, y: s.height / 2), R = min(s.width, s.height) * 0.34
        let e = st.reduceMotion ? 0 : m.energy, t = m.t, mp = st.reduceMotion ? 0 : m.morph
        let breathe = 1 + 0.03 * m.think * sin(t * 2.6)
        var p = Path()
        let k = 96
        var pts: [CGPoint] = []
        pts.reserveCapacity(k)
        for i in 0..<k {
            let ang = Double(i) / Double(k) * 2 * .pi
            let w = 1 + 0.045 * sin(ang * 2 + mp) + 0.03 * sin(ang * 3 - mp * 0.8)
                + e * (0.12 + 0.05 * sin(ang * 4 + t * 5.5) + 0.02 * sin(ang * 7 - t * 8))
            pts.append(CGPoint(x: c.x + cos(ang) * R * w * breathe, y: c.y + sin(ang) * R * w * breathe))
        }
        // A closed curve through the midpoints: no corners even when the voice ripples it.
        let mid = { (a: CGPoint, b: CGPoint) in CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }
        p.move(to: mid(pts[k - 1], pts[0]))
        for i in 0..<k { p.addQuadCurve(to: mid(pts[i], pts[(i + 1) % k]), control: pts[i]) }
        p.closeSubpath()
        ctx.fill(p, with: .color(ink))
    }

    // MARK: rings: a core that pulses with the voice and rings that flow outward, faster as it talks or thinks
    static func rings(_ ctx: inout GraphicsContext, _ s: CGSize, _ m: PresenceMotion, _ st: PresenceStyle, _ ink: Color) {
        let c = CGPoint(x: s.width / 2, y: s.height / 2), R = min(s.width, s.height) * 0.45
        let e = st.reduceMotion ? 0 : m.energy
        let lw = max(1, R / 40) * (st.thin ? 0.75 : 1) * (1 + 0.6 * e)
        let core = R * 0.16 * (1 + 0.32 * e + 0.06 * m.think * sin(m.t * 3.2))
        ctx.fill(Path(ellipseIn: CGRect(x: c.x - core, y: c.y - core, width: core * 2, height: core * 2)), with: .color(ink))
        let base = st.reduceMotion ? 0.0 : m.ring
        for k in 0..<3 {
            let ph = (base + Double(k) / 3).truncatingRemainder(dividingBy: 1)
            let r = R * (0.25 + ph * 0.75)
            // Fade in at birth and out at the edge: no ring ever pops.
            let alpha = min(1, ph / 0.12) * pow(1 - ph, 1.3) * (0.3 + 0.55 * e + 0.15 * m.think)
            ctx.stroke(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                       with: .color(ink.opacity(alpha)), lineWidth: lw)
        }
    }

    // MARK: four bars: rounded level bars that follow the voice's frequency bands
    static func bars(_ ctx: inout GraphicsContext, _ s: CGSize, _ m: PresenceMotion, _ st: PresenceStyle, _ ink: Color) {
        // Bar width from the height too: in the wide, 130 pt Talk box a third of the height left no room to grow.
        let n = 4, bw = min(s.width / 9, s.height / 7), gap = bw * 0.9
        let total = Double(n) * bw + Double(n - 1) * gap, x0 = (s.width - total) / 2, mid = s.height / 2
        var p = Path()
        for i in 0..<n {
            let v = st.reduceMotion ? 0.18 : m.bars[i]
            let h = max(bw, s.height * 0.8 * min(1, v))
            p.addRoundedRect(in: CGRect(x: x0 + Double(i) * (bw + gap), y: mid - h / 2, width: bw, height: h),
                             cornerSize: CGSize(width: bw / 2, height: bw / 2))
        }
        ctx.fill(p, with: .color(ink))
    }
}
