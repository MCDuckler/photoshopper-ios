import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @State private var background = Settings.backgroundSync
    @State private var wifiOnly = Settings.wifiOnly
    @State private var album = Settings.albumName
    @State private var importCellular = Settings.importCellular
    @State private var stagingGB = Settings.importStagingGB
    @State private var rescanText: String?
    @State private var confirmReset = false
    @AppStorage("reviewKeepRating") private var keepRating = 5
    @AppStorage("reviewHaptics") private var haptics = true
    @AppStorage("reviewEffects") private var effects = true

    private var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b))"
    }

    var body: some View {
        Form {
            Section("Server") {
                NavigationLink { ConnectView() } label: {
                    VStack(alignment: .leading) {
                        Text(model.serverURL.isEmpty ? "Not set" : model.serverURL)
                        Theme.meta(model.route == .home ? "Connected" : "Not on this network")
                    }
                }
            }
            Section {
                NavigationLink { RemoteView() } label: {
                    VStack(alignment: .leading) {
                        Text(model.remoteURL.isEmpty ? "Not set" : model.remoteURL)
                        Theme.meta(model.remoteRefused ? "Token refused — set a new one"
                                   : model.route == .remote ? "In use" : model.remoteURL.isEmpty ? "Reach the library from anywhere" : "Used when the server isn't on this network")
                    }
                }
            } header: { Text("Away from home") }
            Section {
                Picker("Swipe right gives", selection: $keepRating) {
                    ForEach((1...5).reversed(), id: \.self) { Text(String(repeating: "★", count: $0)).tag($0) }
                }
                Toggle("Haptics", isOn: $haptics)
                Toggle("Stars and confetti", isOn: $effects)
            } header: { Text("Sorting") } footer: {
                Text("Swipe left rejects, up skips. Press and hold a photo to drop it into an album.")
            }
            Section {
                Toggle("Sync in the background", isOn: $background)
                    .onChange(of: background) { _, v in Settings.backgroundSync = v; BackgroundSync.schedule() }
                Toggle("Only on Wi-Fi", isOn: $wifiOnly)
                    .onChange(of: wifiOnly) { _, v in Settings.wifiOnly = v }
            } header: { Text("Background") } footer: {
                Text("iOS decides when background syncs run — usually overnight on the charger. A sync you leave halfway goes on downloading. Opening the app always syncs.")
            }
            Section {
                Toggle("Use cellular data", isOn: $importCellular)
                    .onChange(of: importCellular) { _, v in Settings.importCellular = v }
                Stepper("Copy ahead: \(stagingGB) GB", value: $stagingGB, in: 1...32)
                    .onChange(of: stagingGB) { _, v in Settings.importStagingGB = v }
            } header: { Text("Import") } footer: {
                Text("Imports copy photos off the card into the app, then upload them in the background. Copy ahead is how much may wait on this device at once; the card can be removed as soon as everything is copied.")
            }
            Section {
                TextField("Album name", text: $album)
                    .onSubmit { let t = album.trimmingCharacters(in: .whitespaces); if !t.isEmpty { Settings.albumName = t } }
                Button("Find duplicates") { Task { await rescan() } }
                if let rescanText { Theme.meta(rescanText) }
            } header: { Text("Photos") } footer: {
                Text("Every sync checks the album for copies it doesn't know. This looks through the whole Photos library, too. iOS asks before anything is deleted.")
            }
            Section {
                Button("Forget what was synced", role: .destructive) { confirmReset = true }
            } footer: { Text("Nothing is deleted from Photos. The next sync reads the album again to find out what is there.") }
            UpdateSection()
            Section("About") {
                LabeledContent("Device", value: ClientID.value)
                Link("Source on GitHub", destination: URL(string: "https://github.com/MCDuckler/photoshopper-ios")!)
            }
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Forget the sync record?", isPresented: $confirmReset) {
            Button("Forget", role: .destructive) { SyncStore.shared.removeAll(); Settings.searchedPhotos = false; model.append(.info, "Sync record cleared") }
        }
    }

    private func rescan() async {
        rescanText = "Looking…"
        await SyncController.shared.searchForDuplicates()
        let left = SyncController.shared.oldCopies
        rescanText = !Settings.searchedPhotos ? SyncController.shared.outcome.message
            : left > 0 ? "\(left) duplicate or deselected photo\(left == 1 ? "" : "s") kept in Photos." : "No duplicates."
    }
}
