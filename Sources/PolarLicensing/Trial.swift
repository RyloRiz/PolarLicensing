import Foundation
import Security

/// Trials are opt-in and local to this Mac. No Polar activation or payment details are needed.
public enum TrialStatus: Equatable, Sendable {
    case disabled
    case unavailable
    case available
    case active(expiresAt: Date)
    case expired
}

public struct TrialRecord: Codable, Equatable, Sendable {
    public let startedAt: Date
    public let expiresAt: Date
    public var lastObservedAt: Date
    public var isInvalidated: Bool

    public init(startedAt: Date, expiresAt: Date, lastObservedAt: Date? = nil, isInvalidated: Bool = false) {
        self.startedAt = startedAt
        self.expiresAt = expiresAt
        self.lastObservedAt = lastObservedAt ?? startedAt
        self.isInvalidated = isInvalidated
    }
}

/// Separate from the license vault so deactivation never deletes the trial history.
@MainActor
public protocol TrialVault {
    func read() throws -> TrialRecord?
    func save(_ record: TrialRecord) throws
}

@MainActor
public struct TrialKeychain: TrialVault {
    public let service: String
    public let account: String

    public init(service: String, account: String) {
        self.service = service
        self.account = account
    }

    public func read() throws -> TrialRecord? {
        guard let data = try storage.read() else { return nil }
        return try JSONDecoder().decode(TrialRecord.self, from: data)
    }

    public func save(_ record: TrialRecord) throws {
        try storage.save(JSONEncoder().encode(record))
    }

    private var storage: KeychainDataStore { .init(service: service, account: account) }
}

@MainActor
struct KeychainDataStore {
    let service: String
    let account: String
    private var identity: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    func read() throws -> Data? {
        var query = identity
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw LicenseKeychain.StorageError.failed }
        return data
    }

    func save(_ data: Data) throws {
        let status = SecItemUpdate(identity as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw LicenseKeychain.StorageError.failed }
        var query = identity
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw LicenseKeychain.StorageError.failed }
    }

    func delete() throws {
        let status = SecItemDelete(identity as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw LicenseKeychain.StorageError.failed }
    }
}
