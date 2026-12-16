import Foundation
import UIKit
import ImageCaptureCore

/// Card readers and cameras plugged into the iPad / iPhone (USB-C or Lightning), through
/// ImageCaptureCore: files are listed with thumbnails and read in place, nothing is
/// copied until an import stages it.
@MainActor
final class CameraBrowser: NSObject, ObservableObject, ICDeviceBrowserDelegate {
    static let shared = CameraBrowser()

    @Published private(set) var sources: [CameraSource] = []
    @Published private(set) var authorized = false
    @Published private(set) var denied = false
    private let browser = ICDeviceBrowser()
    private var started = false

    override init() {
        super.init()
        browser.delegate = self
        authorized = browser.contentsAuthorizationStatus() == .authorized
        if authorized { start() }
    }

    /// Asks for access to connected cameras the first time, then watches for them.
    func requestAndStart() async {
        if !authorized {
            let status: ICAuthorizationStatus = await withCheckedContinuation { c in
                browser.requestContentsAuthorization { c.resume(returning: $0) }
            }
            authorized = status == .authorized
            denied = status == .denied || status == .restricted
        }
        if authorized { start() }
    }

    private func start() {
        guard !started else { return }
        started = true
        browser.start()
    }

    /// Deleting from the card needs control authorisation on top.
    func requestControl() async -> Bool {
        if browser.controlAuthorizationStatus() == .authorized { return true }
        let status: ICAuthorizationStatus = await withCheckedContinuation { c in
            browser.requestControlAuthorization { c.resume(returning: $0) }
        }
        return status == .authorized
    }

    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard let cam = device as? ICCameraDevice else { return }
        Task { @MainActor in
            guard !self.sources.contains(where: { $0.device === cam }) else { return }
            self.sources.append(CameraSource(device: cam))
        }
    }

    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        Task { @MainActor in self.sources.removeAll { $0.device === device } }
    }
}

@MainActor
final class CameraSource: NSObject, ImportSource, ICCameraDeviceDelegate {
    let device: ICCameraDevice
    private var ready: CheckedContinuation<Void, Error>?
    private var isReady = false
    private var byID: [String: ICCameraFile] = [:]
    private var removed = 0

    init(device: ICCameraDevice) {
        self.device = device
        super.init()
        device.delegate = self
    }

    var sourceID: String { "camera:" + (device.name ?? "card") + ":" + (device.uuidString ?? "") }
    var title: String { device.name ?? "Card" }
    var symbol: String { (device.name ?? "").lowercased().contains("card") ? "sdcard" : "camera" }
    /// Read-only cards / cameras refuse the delete; the result says so.
    var canDelete: Bool { true }

    private func open() async throws {
        if isReady { return }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            ready = c
            device.requestOpenSession()
        }
    }

    func scan(progress: @escaping @MainActor (Int) -> Void) async throws -> [ImportCandidate] {
        try await open()
        var out: [ImportCandidate] = []
        for item in device.mediaFiles ?? [] {
            guard let f = item as? ICCameraFile, let name = f.name, name.lowercased().hasSuffix(".arw") else { continue }
            let id = "\(name):\(f.fileSize)"
            byID[id] = f
            let when = f.exifCreationDate ?? f.creationDate
            out.append(ImportCandidate(id: id, name: name, size: Int64(f.fileSize),
                                       captureDT: when.map(ExifDate.string), mtime: f.modificationDate?.timeIntervalSince1970))
            if out.count % 25 == 0 { progress(out.count) }
        }
        progress(out.count)
        return out
    }

    private func file(_ c: ImportCandidate) throws -> ICCameraFile {
        guard let f = byID[c.id] else { throw ImportSourceError.gone(title) }
        return f
    }

    private func read(_ f: ICCameraFile, _ offset: Int64, _ length: Int64) async throws -> Data {
        try await withCheckedThrowingContinuation { c in
            f.requestReadData(atOffset: off_t(offset), length: off_t(length)) { data, err in
                if let data { c.resume(returning: data) } else { c.resume(throwing: err ?? ImportSourceError.failed("read failed")) }
            }
        }
    }

    func fingerprint(_ c: ImportCandidate) async throws -> String {
        let f = try file(c)
        var parts: [Data] = []
        for (off, len) in ImportFingerprint.ranges(size: c.size) { parts.append(try await read(f, off, len)) }
        return ImportFingerprint.make(size: c.size, parts: parts)
    }

    func thumbnail(_ c: ImportCandidate) async -> UIImage? {
        guard let f = try? file(c) else { return nil }
        let data: Data? = await withCheckedContinuation { cont in
            f.requestThumbnailData(options: [:]) { d, _ in cont.resume(returning: d) }
        }
        return data.flatMap(UIImage.init(data:))
    }

    /// Downloads into a scratch folder next to `dest`, hashes, then moves it into place.
    func stage(_ c: ImportCandidate, to dest: URL) async throws -> String {
        let f = try file(c)
        let dir = dest.deletingLastPathComponent().appendingPathComponent("dl-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let name: String = try await withCheckedThrowingContinuation { cont in
            _ = f.requestDownload(options: [.downloadsDirectoryURL: dir, .overwrite: true]) { name, err in
                if let name { cont.resume(returning: name) } else { cont.resume(throwing: err ?? ImportSourceError.failed("download failed")) }
            }
        }
        let got = dir.appendingPathComponent(name)
        let sha = try await Task.detached { try StreamHash.sha256(of: got) }.value
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: got, to: dest)
        return sha
    }

    func sha256(_ c: ImportCandidate) async throws -> String {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("hash-\(UUID().uuidString).ARW")
        defer { try? FileManager.default.removeItem(at: tmp) }
        return try await stage(c, to: tmp)
    }

    func delete(_ cs: [ImportCandidate]) async throws -> Int {
        guard await CameraBrowser.shared.requestControl() else { throw ImportSourceError.failed("No permission to change the card") }
        let files = cs.compactMap { byID[$0.id] }
        guard !files.isEmpty else { return 0 }
        removed = 0
        device.requestDeleteFiles(files)
        // Removals arrive as delegate callbacks; wait until they stop.
        var last = -1
        for _ in 0..<120 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if removed == files.count || (removed == last && removed > 0) { break }
            last = removed
        }
        for c in cs { byID[c.id] = nil }
        return removed
    }

    // MARK: ICCameraDeviceDelegate

    nonisolated func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        Task { @MainActor in
            self.isReady = true
            self.ready?.resume()
            self.ready = nil
        }
    }

    nonisolated func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        guard let error else { return }
        Task { @MainActor in
            self.ready?.resume(throwing: error)
            self.ready = nil
        }
    }

    nonisolated func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {
        Task { @MainActor in self.isReady = false }
    }

    nonisolated func didRemove(_ device: ICDevice) {
        Task { @MainActor in self.isReady = false }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {}

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
        Task { @MainActor in self.removed += items.count }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    nonisolated func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    nonisolated func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}
    nonisolated func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {}
}
