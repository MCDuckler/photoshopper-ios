import SwiftUI

struct RootView: View {
    @EnvironmentObject var model: AppModel
    @State private var notice: String?
    private let heartbeat = Timer.publish(every: 20, on: .main, in: .common).autoconnect()

    var body: some View {
        Group {
            if !model.configured {
                ConnectView(first: true)
            } else {
                VStack(spacing: 0) {
                if model.showUpdateBanner, let r = model.update { UpdateBanner(release: r) }
                TabView(selection: Binding(get: { model.tab }, set: { t in
                    if t == model.tab { model.again(t) } else { model.tab = t }
                })) {
                    LibraryView().tabItem { Label("Library", systemImage: "photo.on.rectangle") }.tag(AppTab.library)
                    AlbumsView().tabItem { Label("Albums", systemImage: "rectangle.stack") }.tag(AppTab.albums)
                    ToSortView().tabItem { Label("To Sort", systemImage: "tray.full") }.tag(AppTab.sort)
                    SearchView().tabItem { Label("Search", systemImage: "magnifyingglass") }.tag(AppTab.search)
                }
                }
            }
        }
        .toast($notice, bottom: 80)
        .sheet(isPresented: $model.showStatus) { StatusView().environmentObject(model) }
        .background { Color.clear.sheet(isPresented: $model.showImport) { ImportHubView().environmentObject(model) } }
        .background { Color.clear.fullScreenCover(item: $model.review) { r in ReviewView(r).environmentObject(model) } }
        .fullScreenCover(item: $model.board) { b in
            Group { if case .feed = b { FeedScreen(b) } else { BoardScreen(b) } }.environmentObject(model)
        }
        .onReceive(NotificationCenter.default.publisher(for: .p3kImported)) { _ in Task { await LibraryStore.shared.sync() } }
        .onReceive(ImportEngine.shared.$notice) { n in
            guard let n else { return }
            notice = n
            ImportEngine.shared.notice = nil
        }
        .task {
            model.startRouting()
            await model.probe()
            LiveEvents.shared.start()
            await Outbox.shared.flush()
            await BoardOutbox.shared.flush()
        }
        .onReceive(heartbeat) { _ in
            Task { await Outbox.shared.flush(); await BoardOutbox.shared.flush() }
            if UIApplication.shared.applicationState == .active { SyncController.shared.resumeIfNeeded() }
        }
        .onReceive(LiveEvents.shared.batches) { b in if b.phone { SyncController.shared.request(.live, after: 2) } }
    }
}

struct LogView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Group {
            List(model.log) { line in
                VStack(alignment: .leading, spacing: 2) {
                    Text(line.text).font(.custom("Helvetica Neue", size: 13))
                        .foregroundStyle(line.level == .error ? Theme.red : .primary)
                    Theme.meta("\(line.level.rawValue) · \(line.date.formatted(date: .abbreviated, time: .shortened))")
                }
            }
            .listStyle(.plain)
            .navigationTitle("Activity")
            .overlay { if model.log.isEmpty { Theme.meta("Nothing yet.") } }
        }
    }
}
