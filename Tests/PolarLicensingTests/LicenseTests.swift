import XCTest

import PolarLicensing

@MainActor
final class LicenseTests: XCTestCase {
    private let organization = "8bd5b350-2f83-4aa2-bbe0-e4231b6254e5"
    private let benefit = "4e97f232-2c23-45b7-8ee1-fbc469d70e5e"

    private func configuration(activation: Bool = true) -> LicenseConfiguration {
        LicenseConfiguration(
            organizationId: organization, benefitId: benefit, appName: "Example", keychainService: "com.example.license", requiresActivation: activation, useSandbox: true)
    }
    private func granted(expires: String? = nil, activation: String? = "device")
        -> PolarLicenseClient.ValidationResponse
    {
        .init(
            id: "license", benefitId: benefit, status: "granted", expiresAt: expires,
            activation: activation.map { .init(id: $0, licenseKeyId: "license") })
    }

    func testHostConfigurationControlsActivationLabelAndStorageNamespace() async {
        let config = LicenseConfiguration(
            organizationId: organization, benefitId: benefit, appName: "Other App",
            keychainService: "com.example.other.license", useSandbox: true,
            activationLabel: "Other App on a test Mac")
        let service = LicenseStub(response: granted())
        let manager = LicenseManager(configuration: config, service: service, vault: MemoryLicenseVault())
        await manager.activate(key: "key")
        XCTAssertTrue(manager.canUseApp)
        let labels = await service.activationLabels
        XCTAssertEqual(labels, ["Other App on a test Mac"])
        let first = LicenseKeychain(service: config.keychainService, account: "same-account")
        let second = LicenseKeychain(service: "com.example.another.license", account: "same-account")
        XCTAssertNotEqual(first.service, second.service)
        XCTAssertEqual(first.account, second.account)
        XCTAssertEqual(configuration().activationLabel, "Example for macOS")
    }

    func testMonitoringCancellationStopsWithoutDeactivating() async {
        let service = LicenseStub(response: granted())
        let vault = MemoryLicenseVault(value: .init(key: "key", activationId: "device"))
        let manager = LicenseManager(configuration: configuration(), service: service, vault: vault)
        let monitoring = Task { await manager.monitor() }
        // Wait for the mocked startup refresh, then cancel both sleeping timers.
        for _ in 0..<100 where !manager.isUnlocked {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(manager.canUseApp)
        monitoring.cancel()
        await monitoring.value
        let deactivations = await service.deactivations
        XCTAssertEqual(deactivations, 0)
        XCTAssertNotNil(vault.value)
    }

    func testNoCredentialAndMissingConfigurationStayLocked() async {
        let service = LicenseStub(response: granted())
        let empty = LicenseManager(configuration: configuration(), service: service, vault: MemoryLicenseVault())
        await empty.refresh()
        XCTAssertFalse(empty.canUseApp)
        let missing = LicenseManager(
            configuration: .init(organizationId: "", benefitId: "", appName: "Example", keychainService: "com.example.license", requiresActivation: true, useSandbox: false),
            service: service, vault: MemoryLicenseVault())
        await missing.activate(key: "key")
        XCTAssertFalse(missing.canUseApp)
        let calls = await service.validations
        XCTAssertEqual(calls, 0)
    }

    func testActivationIsSavedAndReusedOnRestartWithoutConsumingAnotherSlot() async {
        let service = LicenseStub(response: granted())
        let vault = MemoryLicenseVault()
        let first = LicenseManager(configuration: configuration(), service: service, vault: vault)
        await first.activate(key: "  key\n")
        XCTAssertTrue(first.canUseApp)
        XCTAssertEqual(vault.value, LicenseCredential(key: "key", activationId: "device"))
        let restarted = LicenseManager(configuration: configuration(), service: service, vault: vault)
        XCTAssertFalse(restarted.canUseApp)
        await restarted.refresh()
        XCTAssertTrue(restarted.canUseApp)
        let activations = await service.activations
        XCTAssertEqual(activations, 1)
    }

    func testWrongProductRevokedDisabledExpiredAndMalformedExpiryNeverUnlock() async {
        let invalid: [PolarLicenseClient.ValidationResponse] = [
            .init(id: "license", benefitId: "another-product", status: "granted", expiresAt: nil, activation: nil),
            .init(id: "license", benefitId: benefit, status: "revoked", expiresAt: nil, activation: nil),
            .init(id: "license", benefitId: benefit, status: "disabled", expiresAt: nil, activation: nil),
            granted(expires: "2020-01-01T00:00:00Z"), granted(expires: "not-a-date"),
        ]
        for response in invalid {
            let service = LicenseStub(response: response)
            let manager = LicenseManager(configuration: configuration(), service: service, vault: MemoryLicenseVault())
            await manager.activate(key: "key")
            XCTAssertFalse(manager.canUseApp)
            let activations = await service.activations
            XCTAssertEqual(activations, 0)
        }
    }

    func testActivationMustMatchDeviceAndLicense() async {
        for activation in [
            nil, PolarLicenseClient.ActivationResponse(id: "other-device", licenseKeyId: "license"),
            .init(id: "device", licenseKeyId: "other-license"),
        ] {
            let response = PolarLicenseClient.ValidationResponse(
                id: "license", benefitId: benefit, status: "granted", expiresAt: nil, activation: activation)
            let service = LicenseStub(response: response)
            let vault = MemoryLicenseVault(value: .init(key: "key", activationId: "device"))
            let manager = LicenseManager(configuration: configuration(), service: service, vault: vault)
            await manager.refresh()
            XCTAssertFalse(manager.canUseApp)
        }
    }

    func testNetworkFailureLocksAndClosesAccessButRetainsActivation() async {
        let service = LicenseStub(response: granted())
        let vault = MemoryLicenseVault(value: .init(key: "key", activationId: "device"))
        let manager = LicenseManager(configuration: configuration(), service: service, vault: vault)
        await manager.refresh()
        XCTAssertTrue(manager.canUseApp)
        var locked = false
        manager.onLock = { locked = true }
        await service.setFailure(URLError(.notConnectedToInternet))
        await manager.refresh()
        XCTAssertFalse(manager.canUseApp)
        XCTAssertTrue(locked)
        XCTAssertNotNil(vault.value)
        await service.setFailure(nil)
        await manager.refresh()
        XCTAssertTrue(manager.canUseApp)
        let activations = await service.activations
        XCTAssertEqual(activations, 0)
    }

    func testDeadlineAndExpiryInvalidateAccessWithoutSuccessfulRefresh() async {
        var clock = Date(timeIntervalSince1970: 2_000_000_000)
        let service = LicenseStub(response: granted())
        let vault = MemoryLicenseVault(value: .init(key: "key", activationId: "device"))
        let manager = LicenseManager(configuration: configuration(), service: service, vault: vault, now: { clock })
        await manager.refresh()
        XCTAssertTrue(manager.canUseApp)
        clock.addTimeInterval(301)
        XCTAssertFalse(manager.canUseApp)
        manager.enforceDeadline()
        XCTAssertFalse(manager.isUnlocked)
        let formatter = ISO8601DateFormatter()
        await service.setResponse(granted(expires: formatter.string(from: clock.addingTimeInterval(10))))
        await manager.refresh()
        XCTAssertTrue(manager.canUseApp)
        clock.addTimeInterval(11)
        manager.enforceDeadline()
        XCTAssertFalse(manager.isUnlocked)
    }

    func testStorageFailureReleasesNewActivationAndStaysLocked() async {
        let service = LicenseStub(response: granted())
        let vault = MemoryLicenseVault()
        vault.failSave = true
        let manager = LicenseManager(configuration: configuration(), service: service, vault: vault)
        await manager.activate(key: "key")
        XCTAssertFalse(manager.canUseApp)
        let deactivations = await service.deactivations
        XCTAssertEqual(deactivations, 1)
    }

    func testDeactivationFailureRetainsCredentialForRetry() async {
        let service = LicenseStub(response: granted())
        let vault = MemoryLicenseVault(value: .init(key: "key", activationId: "device"))
        let manager = LicenseManager(configuration: configuration(), service: service, vault: vault)
        await manager.refresh()
        await service.setFailure(URLError(.timedOut))
        await manager.deactivate()
        XCTAssertFalse(manager.canUseApp)
        XCTAssertNotNil(vault.value)
        await service.setFailure(nil)
        await manager.deactivate()
        XCTAssertNil(vault.value)
        XCTAssertFalse(manager.hasCredential)
    }

    func testNoActivationBenefitValidatesWithoutAllocatingSlot() async {
        let service = LicenseStub(response: granted(activation: nil))
        let manager = LicenseManager(
            configuration: configuration(activation: false), service: service, vault: MemoryLicenseVault())
        await manager.activate(key: "key")
        XCTAssertTrue(manager.canUseApp)
        let activations = await service.activations
        XCTAssertEqual(activations, 0)
    }


}

@MainActor
private final class MemoryLicenseVault: LicenseVault {
    var value: LicenseCredential?
    var failSave = false
    init(value: LicenseCredential? = nil) { self.value = value }
    func read() throws -> LicenseCredential? { value }
    func save(_ value: LicenseCredential) throws {
        if failSave { throw LicenseKeychain.StorageError.failed }
        self.value = value
    }
    func delete() throws { value = nil }
}

private actor LicenseStub: LicenseService {
    var response: PolarLicenseClient.ValidationResponse
    var failure: Error?
    private(set) var activations = 0
    private(set) var validations = 0
    private(set) var deactivations = 0
    private(set) var activationLabels: [String] = []
    init(response: PolarLicenseClient.ValidationResponse) { self.response = response }
    func setFailure(_ failure: Error?) { self.failure = failure }
    func setResponse(_ response: PolarLicenseClient.ValidationResponse) { self.response = response }
    func activate(key: String, label: String) async throws -> PolarLicenseClient.ActivationResponse {
        if let failure { throw failure }
        activations += 1
        activationLabels.append(label)
        return .init(id: "device", licenseKeyId: "license")
    }
    func validate(key: String, activationId: String?) async throws -> PolarLicenseClient.ValidationResponse {
        validations += 1
        if let failure { throw failure }
        return response
    }
    func deactivate(key: String, activationId: String) async throws {
        if let failure { throw failure }
        deactivations += 1
    }
}

@MainActor
final class PolarLicenseClientTests: XCTestCase {
    private func client() -> PolarLicenseClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PolarLicenseURLProtocol.self]
        return PolarLicenseClient(
            organizationId: "organization", benefitId: "benefit", useSandbox: true,
            session: URLSession(configuration: configuration))
    }

    func testPublicEndpointsSendProductAndActivationWithoutSecretOrUsageIncrement() async throws {
        PolarLicenseURLProtocol.reset([
            (200, #"{"id":"device","license_key_id":"license","meta":{"anything":42}}"#),
            (
                200,
                #"{"id":"license","benefit_id":"benefit","status":"granted","expires_at":null,"activation":{"id":"device","license_key_id":"license"}}"#
            ),
            (204, ""),
        ])
        let client = client()
        let activation = try await client.activate(key: "customer-key", label: "Example for macOS")
        let validation = try await client.validate(key: "customer-key", activationId: activation.id)
        XCTAssertEqual(validation.status, "granted")
        try await client.deactivate(key: "customer-key", activationId: activation.id)
        let requests = PolarLicenseURLProtocol.recordedRequests()
        XCTAssertEqual(
            requests.map { $0.url!.path },
            [
                "/v1/customer-portal/license-keys/activate", "/v1/customer-portal/license-keys/validate",
                "/v1/customer-portal/license-keys/deactivate",
            ])
        for request in requests {
            XCTAssertEqual(request.url?.host, "sandbox-api.polar.sh")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Polar-Version"), "2026-10")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        }
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: requests[1].httpBody!) as? [String: Any])
        XCTAssertEqual(payload["benefit_id"] as? String, "benefit")
        XCTAssertEqual(payload["organization_id"] as? String, "organization")
        XCTAssertEqual(payload["activation_id"] as? String, "device")
        XCTAssertNil(payload["increment_usage"])
    }

    func testBenefitMismatchIsNotReportedAsAnInvalidKey() async {
        PolarLicenseURLProtocol.reset([
            (404, #"{"error":"ResourceNotFound","detail":"License key does not match given benefit."}"#)
        ])
        do {
            _ = try await client().validate(key: "customer-key", activationId: nil)
            XCTFail("Unexpected success")
        } catch PolarLicenseClient.LicenseError.wrongBenefit {
        } catch { XCTFail("Wrong error: \(error)") }
    }

    func testHTTPFailuresAndMalformedSuccessNeverValidate() async {
        for (status, body) in [
            (400, "private server detail"), (403, ""), (404, ""), (422, ""), (429, ""), (500, ""), (200, "{}"),
            (200, "not-json"),
        ] {
            PolarLicenseURLProtocol.reset([(status, body)])
            do {
                _ = try await client().validate(key: "customer-key", activationId: nil)
                XCTFail("Unexpected success for HTTP \(status)")
            } catch {
                XCTAssertTrue(error is PolarLicenseClient.LicenseError)
                XCTAssertFalse(error.localizedDescription.contains("private server detail"))
                XCTAssertFalse(error.localizedDescription.contains("customer-key"))
            }
        }
    }
}

private final class PolarLicenseURLProtocol: URLProtocol, @unchecked Sendable {
    private static let mutex = NSLock()
    private static var responses: [(Int, String)] = []
    private static var requests: [URLRequest] = []
    static func reset(_ values: [(Int, String)]) {
        mutex.lock()
        defer { mutex.unlock() }
        responses = values
        requests = []
    }
    static func recordedRequests() -> [URLRequest] {
        mutex.lock()
        defer { mutex.unlock() }
        return requests
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var captured = request
        if captured.httpBody == nil, let stream = captured.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var bytes = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&bytes, maxLength: bytes.count)
                if count <= 0 { break }
                data.append(contentsOf: bytes.prefix(count))
            }
            captured.httpBody = data
        }
        Self.mutex.lock()
        Self.requests.append(captured)
        let (status, body) = Self.responses.isEmpty ? (500, "") : Self.responses.removeFirst()
        Self.mutex.unlock()
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
