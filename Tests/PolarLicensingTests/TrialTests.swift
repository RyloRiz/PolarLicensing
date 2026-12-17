import XCTest
import PolarLicensing

@MainActor
final class TrialTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 2_000_000_000)
    private func configuration(days: Int? = 7) -> LicenseConfiguration {
        .init(organizationId: "8bd5b350-2f83-4aa2-bbe0-e4231b6254e5",
              benefitId: "4e97f232-2c23-45b7-8ee1-fbc469d70e5e", appName: "Example",
              keychainService: "com.example.license", trialDays: days)
    }

    func testTrialIsOptInAndNeverStartsDuringRefresh() async {
        let vault = MemoryTrialVault()
        let service = TrialService()
        let manager = LicenseManager(configuration: configuration(), service: service,
                                     vault: TrialLicenseVault(), trialVault: vault, now: { self.start })
        await manager.refresh()
        XCTAssertEqual(manager.trialStatus, .available)
        XCTAssertFalse(manager.canUseApp)
        XCTAssertNil(vault.value)
        let disabled = LicenseManager(configuration: configuration(days: nil), service: service,
                                      vault: TrialLicenseVault(), trialVault: vault, now: { self.start })
        disabled.startTrial()
        await disabled.refresh()
        XCTAssertEqual(disabled.trialStatus, .disabled)
        XCTAssertFalse(disabled.canUseApp)
        XCTAssertNil(vault.value)
    }

    func testTrialStartsOfflineAndRelaunchKeepsOriginalDeadline() async {
        var clock = start
        let vault = MemoryTrialVault()
        let service = TrialService()
        let manager = LicenseManager(configuration: configuration(), service: service,
                                     vault: TrialLicenseVault(), trialVault: vault, now: { clock })
        manager.startTrial()
        let expiry = start.addingTimeInterval(7 * 86_400)
        XCTAssertEqual(manager.trialStatus, .active(expiresAt: expiry))
        XCTAssertTrue(manager.canUseApp)
        XCTAssertTrue(manager.isTrialActive)
        XCTAssertFalse(manager.isLicensed)
        clock.addTimeInterval(2 * 86_400)
        // Even increasing the configured duration does not extend an existing trial.
        let restarted = LicenseManager(configuration: configuration(days: 14), service: service,
                                       vault: TrialLicenseVault(), trialVault: vault, now: { clock })
        await restarted.refresh()
        restarted.startTrial()
        XCTAssertEqual(restarted.trialStatus, .active(expiresAt: expiry))
        XCTAssertEqual(vault.value?.startedAt, start)
        let requests = await service.requests
        XCTAssertEqual(requests, 0)
    }

    func testExpiryLocksImmediatelyAndCannotBeRestartedOrResetByDeactivation() async {
        var clock = start
        let vault = MemoryTrialVault()
        let manager = LicenseManager(configuration: configuration(), service: TrialService(),
                                     vault: TrialLicenseVault(), trialVault: vault, now: { clock })
        manager.startTrial()
        var locks = 0
        manager.onLock = { locks += 1 }
        clock.addTimeInterval(7 * 86_400)
        XCTAssertFalse(manager.canUseApp)
        manager.enforceDeadline()
        XCTAssertFalse(manager.isUnlocked)
        XCTAssertEqual(manager.trialStatus, .expired)
        XCTAssertEqual(locks, 1)
        manager.startTrial()
        await manager.deactivate()
        await manager.refresh()
        XCTAssertEqual(manager.trialStatus, .expired)
        XCTAssertFalse(manager.canUseApp)
        XCTAssertEqual(vault.value?.startedAt, start)
        XCTAssertTrue(vault.value?.isInvalidated == true)
    }

    func testClockRollbackInvalidatesTrialAcrossRelaunch() async {
        var clock = start
        let vault = MemoryTrialVault()
        let manager = LicenseManager(configuration: configuration(), service: TrialService(),
                                     vault: TrialLicenseVault(), trialVault: vault, now: { clock })
        manager.startTrial()
        clock.addTimeInterval(3_600)
        manager.enforceDeadline()
        // Refresh must preserve the more recent in-memory observation.
        clock.addTimeInterval(-600)
        XCTAssertFalse(manager.canUseApp)
        await manager.refresh()
        XCTAssertFalse(manager.canUseApp)
        XCTAssertEqual(manager.trialStatus, .expired)
        clock = start.addingTimeInterval(7_200)
        let restarted = LicenseManager(configuration: configuration(), service: TrialService(),
                                       vault: TrialLicenseVault(), trialVault: vault, now: { clock })
        await restarted.refresh()
        XCTAssertFalse(restarted.canUseApp)
        XCTAssertEqual(restarted.trialStatus, .expired)
    }

    func testSmallClockAdjustmentDoesNotEndTrial() {
        var clock = start
        let manager = LicenseManager(configuration: configuration(), service: TrialService(),
                                     vault: TrialLicenseVault(), trialVault: MemoryTrialVault(), now: { clock })
        manager.startTrial()
        clock.addTimeInterval(-30)
        manager.enforceDeadline()
        XCTAssertTrue(manager.canUseApp)
    }

    func testTrialStorageFailureNeverUnlocksOrOverwritesUnreadableRecord() async {
        let vault = MemoryTrialVault()
        vault.failRead = true
        let manager = LicenseManager(configuration: configuration(), service: TrialService(),
                                     vault: TrialLicenseVault(), trialVault: vault, now: { self.start })
        await manager.refresh()
        manager.startTrial()
        XCTAssertFalse(manager.canUseApp)
        XCTAssertEqual(manager.trialStatus, .unavailable)
        XCTAssertEqual(vault.saves, 0)
        vault.failRead = false
        vault.failSave = true
        manager.startTrial()
        XCTAssertFalse(manager.canUseApp)
        XCTAssertNil(vault.value)
    }

    func testMalformedTrialRecordDoesNotBecomeAvailableAgain() async {
        let vault = MemoryTrialVault()
        vault.value = TrialRecord(startedAt: start, expiresAt: start.addingTimeInterval(-1))
        let manager = LicenseManager(configuration: configuration(), service: TrialService(),
                                     vault: TrialLicenseVault(), trialVault: vault, now: { self.start })
        await manager.refresh()
        manager.startTrial()
        XCTAssertEqual(manager.trialStatus, .unavailable)
        XCTAssertFalse(manager.canUseApp)
        XCTAssertEqual(vault.saves, 0)
    }

    func testPaidActivationOverridesTrialAndTrialExpiryDoesNotLockPaidLicense() async {
        var clock = start
        let service = TrialService()
        await service.setValid(true)
        let manager = LicenseManager(configuration: configuration(), service: service,
                                     vault: TrialLicenseVault(), trialVault: MemoryTrialVault(), now: { clock })
        manager.startTrial()
        clock.addTimeInterval(7 * 86_400 - 60)
        await manager.activate(key: "paid-key")
        XCTAssertTrue(manager.isLicensed)
        XCTAssertFalse(manager.isTrialActive)
        clock.addTimeInterval(61)
        manager.enforceDeadline()
        XCTAssertTrue(manager.canUseApp)
        XCTAssertTrue(manager.isLicensed)
    }

    func testPaidLicenseStillWorksWithUnreadableTrialStorage() async {
        let trial = MemoryTrialVault()
        trial.failRead = true
        let service = TrialService()
        await service.setValid(true)
        let manager = LicenseManager(configuration: configuration(), service: service,
                                     vault: TrialLicenseVault(), trialVault: trial, now: { self.start })
        await manager.activate(key: "paid-key")
        await manager.refresh()
        XCTAssertTrue(manager.isLicensed)
        XCTAssertTrue(manager.canUseApp)
    }

    func testFailedActivationKeepsRemainingTrialButNeverExtendsIt() async {
        let trial = MemoryTrialVault()
        let manager = LicenseManager(configuration: configuration(), service: TrialService(),
                                     vault: TrialLicenseVault(), trialVault: trial, now: { self.start })
        manager.startTrial()
        let expiry = trial.value?.expiresAt
        await manager.activate(key: "invalid-key")
        XCTAssertTrue(manager.canUseApp)
        XCTAssertTrue(manager.isTrialActive)
        XCTAssertNotNil(manager.message)
        XCTAssertEqual(trial.value?.expiresAt, expiry)
    }

    func testDeactivationReturnsToRemainingTrialWithoutResettingIt() async {
        let service = TrialService()
        await service.setValid(true)
        let trial = MemoryTrialVault()
        let manager = LicenseManager(configuration: configuration(), service: service,
                                     vault: TrialLicenseVault(), trialVault: trial, now: { self.start })
        manager.startTrial()
        let expiry = trial.value?.expiresAt
        await manager.activate(key: "paid-key")
        await manager.deactivate()
        XCTAssertTrue(manager.canUseApp)
        XCTAssertTrue(manager.isTrialActive)
        XCTAssertEqual(trial.value?.expiresAt, expiry)
    }
}

@MainActor
private final class MemoryTrialVault: TrialVault {
    var value: TrialRecord?
    var failRead = false
    var failSave = false
    var saves = 0
    func read() throws -> TrialRecord? {
        if failRead { throw LicenseKeychain.StorageError.failed }
        return value
    }
    func save(_ record: TrialRecord) throws {
        if failSave { throw LicenseKeychain.StorageError.failed }
        saves += 1
        value = record
    }
}

@MainActor
private final class TrialLicenseVault: LicenseVault {
    var value: LicenseCredential?
    func read() throws -> LicenseCredential? { value }
    func save(_ value: LicenseCredential) throws { self.value = value }
    func delete() throws { value = nil }
}

private actor TrialService: LicenseService {
    private(set) var requests = 0
    var valid = false
    func setValid(_ valid: Bool) { self.valid = valid }
    func activate(key: String, label: String) async throws -> PolarLicenseClient.ActivationResponse {
        requests += 1
        guard valid else { throw URLError(.notConnectedToInternet) }
        return .init(id: "activation", licenseKeyId: "license")
    }
    func validate(key: String, activationId: String?) async throws -> PolarLicenseClient.ValidationResponse {
        requests += 1
        guard valid else { throw URLError(.notConnectedToInternet) }
        return .init(id: "license", benefitId: "4e97f232-2c23-45b7-8ee1-fbc469d70e5e", status: "granted", expiresAt: nil,
                     activation: activationId.map { .init(id: $0, licenseKeyId: "license") })
    }
    func deactivate(key: String, activationId: String) async throws { requests += 1 }
}
