import Combine
import Foundation

public struct LicenseConfiguration: Sendable {
    public let organizationId: String
    public let benefitId: String
    public let requiresActivation: Bool
    public let useSandbox: Bool
    public var isConfigured: Bool {
        UUID(uuidString: organizationId) != nil && UUID(uuidString: benefitId) != nil
            && (trialDays.map { $0 > 0 } ?? true)
    }
    public let appName: String
    public let keychainService: String
    public let activationLabel: String
    public let trialDays: Int?

    public init(organizationId: String, benefitId: String, appName: String, keychainService: String,
                requiresActivation: Bool = true, useSandbox: Bool = false, activationLabel: String? = nil, trialDays: Int? = nil) {
        self.organizationId = organizationId
        self.benefitId = benefitId
        self.appName = appName
        self.keychainService = keychainService
        self.requiresActivation = requiresActivation
        self.useSandbox = useSandbox
        self.activationLabel = activationLabel ?? "\(appName) for macOS"
        self.trialDays = trialDays
    }
}

public struct LicenseCredential: Codable, Equatable, Sendable {
    public let key: String
    public var activationId: String?
    public init(key: String, activationId: String? = nil) {
        self.key = key
        self.activationId = activationId
    }
}

@MainActor
public protocol LicenseVault {
    func read() throws -> LicenseCredential?
    func save(_ value: LicenseCredential) throws
    func delete() throws
}

@MainActor
public struct LicenseKeychain: LicenseVault {
    public let service: String
    public let account: String
    public init(service: String, account: String) {
        self.service = service
        self.account = account
    }
    private var storage: KeychainDataStore { .init(service: service, account: account) }
    public func read() throws -> LicenseCredential? {
        guard let data = try storage.read() else { return nil }
        return try JSONDecoder().decode(LicenseCredential.self, from: data)
    }
    public func save(_ value: LicenseCredential) throws {
        try storage.save(JSONEncoder().encode(value))
    }
    public func delete() throws { try storage.delete() }
    public enum StorageError: LocalizedError {
        case failed
        public var errorDescription: String? {
            "Couldn't access your license in Keychain. Unlock your Keychain and try again."
        }
    }
}

@MainActor
public final class LicenseManager: ObservableObject {
    @Published public private(set) var isUnlocked = false
    @Published public private(set) var isBusy = false
    @Published public private(set) var message: String?
    @Published public private(set) var hasCredential = false
    @Published public private(set) var trialStatus: TrialStatus = .disabled
    @Published public private(set) var isTrialActive = false
    public var isLicensed: Bool { isUnlocked && !isTrialActive }
    public let configuration: LicenseConfiguration
    private let service: any LicenseService
    private let vault: any LicenseVault
    private let trialVault: any TrialVault
    private var trialRecord: TrialRecord?
    private let now: () -> Date
    private var validUntil = Date.distantPast
    public var onLock: (() -> Void)?
    public var canUseApp: Bool {
        guard isUnlocked, now() < validUntil else { return false }
        // Reject a significant clock rollback even before the next timer tick.
        return !isTrialActive || (trialRecord.map { now() >= $0.lastObservedAt.addingTimeInterval(-300) } ?? false)
    }

    public init(
        configuration: LicenseConfiguration, service: (any LicenseService)? = nil,
        vault: (any LicenseVault)? = nil, trialVault: (any TrialVault)? = nil, now: @escaping () -> Date = Date.init
    ) {
        self.configuration = configuration
        self.service =
            service
            ?? PolarLicenseClient(
                organizationId: configuration.organizationId, benefitId: configuration.benefitId,
                useSandbox: configuration.useSandbox)
        self.vault =
            vault
            ?? LicenseKeychain(
                service: configuration.keychainService, account:
                    "\(configuration.useSandbox ? "sandbox" : "production").\(configuration.organizationId).\(configuration.benefitId)"
            )
        self.trialVault = trialVault ?? TrialKeychain(
            service: configuration.keychainService,
            account: "trial.\(configuration.useSandbox ? "sandbox" : "production").\(configuration.organizationId).\(configuration.benefitId)")
        self.trialStatus = configuration.trialDays == nil ? .disabled : .unavailable
        self.now = now
    }

    public func refresh() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try requireConfiguration()
            try? refreshTrialStatus()
            guard let saved = try vault.read() else {
                hasCredential = false
                if !useTrial() { lock() }
                message = trialStatus == .unavailable ? "Couldn't read the trial in Keychain. Try again." : nil
                return
            }
            hasCredential = true
            try await verify(saved)
            message = nil
        } catch { fail(error) }
    }

    /// Starts only on explicit request. An existing record is never replaced with a new start date.
    public func startTrial() {
        guard !isBusy, !isLicensed else { return }
        do {
            try requireConfiguration()
            try refreshTrialStatus()
            guard let days = configuration.trialDays else { return }
            if trialStatus == .available {
                let start = now()
                let record = TrialRecord(startedAt: start, expiresAt: start.addingTimeInterval(Double(days) * 86_400))
                try trialVault.save(record)
                trialRecord = record
                try observeTrial(persist: false)
            }
            if useTrial() {
                message = nil
            } else {
                lock()
                message = "Your free trial has ended. Activate a license to continue."
            }
        } catch {
            trialStatus = .unavailable
            lock()
            message = "Couldn't start the trial. Check your Keychain and try again."
        }
    }

    public func activate(key: String) async {
        guard !isBusy else { return }
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try requireConfiguration()
            if let saved = try vault.read() {
                hasCredential = true
                guard saved.key == key else { throw LicenseIssue.deactivateFirst }
                if !configuration.requiresActivation || saved.activationId != nil {
                    try await verify(saved)
                    message = nil
                    return
                }
            }
            try accept(try await service.validate(key: key, activationId: nil), credential: nil)
            var credential = LicenseCredential(key: key)
            if configuration.requiresActivation {
                let activation = try await service.activate(key: key, label: configuration.activationLabel)
                credential.activationId = activation.id
            }
            do { try vault.save(credential) } catch {
                if let id = credential.activationId { try? await service.deactivate(key: key, activationId: id) }
                throw error
            }
            hasCredential = true
            try await verify(credential)
            message = nil
        } catch { fail(error) }
    }

    public func deactivate() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        lock()
        do {
            if let saved = try vault.read(), let id = saved.activationId {
                do {
                    try await service.deactivate(key: saved.key, activationId: id)
                } catch PolarLicenseClient.LicenseError.invalidKey {}
            }
            try vault.delete()
            hasCredential = false
            try? refreshTrialStatus()
            _ = useTrial()
            message = nil
        } catch { fail(error) }
    }

    public func enforceDeadline() {
        let wasTrial = isTrialActive
        if wasTrial {
            do { try observeTrial(persist: false) } catch {
                trialStatus = .unavailable
                lock()
                message = "Couldn't verify your trial in Keychain. Try again."
                return
            }
        }
        if isUnlocked && !canUseApp {
            lock()
            message = wasTrial ? "Your free trial has ended. Activate a license to continue." : "Verify your license to continue."
        }
    }

    /// Run from a long-lived host view's task. Cancellation stops both timers without deactivating.
    /// Call `refresh()` when the app becomes active and use `canUseApp` at protected operations.
    public func monitor() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    await self.refresh()
                    do { try await Task.sleep(for: .seconds(240)) } catch { return }
                }
            }
            group.addTask { @MainActor [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self else { return }
                    self.enforceDeadline()
                }
            }
            await group.waitForAll()
        }
    }

    private func verify(_ saved: LicenseCredential) async throws {
        guard !configuration.requiresActivation || saved.activationId != nil else { throw LicenseIssue.invalid }
        let response = try await service.validate(key: saved.key, activationId: saved.activationId)
        let expiry = try accept(response, credential: saved)
        validUntil = min(now().addingTimeInterval(300), expiry ?? .distantFuture)
        isTrialActive = false
        isUnlocked = true
    }

    @discardableResult
    private func accept(_ response: PolarLicenseClient.ValidationResponse, credential: LicenseCredential?) throws
        -> Date?
    {
        guard response.status == "granted", response.benefitId == configuration.benefitId else {
            throw LicenseIssue.invalid
        }
        if let credential, configuration.requiresActivation {
            guard let activation = response.activation, activation.id == credential.activationId,
                activation.licenseKeyId == response.id
            else { throw LicenseIssue.invalid }
        }
        guard let text = response.expiresAt else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fractional = formatter.date(from: text)
        formatter.formatOptions = [.withInternetDateTime]
        guard let expiry = fractional ?? formatter.date(from: text), expiry > now() else { throw LicenseIssue.invalid }
        return expiry
    }

    private func refreshTrialStatus() throws {
        guard configuration.trialDays != nil else {
            trialStatus = .disabled
            trialRecord = nil
            return
        }
        // Set unavailable first: decoding or storage errors must never offer a fresh trial.
        trialStatus = .unavailable
        let saved = try trialVault.read()
        if let cached = trialRecord {
            if var saved {
                guard saved.startedAt == cached.startedAt, saved.expiresAt == cached.expiresAt else {
                    throw LicenseKeychain.StorageError.failed
                }
                saved.lastObservedAt = max(saved.lastObservedAt, cached.lastObservedAt)
                saved.isInvalidated = saved.isInvalidated || cached.isInvalidated
                trialRecord = saved
            }
            // Retain an already observed trial if storage was cleared during this process.
        } else { trialRecord = saved }
        guard trialRecord != nil else {
            trialStatus = .available
            return
        }
        try observeTrial(persist: true)
    }

    private func observeTrial(persist: Bool) throws {
        guard var record = trialRecord else { return }
        guard record.startedAt.timeIntervalSince1970.isFinite,
              record.expiresAt.timeIntervalSince1970.isFinite,
              record.lastObservedAt.timeIntervalSince1970.isFinite,
              record.expiresAt > record.startedAt, record.lastObservedAt >= record.startedAt else {
            throw LicenseKeychain.StorageError.failed
        }
        let previous = record
        let time = now()
        if time < record.lastObservedAt.addingTimeInterval(-300) || time >= record.expiresAt {
            record.isInvalidated = true
        }
        record.lastObservedAt = max(record.lastObservedAt, time)
        if persist || record.isInvalidated != previous.isInvalidated {
            try trialVault.save(record)
        }
        trialRecord = record
        let status: TrialStatus = record.isInvalidated ? .expired : .active(expiresAt: record.expiresAt)
        if trialStatus != status { trialStatus = status }
    }

    @discardableResult
    private func useTrial() -> Bool {
        guard case .active(let expiresAt) = trialStatus, now() < expiresAt,
              let record = trialRecord, now() >= record.lastObservedAt.addingTimeInterval(-300) else { return false }
        validUntil = expiresAt
        isTrialActive = true
        isUnlocked = true
        return true
    }

    private func requireConfiguration() throws {
        guard configuration.isConfigured else { throw LicenseIssue.configuration }
    }
    private func lock() {
        isUnlocked = false
        isTrialActive = false
        validUntil = .distantPast
        onLock?()
    }
    private func fail(_ error: Error) {
        if configuration.isConfigured {
            try? refreshTrialStatus()
            if !useTrial() { lock() }
        } else { lock() }
        message =
            (error as? URLError) != nil
            ? "Connect to the internet to verify your license, then try again." : error.localizedDescription
    }
    public enum LicenseIssue: LocalizedError {
        case configuration, invalid, deactivateFirst
        public var errorDescription: String? {
            switch self {
            case .configuration: return "Licensing isn't configured in this build. Contact app support."
            case .invalid: return "This license isn't valid for this app on this device."
            case .deactivateFirst: return "Deactivate the saved license before entering a different key."
            }
        }
    }
}
