import AgentRuntime
import Foundation
import Orchestration
import Security

/// Where the secrets of VPN profiles are kept, by profile id: never in the app's database.
struct VpnSecrets: Sendable {
    let read: @Sendable (String) -> VpnSecret?
    /// Keeps the secret (nil removes it); false when it couldn't.
    let write: @Sendable (String, VpnSecret?) -> Bool

    /// Kept only while the process lives: tests.
    static func memory() -> VpnSecrets {
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var secrets: [String: VpnSecret] = [:]
        }
        let box = Box()
        return VpnSecrets(read: { id in box.lock.withLock { box.secrets[id] } },
                          write: { id, secret in box.lock.withLock { box.secrets[id] = secret }; return true })
    }

    private static func item(service: String, id: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: id]
    }

    /// One generic password of the macOS Keychain per profile, under `service`, its account the
    /// profile's id: readable after the first unlock, never synced or restored to another device.
    static func keychain(service: String) -> VpnSecrets {
        VpnSecrets(read: { id in
            var found: CFTypeRef?
            // Never a dialog: a secret that needs one counts as missing, and the profile asks again.
            SecKeychainSetUserInteractionAllowed(false)
            defer { SecKeychainSetUserInteractionAllowed(true) }
            let query = item(service: service, id: id).merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 }
            guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
            return try? JSONDecoder().decode(VpnSecret.self, from: data)
        }, write: { id, secret in
            let removed = SecItemDelete(item(service: service, id: id) as CFDictionary)
            guard let secret, let data = try? JSONEncoder().encode(secret) else { return removed == errSecSuccess || removed == errSecItemNotFound }
            let new = item(service: service, id: id).merging([kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 }
            return SecItemAdd(new as CFDictionary, nil) == errSecSuccess
        })
    }

    /// A file per profile that only its owner reads, in `folder`.
    static func file(_ folder: URL) -> VpnSecrets {
        @Sendable func location(_ id: String) -> URL? { id.isEmpty || id.contains("/") ? nil : folder.appendingPathComponent(id + ".json") }
        return VpnSecrets(read: { id in
            guard let url = location(id), let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(VpnSecret.self, from: data)
        }, write: { id, secret in
            guard let url = location(id) else { return false }
            try? FileManager.default.removeItem(at: url)
            guard let secret else { return true }
            guard let data = try? JSONEncoder().encode(secret) else { return false }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
        })
    }

    /// This data folder's own Keychain items when the app is signed with an identity; a folder
    /// beside the database otherwise, as the account's token is kept (see `TokenVault.standard`).
    static var standard: VpnSecrets {
        TokenVault.isSignedWithAnIdentity
            ? keychain(service: "AgentBoard vpn (\(DataFolder.url.path))")
            : file(DataFolder.url.appendingPathComponent("vpn-secrets"))
    }
}
