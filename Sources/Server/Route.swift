import Foundation
import Network
import Security

/// Which way requests go right now.
enum RouteKind: String {
    case home, remote, offline

    var label: String {
        switch self {
        case .home: return "Home"
        case .remote: return "Remote"
        case .offline: return "Offline"
        }
    }
}

/// The live base URL + token every `API.live` request reads at send time, so a model
/// holding an API keeps working when the phone walks out of the house.
final class Route: @unchecked Sendable {
    static let shared = Route()
    private let lock = NSLock()
    private var base: URL?
    private var token: String?
    private(set) var kind: RouteKind = .offline

    var current: (URL, String?)? {
        lock.lock(); defer { lock.unlock() }
        return base.map { ($0, token) }
    }

    func set(_ base: URL?, token: String?, kind: RouteKind) {
        lock.lock(); defer { lock.unlock() }
        self.base = base
        self.token = token
        self.kind = kind
    }
}

/// Generic-password items for the tokens (not UserDefaults: those end up in backups).
enum Keychain {
    private static let service = "dance.duckduck.p3k"

    static func get(_ key: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: key, kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func set(_ key: String, _ value: String?) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: key]
        SecItemDelete(q as CFDictionary)
        guard let value, !value.isEmpty else { return }
        var add = q
        add[kSecValueData as String] = Data(value.utf8)
        // readable by background uploads/sync after the first unlock
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}

/// Re-probes the route when the network changes (Wi-Fi ↔ cellular, joining home Wi-Fi).
final class PathWatch: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private var last: String?

    init(onChange: @escaping @Sendable () -> Void) {
        monitor.pathUpdateHandler = { [weak self] p in
            let sig = "\(p.status)|\(p.availableInterfaces.map(\.name).joined(separator: ","))"
            guard let self, sig != self.last else { return }
            let first = self.last == nil
            self.last = sig
            if !first { onChange() }
        }
        monitor.start(queue: DispatchQueue(label: "p3k.path"))
    }
}
