#if os(iOS) || os(macOS)
import Foundation
import Security

/// A remote (another Mac's `pocketdj` tool) that may drive playback here.
struct StreamRemotePairedClient: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var key: Data
    var pairedAt: Double
}

/// This device's remote identity and its paired remotes. One Keychain item: this device only,
/// readable after the first unlock (a locked phone keeps answering), never synced or backed up elsewhere.
struct RemoteControlStore {
    struct Document: Codable, Equatable {
        var serverId = UUID().uuidString
        var clients: [StreamRemotePairedClient] = []
    }

    /// Test seam: an unsigned simulator host has no Keychain.
    final class Memory { var data: Data?; var failWrites = false; init() {} }
    var memory: Memory?
    var service = "com.levi.pocketdj.remote"
    private let account = "paired-remotes"

    private func query(dataProtection: Bool) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service, kSecAttrAccount as String: account]
        #if os(macOS)
        if dataProtection { q[kSecUseDataProtectionKeychain as String] = true }
        #endif
        return q
    }

    private var flavors: [Bool] {
        #if os(macOS)
        return [true, false]
        #else
        return [true]
        #endif
    }

    /// nil: the item exists but cannot be read now (before the first unlock). Never treat that as empty.
    func load() -> Document? {
        let data: Data?
        if let memory { data = memory.data } else {
            var hit: Data?
            for f in flavors {
                var q = query(dataProtection: f)
                q[kSecReturnData as String] = true
                var out: CFTypeRef?
                let s = SecItemCopyMatching(q as CFDictionary, &out)
                if s == errSecSuccess { hit = out as? Data; break }
                if s != errSecItemNotFound, s != errSecMissingEntitlement { return nil }
            }
            data = hit
        }
        guard let data else { return Document() }
        return try? JSONDecoder().decode(Document.self, from: data)
    }

    func save(_ doc: Document) -> Bool {
        guard let data = try? JSONEncoder().encode(doc) else { return false }
        if let memory {
            if memory.failWrites { return false }
            memory.data = data
            return true
        }
        for f in flavors {
            let q = query(dataProtection: f)
            if SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecSuccess { return true }
            var add = q
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            if SecItemAdd(add as CFDictionary, nil) == errSecSuccess { return true }
        }
        return false
    }
}
#endif
