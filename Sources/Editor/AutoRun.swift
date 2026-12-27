import Foundation

/// What Auto is asked for.
enum AutoPart: Equatable, Hashable {
    case all, light, color
    /// One slider's field.
    case one(String)

    static let lightKeys = ["exposure", "brightness", "contrast", "highlights", "shadows", "whites", "blacks"]
    static let colorKeys = ["wb_temp", "wb_tint", "vibrance"]

    var keys: [String] {
        switch self {
        case .all: return Self.lightKeys + Self.colorKeys
        case .light: return Self.lightKeys
        case .color: return Self.colorKeys
        // one belongs to the other
        case .one("exposure"), .one("brightness"): return ["exposure", "brightness"]
        case .one("wb_temp"), .one("wb_tint"): return ["wb_temp", "wb_tint"]
        case .one(let k): return [k]
        }
    }

    var name: String {
        switch self {
        case .all: return "Auto"
        case .light: return "Light"
        case .color: return "Color"
        case .one(let k) where k.hasPrefix("wb_"): return "White balance"
        case .one(let k): return SliderSpec.all[k]?.label ?? k
        }
    }

    /// The sliders with an Auto of their own (brightness goes with exposure).
    static func offers(_ key: String) -> Bool { key != "brightness" && AutoPart.all.keys.contains(key) }
}

/// The engine's answer: Auto's values, and what it leaned to by what it has learned, in stops.
struct AutoSays: Equatable {
    var values: [String: Double]
    var lean: Double = 0
}

/// An Auto run in the editor: from where, to where. How strongly it applies is read off the
/// settings, so undo needs no care. As in the desktop app (photos/src/auto_edit.rs).
struct AutoRun: Equatable {
    struct Goal: Equatable { let key: String; let to: Double }

    private(set) var before: Recipe
    private(set) var goals: [Goal]
    let lean: Double

    /// The strongest Auto can be turned up.
    static let most = 1.5

    /// Auto's values for `part`; `last` is a run before it on this photo.
    init?(now: Recipe, last: AutoRun?, says: AutoSays, part: AutoPart) {
        goals = part.keys.compactMap { k in says.values[k].map { Goal(key: k, to: $0) } }
        guard !goals.isEmpty else { return nil }
        before = now
        lean = says.lean
        // again, or color after light: what the photo had before the first stays the start
        guard let last else { return }
        let held = last.held(in: now)
        for g in last.goals where held.contains(g.key) {
            before.set(g.key, last.before.num(g.key))
            if !goals.contains(where: { $0.key == g.key }) { goals.append(g) }
        }
    }

    private static func near(_ k: String) -> Double { k == "wb_temp" ? 12 : 0.012 }

    /// The value at a strength.
    private func value(_ g: Goal, _ k: Double) -> Double {
        let from = before.num(g.key), v = from + (g.to - from) * k
        guard let s = SliderSpec.all[g.key] else { return v }
        return min(s.max, max(s.min, v))
    }

    private func holds(_ r: Recipe, _ k: Double) -> Set<String> {
        Set(goals.filter { abs(r.num($0.key) - value($0, k)) <= Self.near($0.key) }.map(\.key))
    }

    /// How strongly Auto applies in `r`; nil when it has nothing to move.
    func strength(in r: Recipe) -> Double? {
        var best: (n: Int, k: Double)?
        for g in goals {
            let from = before.num(g.key)
            guard abs(g.to - from) > Self.near(g.key) else { continue }
            let k = min(Self.most, max(0, (r.num(g.key) - from) / (g.to - from)))
            let n = holds(r, k).count
            if best == nil || n > best!.n { best = (n, k) }
        }
        return best?.k
    }

    /// The settings that are still Auto's, not changed by hand.
    func held(in r: Recipe) -> Set<String> { holds(r, strength(in: r) ?? 1) }

    /// Turns Auto up or down; what was changed by hand since stays.
    func turn(_ r: inout Recipe, held: Set<String>, to k: Double) {
        for g in goals where held.contains(g.key) {
            let v = value(g, k)
            r.set(g.key, g.key == "wb_temp" ? v : (v * 100).rounded() / 100)
        }
    }

    func apply(to r: inout Recipe) { turn(&r, held: Set(goals.map(\.key)), to: 1) }

    /// What the photo as it was left says about Auto's brightness: stops from its rule.
    func lesson(_ r: Recipe) -> (film: Bool, by: Double)? {
        guard let ev = goals.first(where: { $0.key == "exposure" })?.to else { return nil }
        // another look asks for another exposure
        guard r.filmStock == before.filmStock, r.lutName == before.lutName,
              r.filmNum("print_ev") == before.filmNum("print_ev"), r.filmNum("negative_ev") == before.filmNum("negative_ev") else { return nil }
        let bright = goals.first { $0.key == "brightness" }?.to ?? before.num("brightness")
        let auto = Self.asExposure(ev, bright)
        let start = Self.asExposure(before.num("exposure"), before.num("brightness"))
        let kept = Self.asExposure(r.num("exposure"), r.num("brightness"))
        // taken back altogether: that says no more than "not here"
        if abs(kept - start) < 0.03 && abs(auto - start) > 0.06 { return nil }
        return (r.hasFilm, kept - auto + lean)
    }

    /// Exposure and brightness as exposure alone, for a dark mid-tone (the engine's `as_exposure`).
    static func asExposure(_ ev: Double, _ brightness: Double) -> Double {
        let mid = 0.08
        func encode(_ v: Double) -> Double { v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055 }
        func decode(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        let v = min(1, pow(encode(mid * pow(2, min(ev, 2))), pow(2, -0.7 * brightness)))
        return log2(max(0.001, decode(v) / mid)) + max(0, ev - 2)
    }
}

/// What Auto learned from corrections, from the engine.
struct AutoTaste: Decodable, Equatable {
    struct Side: Decodable, Equatable { let corrections: Int; let lean: Double }
    let film: Side
    let plain: Side

    var any: Bool { film.corrections + plain.corrections > 0 }

    /// "0.3 stops darker", or that there's nothing yet.
    func says(film on: Bool) -> String {
        let t = on ? film : plain, with = on ? "with film" : "without film"
        if t.lean <= -0.05 { return String(format: "Learned %@: %.1f stops darker", with, -t.lean) }
        if t.lean >= 0.05 { return String(format: "Learned %@: %.1f stops brighter", with, t.lean) }
        return t.corrections == 0 ? "Nothing learned \(with) yet" : "Learned \(with): no change (\(t.corrections) photo\(t.corrections == 1 ? "" : "s"))"
    }
}
