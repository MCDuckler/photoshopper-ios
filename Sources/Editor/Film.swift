import SwiftUI

/// The server's film catalogue (`/api/film/catalog`, from the renderer itself), with a
/// built-in copy for servers that predate it.
struct FilmStock: Decodable, Identifiable, Hashable {
    let id: String
    let label: String
    let kind: String            // colour · bw · cine
    let paper: String?
    let grain_strength: Double?
    let grain_size: Double?
}

struct FilmPaper: Decodable, Identifiable, Hashable {
    let id: String
    let label: String
    let bw: Bool
}

@MainActor
final class FilmCatalog: ObservableObject {
    static let shared = FilmCatalog()
    @Published private(set) var stocks: [FilmStock] = FilmCatalog.builtIn
    @Published private(set) var papers: [FilmPaper] = []
    private var loaded = false

    func load(_ api: API?) async {
        guard !loaded, let api else { return }
        struct C: Decodable { let stocks: [FilmStock]; let papers: [FilmPaper] }
        guard let r = try? await api.send(api.request("/api/film/catalog", timeout: 30)),
              let c = try? JSONDecoder().decode(C.self, from: r.0), !c.stocks.isEmpty else { return }
        stocks = c.stocks
        papers = c.papers
        loaded = true
    }

    func label(_ id: String?) -> String {
        guard let id else { return "Film" }
        return stocks.first { $0.id == id }?.label ?? papers.first { $0.id == id }?.label ?? id
    }

    func stock(_ id: String?) -> FilmStock? { stocks.first { $0.id == id } }

    static let builtIn: [FilmStock] = [
        ("kodak_portra_160", "Portra 160", "colour"), ("kodak_portra_400", "Portra 400", "colour"),
        ("kodak_portra_800", "Portra 800", "colour"), ("kodak_portra_800_push1", "Portra 800 +1", "colour"),
        ("kodak_portra_800_push2", "Portra 800 +2", "colour"), ("kodak_ektar_100", "Ektar 100", "colour"),
        ("kodak_gold_200", "Gold 200", "colour"), ("kodak_ultramax_400", "UltraMax 400", "colour"),
        ("kodak_verita_200d", "Verita 200D", "colour"), ("fujifilm_c200", "Fuji C200", "colour"),
        ("fujifilm_pro_400h", "Fuji Pro 400H", "colour"), ("fujifilm_xtra_400", "Fuji Xtra 400", "colour"),
        ("ilford_hp5_plus", "HP5 Plus 400", "bw"), ("kodak_tri_x_400", "Tri-X 400", "bw"),
        ("kodak_vision3_50d", "Vision3 50D", "cine"), ("kodak_vision3_250d", "Vision3 250D", "cine"),
        ("kodak_vision3_200t", "Vision3 200T", "cine"), ("kodak_vision3_500t", "Vision3 500T", "cine"),
    ].map { FilmStock(id: $0.0, label: $0.1, kind: $0.2, paper: nil, grain_strength: nil, grain_size: nil) }
}

enum FilmNames {
    @MainActor static func stock(_ id: String?) -> String { FilmCatalog.shared.label(id) }
}

extension API {
    /// This photo on `stock`, for the stock strip: only what the film stage reads goes in the
    /// URL (exposure, white balance, the film), so tiles stay cached while other sliders move.
    func filmTile(_ photoID: String, stock: String, recipe: Recipe, size: Int = 192) -> URLRequest {
        var o: [String: JSONValue] = ["exposure": .number(recipe.num("exposure")), "wb_temp": .number(recipe.num("wb_temp")),
                                      "wb_tint": .number(recipe.num("wb_tint"))]
        // as picking it would make it: the film's other settings stay, the version is the newest
        var f = recipe.film ?? FilmSpec.fresh(stock: stock)
        if f["stock"]?.string != stock { f["stock"] = .string(stock); f["paper"] = .null; f["model"] = FilmSpec.model }
        o["film"] = .object(f)
        let b64 = Data(JSONValue.object(o).canonical.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return imageRequest("/api/photos/\(photoID)/film_tile?stock=\(stock)&size=\(size)&recipe=\(b64)")
    }
}

// MARK: - Panel

/// Looks › Film: the photo on every stock, then the film's own controls.
struct FilmPanel: View {
    @ObservedObject var m: EditorModel
    @ObservedObject private var cat = FilmCatalog.shared
    var wide = false
    @State private var kind = "colour"
    @State private var comparing = false

    private static let specs: [SliderSpec] = [
        SliderSpec(key: "negative_ev", label: "Negative", icon: "", min: -3, max: 3, dp: 2, unit: " EV", defaultValue: 0),
        SliderSpec(key: "print_ev", label: "Print", icon: "", min: -2, max: 2, dp: 2, unit: " EV", defaultValue: 0),
        SliderSpec(key: "contrast", label: "Contrast", icon: "", min: 0.5, max: 1.6, dp: 2, defaultValue: 1),
        SliderSpec(key: "couplers", label: "Couplers", icon: "", min: 0, max: 2, dp: 2, defaultValue: 1),
        SliderSpec(key: "halation", label: "Halation", icon: "", min: 0, max: 4, dp: 2, defaultValue: 1),
        SliderSpec(key: "grain", label: "Grain", icon: "", min: 0, max: 2, dp: 2, defaultValue: 1),
        SliderSpec(key: "grain_size", label: "Grain size", icon: "", min: 0.5, max: 3, dp: 2, defaultValue: 1),
    ]
    private static let diffusionAmount = SliderSpec(key: "diffusion_amount", label: "Strength", icon: "", min: 0, max: 1, dp: 2, defaultValue: 0.5)
    private static let diffusionSize = SliderSpec(key: "diffusion_size", label: "Size", icon: "", min: 0.25, max: 4, dp: 2, defaultValue: 1)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("", selection: $kind) {
                Text("Colour").tag("colour")
                Text("B&W").tag("bw")
                Text("Cinema").tag("cine")
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            stockStrip
            if m.recipe.hasFilm { controls }
        }
        .padding(.vertical, 6)
        .task { await cat.load(m.api) }
        .onAppear { if let k = cat.stock(m.recipe.filmStock)?.kind { kind = k } }
        .sheet(isPresented: $comparing) { FilmCompareView(m: m) }
    }

    @ViewBuilder private var stockStrip: some View {
        let list = cat.stocks.filter { $0.kind == kind }
        let cells = Group {
            Thumb(title: "No film", request: nil, selected: !m.recipe.hasFilm) { m.removeFilm() }
            ForEach(list) { s in
                Thumb(title: s.label, request: m.api.filmTile(m.item.id, stock: s.id, recipe: m.recipe),
                      selected: m.recipe.filmStock == s.id) { m.setFilmStock(s.id) }
                    .id(s.id)
            }
        }
        if wide {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 68), spacing: 10)], spacing: 12) { cells }
                .padding(.horizontal, 16)
        } else {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 10) { cells }.padding(.horizontal, 16)
                }
                .frame(height: 96)
                .onAppear { if let s = m.recipe.filmStock { proxy.scrollTo(s, anchor: .center) } }
            }
        }
    }

    @ViewBuilder private var controls: some View {
        let bw = cat.stock(m.recipe.filmStock)?.kind == "bw"
        let papers = cat.papers.filter { $0.bw == bw }
        if !papers.isEmpty {
            chips(title: "Paper", options: [("Own", nil)] + papers.map { ($0.label, Optional($0.id)) },
                  current: m.recipe.film?["paper"]?.string) { p in
                m.setFilm("paper", value: p.map { .string($0) } ?? .null)
            }
        }
        Toggle(isOn: Binding(get: { m.recipe.film?["auto_exposure"]?.bool ?? true },
                             set: { m.setFilm("auto_exposure", value: .bool($0)) })) {
            Text("METER THE FRAME").font(.custom("Helvetica Neue", size: 10).weight(.bold)).tracking(1.1)
        }
        .tint(Theme.red)
        .padding(.horizontal, 16)
        ForEach(Self.specs, id: \.key) { spec in
            MiniRuler(label: spec.label, spec: spec, value: m.recipe.filmNum(spec.key),
                      onChange: { m.setFilm(spec.key, $0) }, onEnd: { m.endGesture() })
        }
        if !bw {
            FiltrationPad(y: m.recipe.filmNum("y_filter"), mag: m.recipe.filmNum("m_filter"),
                          onChange: { y, mg in
                              m.recipe.setFilm("y_filter", .number(y))
                              m.recipe.setFilm("m_filter", .number(mg))
                              m.commit(history: false)
                          }, onEnd: { m.endGesture() })
                .padding(.horizontal, 16)
        }
        chips(title: "Format", options: [("35 mm", "36"), ("6×4.5", "56"), ("6×7", "70")],
              current: String(Int(m.recipe.filmNum("format_mm")))) { v in
            m.setFilm("format_mm", value: .number(Double(v ?? "36") ?? 36))
        }
        chips(title: "Diffusion", options: [("None", ""), ("Pro-Mist", "promist"), ("Black Pro-Mist", "black_promist"), ("Glimmer", "glimmer")],
              current: m.recipe.film?["diffusion"]?.string ?? "") { v in
            m.setFilm("diffusion", value: .string(v ?? ""))
        }
        if !(m.recipe.film?["diffusion"]?.string ?? "").isEmpty {
            MiniRuler(label: "Strength", spec: Self.diffusionAmount, value: m.recipe.filmNum("diffusion_amount"),
                      onChange: { m.setFilm("diffusion_amount", $0) }, onEnd: { m.endGesture() })
            MiniRuler(label: "Size", spec: Self.diffusionSize, value: m.recipe.filmNum("diffusion_size"),
                      onChange: { m.setFilm("diffusion_size", $0) }, onEnd: { m.endGesture() })
        }
        HStack(spacing: 20) {
            Button("Compare stocks") { comparing = true }
            Spacer()
            Button("Remove film") { m.removeFilm() }.foregroundStyle(Theme.red)
        }
        .font(.custom("Helvetica Neue", size: 13).weight(.medium))
        .padding(.horizontal, 16)
    }

    private func chips(title: String, options: [(String, String?)], current: String?, pick: @escaping (String?) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased()).font(.custom("Helvetica Neue", size: 10).weight(.bold)).tracking(1.1)
                .padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(options.indices, id: \.self) { i in
                        let on = options[i].1 == current
                        Button { pick(options[i].1); Haptics.tick() } label: {
                            Text(options[i].0.uppercased()).font(.custom("Helvetica Neue", size: 10).weight(.bold)).tracking(1)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(on ? Color.white : Color.white.opacity(0.08), in: Capsule())
                                .foregroundStyle(on ? Color.black : Color.white)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }
}

/// Enlarger filtration as one touch: drag the dot. Right prints bluer (+Y), up prints
/// greener (+M), in Kodak CC; double-tap for neutral.
struct FiltrationPad: View {
    let y: Double
    let mag: Double
    let onChange: (Double, Double) -> Void
    let onEnd: () -> Void
    private let range = 60.0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("FILTRATION").font(.custom("Helvetica Neue", size: 10).weight(.bold)).tracking(1.1)
                Spacer()
                Text(String(format: "Y %+.0f · M %+.0f", y, mag)).font(.custom("Helvetica Neue", size: 11)).monospacedDigit()
                    .foregroundStyle(y == 0 && mag == 0 ? Color.secondary : Theme.red)
            }
            GeometryReader { g in
                let w = g.size.width, h = g.size.height
                ZStack {
                    LinearGradient(colors: [Color(red: 0.55, green: 0.5, blue: 0.2), Color(red: 0.25, green: 0.35, blue: 0.6)],
                                   startPoint: .leading, endPoint: .trailing).opacity(0.35)
                    LinearGradient(colors: [Color(red: 0.25, green: 0.55, blue: 0.3), Color(red: 0.6, green: 0.25, blue: 0.5)],
                                   startPoint: .top, endPoint: .bottom).opacity(0.3).blendMode(.plusLighter)
                    Path { p in p.move(to: CGPoint(x: w / 2, y: 0)); p.addLine(to: CGPoint(x: w / 2, y: h))
                        p.move(to: CGPoint(x: 0, y: h / 2)); p.addLine(to: CGPoint(x: w, y: h / 2)) }
                        .stroke(.white.opacity(0.25), lineWidth: 1)
                    Circle().fill(Theme.red).frame(width: 16, height: 16).overlay(Circle().stroke(.white, lineWidth: 2))
                        .position(x: w / 2 + CGFloat(y / range) * w / 2, y: h / 2 - CGFloat(mag / range) * h / 2)
                    VStack { Theme.meta("greener"); Spacer(); Theme.meta("more magenta") }.padding(4)
                    HStack { Theme.meta("yellower"); Spacer(); Theme.meta("bluer") }.padding(.horizontal, 4)
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    DragSurface(onDrag: { p, _ in place(p, in: g.size) }, onEnd: onEnd,
                                onTap: { p in place(p, in: g.size); onEnd() },
                                onDoubleTap: { onChange(0, 0); onEnd(); Haptics.arm() })
                }
            }
            .frame(height: 140)
        }
    }

    private func place(_ p: CGPoint, in size: CGSize) {
        let fx = Double(p.x / max(size.width, 1)), fy = Double(p.y / max(size.height, 1))
        let ny = max(-range, min(range, (fx * 2 - 1) * range)).rounded()
        let nm = max(-range, min(range, (1 - fy * 2) * range)).rounded()
        onChange(abs(ny) < 2 ? 0 : ny, abs(nm) < 2 ? 0 : nm)
    }
}

/// Four stocks of this photo side by side (2×2 on iPad, a pager on iPhone); tap to pick.
struct FilmCompareView: View {
    @ObservedObject var m: EditorModel
    @ObservedObject private var cat = FilmCatalog.shared
    @Environment(\.dismiss) private var dismiss
    @State private var picks: [String] = []

    var body: some View {
        NavigationStack {
            GeometryReader { g in
                let cols = g.size.width > 600 ? 2 : 1
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: cols), spacing: 6) {
                        ForEach(picks, id: \.self) { s in
                            Button { m.setFilmStock(s); dismiss() } label: {
                                RemoteImage(request: m.api.filmTile(m.item.id, stock: s, recipe: m.recipe, size: 1024))
                                    .aspectRatio(1, contentMode: .fit)
                                    .overlay(alignment: .bottomLeading) {
                                        Text(cat.label(s).uppercased()).font(.custom("Helvetica Neue", size: 11).weight(.bold)).tracking(1.2)
                                            .padding(6).background(.black.opacity(0.6)).foregroundStyle(.white).padding(6)
                                    }
                                    .overlay(m.recipe.filmStock == s ? Rectangle().stroke(Theme.red, lineWidth: 3) : nil)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(6)
                }
            }
            .navigationTitle("Compare stocks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu("Stocks") {
                        ForEach(cat.stocks) { s in
                            Button { toggle(s.id) } label: {
                                Label(s.label, systemImage: picks.contains(s.id) ? "checkmark" : "")
                            }
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
            .onAppear {
                guard picks.isEmpty else { return }
                let cur = m.recipe.filmStock ?? "kodak_portra_400"
                let kind = cat.stock(cur)?.kind ?? "colour"
                picks = [cur] + cat.stocks.filter { $0.kind == kind && $0.id != cur }.prefix(3).map(\.id)
            }
        }
    }

    private func toggle(_ id: String) {
        if let i = picks.firstIndex(of: id) { picks.remove(at: i) } else if picks.count < 4 { picks.append(id) } else { picks[3] = id }
    }
}
