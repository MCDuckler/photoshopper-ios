import SwiftUI

struct RootView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var outbox = Outbox.shared
    @ObservedObject private var boardOutbox = BoardOutbox.shared
    @State private var openPhotos = 0
    private let heartbeat = Timer.publish(every: 20, on: .main, in: .common).autoconnect()

    var body: some View {
        Group {
            if !model.configured {
                ConnectView(first: true)
            } else {
                VStack(spacing: 0) {
                if model.showUpdateBanner, let r = model.update { UpdateBanner(release: r) }
                TabView(selection: $model.tab) {
                    LibraryView().tabItem { Label("Library", systemImage: "photo.on.rectangle") }.tag(AppTab.library)
                    BoardsView().tabItem { Label("Boards", systemImage: "square.on.square.dashed") }.tag(AppTab.boards)
                    ReviewView().tabItem { Label("Review", systemImage: "rectangle.stack") }.tag(AppTab.review)
                    HomeView().tabItem { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }.tag(AppTab.sync)
                        .badge(outbox.pending + boardOutbox.pending + openPhotos)
                    SettingsView().tabItem { Label("Settings", systemImage: "gearshape") }.tag(AppTab.settings)
                }
                }
            }
        }
        .fullScreenCover(item: $model.board) { b in BoardScreen(b).environmentObject(model) }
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
        // only the number: observing the controller here would redraw every tab with each progress tick
        .onReceive(SyncController.shared.$counts) { c in
            let n = c.waiting + c.failed
            if n != openPhotos { openPhotos = n }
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
