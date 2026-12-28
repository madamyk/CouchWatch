import Foundation
import Security

// Only a verifier is persisted. The browser credential, CSRF token and
// one-time QR/code are never written to disk by CouchWatch.
struct SavedPairing: Codable, Equatable, Sendable {
    let id: UUID
    let host: String
    let login: String
    let verifier: Data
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
    private let resumeKey = "remote.resume"
    private var id: String? { defaults.string(forKey: key) }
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
        guard let result, result.id.uuidString == expected else {
            defaults.removeObject(forKey: key)
            resumeOnLaunch = false
            return nil
        }
        return result
    }

    func replace(with value: SavedPairing?, completion: @escaping @MainActor (Bool) -> Void) {
        // Invalidate the previous record immediately, even if the Keychain is
        // locked or the app exits before a queued delete can finish.
        let expected = value?.id.uuidString
        defaults.set(expected, forKey: key)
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
