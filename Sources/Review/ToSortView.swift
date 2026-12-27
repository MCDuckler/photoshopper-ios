import SwiftUI

/// The To Sort tab: days with unrated photos, and how far each has come. A day opens the deck.
struct ToSortView: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject private var shelf = LibraryShelf.shared
    @ObservedObject private var store = LibraryStore.shared
    /// The day sorted last.
    @AppStorage("sortDay") private var last = ""

    var body: some View {
        let first = shelf.days.first { $0.key == last } ?? shelf.days.first
        ScrollView {
            LazyVStack(spacing: 0) {
                if let first { hero(first).padding(.bottom, 8) }
                ForEach(shelf.days) { d in
                    if d.key != first?.key {
                        Button { open(d) } label: { row(d) }.buttonStyle(.plain)
                        Hairline()
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 20)
        }
        .refreshable { await store.sync(verify: true) }
        .overlay {
            if !shelf.ready { ProgressView() } else if shelf.days.isEmpty {
                VStack(spacing: 12) {
                    Star().fill(Theme.red).frame(width: 28, height: 28)
                    Theme.meta("Every RAW photo is rated.")
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            ScreenHeader(title: "To Sort", sub: shelf.ready ? "\(shelf.unrated.formatted()) unrated RAW photo\(shelf.unrated == 1 ? "" : "s")" : "Loading…").background(.bar)
        }
    }

    private func open(_ d: SortDay) { app.startReview(ReviewRequest(scope: .all, filter: .unrated, day: d.key)) }

    private func hero(_ d: SortDay) -> some View {
        Button { open(d) } label: {
            ZStack(alignment: .bottomLeading) {
                Color.primary.opacity(0.06)
                    .overlay { RemoteImage(request: app.api?.thumb(d.cover)) }
                    .overlay { if app.route == .home { RemoteImage(request: app.api?.preview(d.cover), placeholder: false) } }
                    .clipped()
                LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .center, endPoint: .bottom)
                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Period.name(d.key)).font(.custom("Helvetica Neue", size: 20).weight(.bold)).lineLimit(1).minimumScaleFactor(0.7)
                        Text("\(d.left.formatted()) of \(d.total.formatted()) left").font(.custom("Helvetica Neue", size: 13)).monospacedDigit()
                    }
                    .foregroundStyle(.white)
                    Spacer()
                    Text(d.key == last || d.left < d.total ? "Continue" : "Start").font(.custom("Helvetica Neue", size: 14).weight(.bold))
                        .padding(.horizontal, 18).padding(.vertical, 13)
                        .background(Theme.red).foregroundStyle(.white)
                }
                .padding(14)
            }
            .frame(height: 190)
            .clipped()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(Period.name(d.key)), \(d.left) of \(d.total) left")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("sort first")
    }

    private func row(_ d: SortDay) -> some View {
        HStack(spacing: 12) {
            RemoteImage(request: app.api?.thumb(d.cover)).frame(width: 54, height: 54).clipped()
            VStack(alignment: .leading, spacing: 2) {
                Text(Period.name(d.key)).font(.custom("Helvetica Neue", size: 15).weight(.bold)).lineLimit(1)
                Text(d.album ?? "No album").font(.custom("Helvetica Neue", size: 12)).foregroundStyle(.secondary).lineLimit(1)
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Rectangle().fill(Theme.hair)
                        Rectangle().fill(Theme.red).frame(width: g.size.width * d.done)
                    }
                }
                .frame(height: 3)
                .padding(.top, 3)
            }
            Spacer(minLength: 8)
            Text(d.left.formatted()).font(.custom("Helvetica Neue", size: 14).weight(.bold)).monospacedDigit()
            Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
        }
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(Period.name(d.key)), \(d.album ?? "no album"), \(d.left) of \(d.total) left")
        .accessibilityAddTraits(.isButton)
    }
}
