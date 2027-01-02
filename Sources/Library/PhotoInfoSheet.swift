import SwiftUI

/// Info for one photo: shot details, film, caption and keywords (editable; saved to the
/// server, which tells the other clients).
struct PhotoInfoSheet: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject var lib: LibraryModel
    let id: String
    @Environment(\.dismiss) private var dismiss
    @State private var caption = ""
    @State private var keywords: [String] = []
    @State private var newKeyword = ""
    @State private var known: [String] = []
    @State private var saving = false
    @ObservedObject private var people = PeopleStore.shared
    @State private var faces: [FaceAt] = []
    @State private var naming: Person?
    @State private var error: String?

    private var item: PhotoItem? { lib.photo(id) }

    var body: some View {
        NavigationStack {
            Form {
                if let p = item {
                    Section {
                        LabeledContent("File", value: p.filename ?? p.id)
                        if let d = p.captureDate { LabeledContent("Taken", value: d.formatted(date: .long, time: .shortened)) }
                        if let c = p.camera { LabeledContent("Camera", value: c) }
                        if let l = p.lens { LabeledContent("Lens", value: l) }
                        if !shot(p).isEmpty { LabeledContent("Exposure", value: shot(p)) }
                        if let w = p.w, let h = p.h { LabeledContent("Size", value: "\(w) × \(h)") }
                    }
                    Section {
                        LabeledContent("Rating", value: p.rating < 0 ? "Rejected" : p.rating == 0 ? "—" : String(repeating: "★", count: p.rating))
                        LabeledContent("Film", value: p.film.map { FilmCatalog.shared.label($0) } ?? (p.has_edit ? "No film" : "Not edited"))
                        if p.isFavorite { Label("Favourite", systemImage: "heart.fill").foregroundStyle(Theme.red) }
                    }
                    if !familiar(faces).isEmpty {
                        Section("People") {
                            ForEach(familiar(faces)) { f in
                                Button { naming = f.person.flatMap { people[$0] } } label: {
                                    HStack(spacing: 12) {
                                        FaceImage(face: f.id, size: 34)
                                        let name = f.person.flatMap { people[$0]?.name }
                                        Text(name ?? "Add name…").foregroundStyle(name == nil ? Theme.red : .primary)
                                    }
                                }
                            }
                        }
                    }
                    Section("Caption") {
                        TextField("Add a caption", text: $caption, axis: .vertical).lineLimit(1...5)
                    }
                    Section("Keywords") {
                        if !keywords.isEmpty {
                            FlowChips(items: keywords) { k in keywords.removeAll { $0 == k } }
                        }
                        HStack {
                            TextField("Add keyword", text: $newKeyword)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .onSubmit(addKeyword)
                            Button("Add", action: addKeyword).disabled(newKeyword.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                        let hint = suggestions
                        if !hint.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(hint, id: \.self) { k in
                                        Button(k) { newKeyword = k; addKeyword() }
                                            .font(.custom("Helvetica Neue", size: 12)).buttonStyle(.bordered)
                                    }
                                }
                            }
                        }
                    }
                    if let error { Section { Text(error).foregroundStyle(Theme.red) } }
                } else {
                    Theme.meta("This photo is no longer in the list.")
                }
            }
            .navigationTitle("Info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(saving ? "Saving…" : "Done") { Task { await save() } }.disabled(saving)
                }
            }
            .onAppear {
                caption = item?.caption ?? ""
                keywords = item?.keywords ?? []
            }
            .task { known = (try? await app.api?.keywords()) ?? [] }
            .task { faces = (try? await app.api?.faces(id)) ?? [] }
            .sheet(item: $naming) { p in
                NamePersonSheet(person: p) { _ in Task { faces = (try? await app.api?.faces(id)) ?? faces } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// Strangers in the background are no news.
    private func familiar(_ f: [FaceAt]) -> [FaceAt] { f.filter { $0.person.flatMap { people[$0] }?.hidden == false } }

    private var suggestions: [String] {
        let q = newKeyword.trimmingCharacters(in: .whitespaces).lowercased()
        return known.filter { !keywords.contains($0) && (q.isEmpty || $0.lowercased().hasPrefix(q)) }.prefix(12).map { $0 }
    }

    private func shot(_ p: PhotoItem) -> String {
        var parts: [String] = []
        if let f = p.focal_mm { parts.append("\(Int(f.rounded())) mm") }
        if let n = p.fnumber { parts.append(String(format: "ƒ/%g", n)) }
        if let e = p.exposure, !e.isEmpty { parts.append(e.hasSuffix("s") ? e : e + " s") }
        if let i = p.iso { parts.append("ISO \(i)") }
        return parts.joined(separator: " · ")
    }

    private func addKeyword() {
        let k = newKeyword.trimmingCharacters(in: .whitespaces)
        guard !k.isEmpty, !keywords.contains(k) else { newKeyword = ""; return }
        keywords.append(k)
        newKeyword = ""
    }

    private func save() async {
        guard let p = item, let api = app.api else { dismiss(); return }
        let old = Set(p.keywords ?? []), now = Set(keywords)
        let cap = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        let capChanged = cap != (p.caption ?? "")
        guard capChanged || old != now else { dismiss(); return }
        saving = true
        defer { saving = false }
        do {
            try await api.setMeta([p.id], caption: capChanged ? cap : nil,
                                  add: Array(now.subtracting(old)), remove: Array(old.subtracting(now)))
            var n = p
            n.caption = cap.isEmpty ? nil : cap
            n.keywords = keywords
            lib.patch([n])
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

/// Removable chips that wrap.
struct FlowChips: View {
    let items: [String]
    let remove: (String) -> Void

    var body: some View {
        WrapLayout(spacing: 6) {
            ForEach(items, id: \.self) { k in
                Button { remove(k) } label: {
                    HStack(spacing: 4) {
                        Text(k)
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                    }
                    .font(.custom("Helvetica Neue", size: 12))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Theme.red.opacity(0.12), in: Capsule())
                    .foregroundStyle(Theme.red)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// Left-to-right, wrapping to new lines.
struct WrapLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, maxX: CGFloat = 0
        for s in subviews {
            let z = s.sizeThatFits(.unspecified)
            if x > 0 && x + z.width > w { y += line + spacing; x = 0; line = 0 }
            x += z.width + spacing
            line = max(line, z.height)
            maxX = max(maxX, x - spacing)
        }
        return CGSize(width: min(maxX, w), height: y + line)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, line: CGFloat = 0
        for s in subviews {
            let z = s.sizeThatFits(.unspecified)
            if x > bounds.minX && x + z.width > bounds.maxX { y += line + spacing; x = bounds.minX; line = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(z))
            x += z.width + spacing
            line = max(line, z.height)
        }
    }
}
