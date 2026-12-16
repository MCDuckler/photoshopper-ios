import SwiftUI
import VisionKit

/// Where the app goes when the home server isn't on this network: the gate URL and a
/// device token (`p3k-gate device add NAME`, or its `--qr`).
struct RemoteView: View {
    @EnvironmentObject var model: AppModel
    @State private var url = ""
    @State private var token = ""
    @State private var busy = false
    @State private var message: String?
    @State private var scanning = false
    @State private var confirmForget = false

    var body: some View {
        Form {
            Section {
                Theme.meta("At home the app talks to the server directly. Elsewhere it goes through your remote address, signed in with a device token. Switching is automatic.")
                    .listRowSeparator(.hidden)
            }
            Section("Remote address") {
                TextField("https://…", text: $url)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Device token (p3kd_…)", text: $token)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button(busy ? "Checking…" : "Save and test") { Task { await save() } }
                    .disabled(url.isEmpty || token.isEmpty || busy)
                if DataScannerViewController.isSupported {
                    Button("Scan QR code") { scanning = true }
                }
            }
            Section {
                HStack { Text("Now using"); Spacer(); RouteBadge() }
                Button("Check again") { Task { busy = true; await model.probe(); busy = false } }.disabled(busy)
            }
            if let message { Section { Text(message).foregroundStyle(model.remoteRefused ? Theme.red : .primary) } }
            if !model.remoteURL.isEmpty {
                Section {
                    Button("Forget remote", role: .destructive) { confirmForget = true }
                }
            }
        }
        .navigationTitle("Away from home")
        .onAppear {
            url = model.remoteURL
            token = model.remoteToken
            if model.remoteRefused { message = "The gate refused this token. Make a new one with p3k-gate device add." }
        }
        .confirmationDialog("Forget the remote address and token?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget", role: .destructive) { model.forgetRemote(); url = ""; token = "" }
        }
        .sheet(isPresented: $scanning) {
            QRScanner { code in
                scanning = false
                Task {
                    busy = true
                    message = await model.connect(qr: code) ? "Remote saved." : "That isn't a remote code (p3k://remote…), or it didn't work."
                    url = model.remoteURL
                    token = model.remoteToken
                    busy = false
                }
            }
        }
    }

    private func save() async {
        busy = true
        defer { busy = false }
        message = await model.setRemote(url: url, token: token)
            ? "Remote saved."
            : model.remoteRefused ? "Token refused." : "Could not reach that address with this token (see the log)."
        if model.remoteURL == url.trimmingCharacters(in: .whitespaces) { token = model.remoteToken }
    }
}

/// Home · Remote · Offline, with a dot.
struct RouteBadge: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Theme.meta(model.route.label)
        }
    }

    private var color: Color {
        switch model.route {
        case .home: return .green
        case .remote: return .blue
        case .offline: return Theme.red
        }
    }
}
