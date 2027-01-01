import Foundation
import Security

// Keychain holds a verifier and optional Web Push credentials. The browser cookie, CSRF token and
// one-time QR/code are never written to disk by CouchWatch.
struct SavedPairing: Codable, Equatable, Sendable {
    let id: UUID
    let host: String
    let login: String
    let verifier: Data
    var push: PushSubscription? = nil
    // Older pairings always used the default HTTPS port.
    var httpsPort: UInt16? = nil
}

protocol PairingStorage: Sendable {
    func read() throws -> SavedPairing?
    func write(_ pairing: SavedPairing?) throws
}

struct PairingKeychain: PairingStorage {
    let service: String

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: "paired-browser"]
    }

    private func check(_ status: OSStatus) throws {
        if status != errSecSuccess {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    func read() throws -> SavedPairing? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = item as? Data else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode(SavedPairing.self, from: data)
    }

    func write(_ pairing: SavedPairing?) throws {
        guard let pairing else {
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecItemNotFound { try check(status) }
            return
        }
        let fields: [String: Any] = [
            kSecAttrLabel as String: "CouchWatch · iPhone pairing",
            kSecValueData as String: try JSONEncoder().encode(pairing)
        ]
        let status = SecItemAdd(query.merging(fields) { _, value in value } as CFDictionary, nil)
        if status == errSecDuplicateItem {
            try check(SecItemUpdate(query as CFDictionary, fields as CFDictionary))
        } else {
            try check(status)
        }
    }
}

@MainActor final class PairingStore {
    private let defaults: UserDefaults
    private let storage: any PairingStorage
    private let queue = DispatchQueue(label: "CouchWatch.pairing")
    private let key = "remote.pairingID"
    private let pushID = "remote.pushID"
    private let alertLimit = "remote.limitDogAlerts"
    private let muteDeadline = "remote.pushMutedUntil"
    private let portKey = "remote.httpsPort"
    private let resumeKey = "remote.resume"
    private var id: String? { defaults.string(forKey: key) }
    // Show the saved port in setup without prompting for Keychain access.
    var httpsPort: UInt16 {
        guard let port = UInt16(exactly: defaults.integer(forKey: portKey)), port != 0 else { return 443 }
        return port
    }
    var hasPairing: Bool { id != nil }
    var hasResumePreference: Bool { defaults.object(forKey: resumeKey) != nil }
    var resumeOnLaunch: Bool {
        get { hasPairing && defaults.bool(forKey: resumeKey) }
        set { defaults.set(newValue, forKey: resumeKey) }
    }

    init(defaults: UserDefaults = .standard, storage: any PairingStorage) {
        self.defaults = defaults
        self.storage = storage
    }

    // Serialize reads, replacements and revocations off the UI thread, since
    // Keychain may ask for permission after a development rebuild.
    func load() async throws -> SavedPairing? {
        guard let expected = id else { return nil }
        let result: SavedPairing? = try await withCheckedThrowingContinuation { continuation in
            queue.async { [storage] in continuation.resume(with: Result { try storage.read() }) }
        }
        guard expected == id else { return nil }
        guard var result, result.id.uuidString == expected else {
            defaults.removeObject(forKey: key)
            resumeOnLaunch = false
            return nil
        }
        if result.push?.id.uuidString != defaults.string(forKey: pushID) {
            result.push = nil
        } else if let deadline = defaults.object(forKey: muteDeadline) as? Date {
            result.push?.limitDogAlerts = defaults.object(forKey: alertLimit) as? Bool
            // Older versions kept this in Keychain. An explicit unmute also
            // overrides any legacy deadline in that record.
            result.push?.mutedUntil = deadline == .distantPast ? nil : deadline
        }
        return result
    }

    // Revocation takes effect even if Keychain is locked. A failed push update
    // must never invalidate a working browser pairing.
    func updatePush(_ subscription: PushSubscription?, for pairing: SavedPairing,
                    completion: @escaping @MainActor (Bool) -> Void) {
        let expected = pairing.id.uuidString
        guard id == expected else { completion(false); return }
        let revision = subscription?.id.uuidString
        // Persist the non-secret mute synchronously with the preference change,
        // independently of queued Keychain writes and permission prompts.
        defaults.set(subscription?.limitDogAlerts, forKey: alertLimit)
        defaults.set(subscription?.mutedUntil ?? Date.distantPast, forKey: muteDeadline)
        if let revision, revision == defaults.string(forKey: pushID) {
            completion(true)
            return
        }
        defaults.set(revision, forKey: pushID)
        var record = pairing
        record.push = subscription
        queue.async { [storage, record] in
            let success = (try? storage.write(record)) != nil
            DispatchQueue.main.async { [weak self] in
                guard let self, self.id == expected, self.defaults.string(forKey: self.pushID) == revision else { return }
                completion(success)
            }
        }
    }

    func replace(with value: SavedPairing?, completion: @escaping @MainActor (Bool) -> Void) {
        // Invalidate the previous record immediately, even if the Keychain is
        // locked or the app exits before a queued delete can finish.
        let expected = value?.id.uuidString
        defaults.set(expected, forKey: key)
        if let value { defaults.set(Int(value.httpsPort ?? 443), forKey: portKey) }
        defaults.set(value?.push?.id.uuidString, forKey: pushID)
        defaults.removeObject(forKey: alertLimit)
        defaults.removeObject(forKey: muteDeadline)
        if value == nil { resumeOnLaunch = false }
        queue.async { [storage] in
            let success = (try? storage.write(value)) != nil
            DispatchQueue.main.async { [weak self] in
                guard let self, self.id == expected else { return }
                if !success {
                    self.defaults.removeObject(forKey: self.key)
                    self.resumeOnLaunch = false
                }
                completion(success)
            }
        }
    }
}
