import SwiftUI
import BackgroundTasks

/// Only for the background upload session: iOS relaunches the app to report chunk uploads.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        if identifier == BackgroundExports.identifier {
            Task { @MainActor in
                BackgroundExports.shared.backgroundCompletion = completionHandler
                BackgroundExports.shared.wake()
            }
            return
        }
        guard identifier == UploadTransport.identifier else { completionHandler(); return }
        Task { @MainActor in ImportEngine.shared.transport.backgroundCompletion = completionHandler }
    }
}

@main
struct Photoshopper3000App: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared
    @Environment(\.scenePhase) private var phase

    init() {
        BackgroundSync.register()
        SyncController.registerContinued()
        Task { @MainActor in _ = ImportEngine.shared }
        Task { @MainActor in await LibraryStore.shared.open() }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .tint(Theme.red)
                .onOpenURL { url in
                    // p3k://remote?url=…&token=… (from `p3k-gate device add NAME --qr`, or a link)
                    Task { _ = await model.connect(qr: url.absoluteString) }
                }
        }
        .onChange(of: phase) { _, new in
            switch new {
            case .active:
                LiveEvents.shared.start()
                Task { await model.probe(); SyncController.shared.resumeIfNeeded(opened: true) }
                Task { await model.checkForUpdate() }
                Task { await Outbox.shared.flush(); await BoardOutbox.shared.flush(); await LibraryStore.shared.sync(verify: true) }
            case .background:
                LiveEvents.shared.stop()
                BackgroundSync.schedule()
            default:
                break
            }
        }
    }
}
