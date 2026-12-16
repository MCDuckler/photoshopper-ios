import SwiftUI

/// Adjust Date & Time for a selection, like Photos: set the first photo's time, every
/// other photo moves by the same amount. Or put the camera's dates back.
struct AdjustDateSheet: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject var lib: LibraryModel
    let ids: [String]
    let done: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var target = Date()
    @State private var busy = false
    @State private var error: String?

    private var photos: [PhotoItem] {
        let set = Set(ids)
        return lib.items.filter { set.contains($0.id) }.sorted { ($0.capture_dt ?? "") < ($1.capture_dt ?? "") }
    }
    private var first: Date? { photos.first?.captureDate }
    private var last: Date? { photos.last?.captureDate }
    private var shift: TimeInterval { first.map { target.timeIntervalSince($0).rounded() } ?? 0 }

    var body: some View {
        NavigationStack {
            Form {
                if let first {
                    Section {
                        LabeledContent("Original", value: first.formatted(date: .abbreviated, time: .standard))
                        DatePicker("Adjusted", selection: $target, displayedComponents: [.date, .hourAndMinute])
                    } footer: {
                        Text(photos.count > 1 ? "The first of \(photos.count) photos. The others move by the same amount." : "")
                    }
                    if shift != 0 {
                        Section("Result") {
                            LabeledContent("Shift", value: Self.describe(shift))
                            LabeledContent("First", value: first.addingTimeInterval(shift).formatted(date: .abbreviated, time: .shortened))
                            if let last, photos.count > 1 {
                                LabeledContent("Last", value: last.addingTimeInterval(shift).formatted(date: .abbreviated, time: .shortened))
                            }
                        }
                    }
                } else {
                    Theme.meta("These photos have no capture date.")
                }
                Section {
                    Button("Revert to the Camera's Dates") { Task { await send(revert: true) } }.disabled(busy)
                }
                if let error { Section { Text(error).foregroundStyle(Theme.red) } }
            }
            .navigationTitle("Adjust Date & Time")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Adjust") { Task { await send(revert: false) } }.disabled(busy || shift == 0)
                }
            }
            .onAppear { target = first ?? Date() }
        }
        .presentationDetents([.medium, .large])
    }

    static func describe(_ s: TimeInterval) -> String {
        let f = DateComponentsFormatter()
        f.allowedUnits = [.year, .day, .hour, .minute, .second]
        f.unitsStyle = .abbreviated
        f.maximumUnitCount = 3
        return (s < 0 ? "−" : "+") + (f.string(from: abs(s)) ?? "\(Int(s)) s")
    }

    private func send(revert: Bool) async {
        guard let api = app.api else { return }
        busy = true
        defer { busy = false }
        do {
            try await api.adjustDates(ids, shift: revert ? nil : Int(shift), revert: revert)
            if let fresh = try? await api.items(ids) { lib.patch(fresh) }
            done(revert ? "Dates reverted" : "Dates adjusted")
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

extension API {
    func adjustDates(_ ids: [String], shift: Int?, revert: Bool) async throws {
        var o: [String: Any] = ["photo_ids": ids, "revert": revert]
        if let shift { o["shift_seconds"] = shift }
        let body = (try? JSONSerialization.data(withJSONObject: o)) ?? Data()
        _ = try await send(request("/api/photos/dates", method: "POST", body: body, timeout: 60))
    }
}

/// From / to for the library search.
struct DateRangeSheet: View {
    @Binding var search: LibrarySearch
    @Environment(\.dismiss) private var dismiss
    @State private var useFrom = false
    @State private var useTo = false
    @State private var from = Date()
    @State private var to = Date()

    var body: some View {
        NavigationStack {
            Form {
                Toggle("From", isOn: $useFrom)
                if useFrom { DatePicker("From", selection: $from, displayedComponents: .date).datePickerStyle(.graphical) }
                Toggle("To", isOn: $useTo)
                if useTo { DatePicker("To", selection: $to, displayedComponents: .date).datePickerStyle(.graphical) }
            }
            .navigationTitle("Dates")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Apply") {
                        search.from = useFrom ? from : nil
                        search.to = useTo ? to : nil
                        dismiss()
                    }
                }
            }
            .onAppear {
                useFrom = search.from != nil; useTo = search.to != nil
                from = search.from ?? Date(); to = search.to ?? Date()
            }
        }
        .presentationDetents([.large])
    }
}
