// Keychain-backed identity and pairing stores. The SecItem API is the same on macOS and iOS, so both apps use this file.
// Items are readable after the first unlock, so the phone can reconnect while locked. Keys and pairing codes are never logged.
import CryptoKit
import Foundation
import Security

public enum KeychainError: Error {
    case status(OSStatus)
    case corrupt
}

private enum KeychainItem {
    static let identityService = "com.hasslefree.iphoneaudio.identity"
    static let pairingService = "com.hasslefree.iphoneaudio.pairings"

    static func query(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func read(service: String, account: String) throws -> Data? {
        var q = query(service: service, account: account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let st = SecItemCopyMatching(q as CFDictionary, &out)
        if st == errSecItemNotFound { return nil }
        guard st == errSecSuccess else { throw KeychainError.status(st) }
        guard let d = out as? Data else { throw KeychainError.corrupt }
        return d
    }

    static func write(service: String, account: String, data: Data) throws {
        var q = query(service: service, account: account)
        let attrs: [String: Any] = [kSecValueData as String: data]
        let st = SecItemUpdate(q as CFDictionary, attrs as CFDictionary)
        if st == errSecSuccess { return }
        guard st == errSecItemNotFound else { throw KeychainError.status(st) }
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let add = SecItemAdd(q as CFDictionary, nil)
        guard add == errSecSuccess else { throw KeychainError.status(add) }
    }
}

/// The device's long-term Curve25519 key. Created on first use, never leaves the Keychain.
public final class KeychainIdentityStore: IdentityStore {
    private let account = "identity-v2"
    public init() {}

    public func identity() throws -> X25519Private {
        if let raw = try KeychainItem.read(service: KeychainItem.identityService, account: account) {
            guard let key = try? X25519Private(rawRepresentation: raw) else { throw KeychainError.corrupt }
            return key
        }
        let key = X25519Private()
        try KeychainItem.write(service: KeychainItem.identityService, account: account,
                               data: key.rawRepresentation)
        return key
    }
}

/// Paired devices as one JSON array in the Keychain (public keys and names only; no secrets).
public final class KeychainPairingStore: PairingStore {
    private let account = "peers"
    private let lock = NSLock()
    public init() {}

    private func load() -> [PairedPeer] {
        guard let d = try? KeychainItem.read(service: KeychainItem.pairingService, account: account),
              let peers = try? JSONDecoder().decode([PairedPeer].self, from: d) else { return [] }
        return peers
    }

    private func store(_ peers: [PairedPeer]) {
        guard let d = try? JSONEncoder().encode(peers) else { return }
        try? KeychainItem.write(service: KeychainItem.pairingService, account: account, data: d)
    }

    public func peer(id: Data) -> PairedPeer? {
        lock.lock(); defer { lock.unlock() }
        return load().first { $0.id == id }
    }

    public func allPeers() -> [PairedPeer] {
        lock.lock(); defer { lock.unlock() }
        return load()
    }

    public func save(_ peer: PairedPeer) {
        lock.lock(); defer { lock.unlock() }
        var peers = load().filter { $0.id != peer.id }
        peers.append(peer)
        store(peers)
    }

    public func remove(id: Data) {
        lock.lock(); defer { lock.unlock() }
        store(load().filter { $0.id != id })
    }
}
