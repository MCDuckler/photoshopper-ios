import SwiftUI

/// How the Library shows time.
enum TimeLevel: String, CaseIterable, Identifiable {
    case years = "Years", months = "Months", all = "All"
    var id: String { rawValue }
}

/// The three levels, floating over the photos.
struct LevelSwitch: View {
    let level: TimeLevel
    let pick: (TimeLevel) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(TimeLevel.allCases) { l in
                Button { pick(l) } label: {
                    Text(l.rawValue)
                        .font(.custom("Helvetica Neue", size: 13).weight(l == level ? .bold : .regular))
                        .frame(width: 76, height: 32)
                        .foregroundStyle(l == level ? Color(uiColor: .systemBackground) : .primary)
                        .background(l == level ? Color.primary : Color.clear, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(l == level ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Color(uiColor: .systemBackground).opacity(0.94), in: Capsule())
        .shadow(color: .black.opacity(0.22), radius: 8, y: 2)
    }
}

/// Years or months as large cards.
struct TimeCards: View {
    @EnvironmentObject var app: AppModel
    let periods: [Period]
    let level: TimeLevel
    /// The card at the top.
    @Binding var at: String?
    let below: CGFloat
    let open: (Period) -> Void

    /// The card on top; only those around it are drawn. Nil until the first jump.
    @State private var top: Int?
    /// Standing at `at`: from here on, scrolling moves it.
    @State private var landed = false

    var body: some View {
        let stack = CardStack(keys: periods.map(\.key), card: level == .years ? 200 : 158, headings: level == .months)
        let near = top ?? periods.firstIndex { $0.key == at } ?? 0
        ScrollViewReader { reader in
            ScrollView {
                // not lazy: a lazy stack guesses its heights, and a jump to a date misses
                VStack(alignment: .leading, spacing: CardStack.gap) {
                    ForEach(Array(periods.enumerated()), id: \.element.id) { i, p in
                        VStack(alignment: .leading, spacing: 0) {
                            if abs(i - near) < 10 {
                                if stack.headed[i] { heading(p) }
                                card(p)
                            }
                        }
                        // as wide as the screen: jumping to a narrower card also scrolls sideways
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: stack.height(i), alignment: .top)
                        .id(p.key)
                    }
                }
                .background {
                    GeometryReader { g in
                        let y = -g.frame(in: .named("cards")).minY
                        Color.clear.onChange(of: y) { _, y in moved(to: y, stack) }
                    }
                }
                .padding(.bottom, below)
            }
            .coordinateSpace(.named("cards"))
            .task {
                if let at {
                    reader.scrollTo(at, anchor: .top)
                    // again once everything has its place
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    if !Task.isCancelled { reader.scrollTo(at, anchor: .top) }
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
                landed = true
            }
        }
        .background(Color(uiColor: .systemBackground))
    }

    private func moved(to y: CGFloat, _ stack: CardStack) {
        guard !periods.isEmpty else { return }
        let i = stack.index(at: y)
        if i != top { top = i }
        // the end of the list may keep the date asked for from reaching the top: it still counts
        if landed, periods.indices.contains(i), at != periods[i].key { at = periods[i].key }
    }

    private func year(_ p: Period) -> String { String(p.key.prefix(Period.year)) }

    private func heading(_ p: Period) -> some View {
        let n = periods.reduce(0) { $0 + (year($1) == year(p) ? $1.count : 0) }
        return HStack(spacing: 10) {
            Theme.label(year(p).isEmpty ? "Undated" : year(p))
            Theme.meta(n.formatted())
        }
        .frame(height: CardStack.heading)
    }

    private func card(_ p: Period) -> some View {
        Button { open(p) } label: {
            ZStack(alignment: .bottomLeading) {
                Color.primary.opacity(0.06)
                    .overlay { RemoteImage(request: app.api?.thumb(p.cover)) }
                    // sharp enough for the whole width; on the road the small one has to do
                    .overlay { if app.route == .home { RemoteImage(request: app.api?.preview(p.cover), placeholder: false) } }
                    .clipped()
                LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .center, endPoint: .bottom)
                VStack(alignment: .leading, spacing: 2) {
                    Text(level == .years ? Period.name(p.key) : Period.monthName(p.key)).font(.custom("Helvetica Neue", size: 20).weight(.bold))
                    Text("\(p.count.formatted()) photo\(p.count == 1 ? "" : "s")").font(.custom("Helvetica Neue", size: 13)).monospacedDigit()
                }
                .foregroundStyle(.white)
                .padding(14)
            }
            .frame(height: level == .years ? 200 : 158)
            .clipped()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(Period.name(p.key)), \(p.count) photos")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("period \(p.key)")
    }
}
