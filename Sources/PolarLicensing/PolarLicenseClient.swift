import Foundation

public protocol LicenseService: Sendable {
    func activate(key: String, label: String) async throws -> PolarLicenseClient.ActivationResponse
    func validate(key: String, activationId: String?) async throws -> PolarLicenseClient.ValidationResponse
    func deactivate(key: String, activationId: String) async throws
}

public struct PolarLicenseClient: LicenseService, Sendable {
    public let organizationId: String
    public let benefitId: String
    public let baseURL: URL
    private let session: URLSession

    public init(organizationId: String, benefitId: String, useSandbox: Bool = false, session: URLSession = .shared) {
        self.organizationId = organizationId
        self.benefitId = benefitId
        self.baseURL = URL(string: useSandbox ? "https://sandbox-api.polar.sh/v1" : "https://api.polar.sh/v1")!
        self.session = session
    }

    public struct ActivationResponse: Codable, Sendable {
        public let id: String
        public let licenseKeyId: String
        public init(id: String, licenseKeyId: String) {
            self.id = id
            self.licenseKeyId = licenseKeyId
        }
        enum CodingKeys: String, CodingKey {
            case id
            case licenseKeyId = "license_key_id"
        }
    }

    public struct ValidationResponse: Codable, Sendable {
        public let id: String
        public let benefitId: String
        public let status: String
        public let expiresAt: String?
        public let activation: ActivationResponse?
        public init(id: String, benefitId: String, status: String, expiresAt: String?, activation: ActivationResponse?) {
            self.id = id
            self.benefitId = benefitId
            self.status = status
            self.expiresAt = expiresAt
            self.activation = activation
        }
        enum CodingKeys: String, CodingKey {
            case id, status, activation
            case benefitId = "benefit_id"
            case expiresAt = "expires_at"
        }
    }

    public enum LicenseError: Error, LocalizedError {
        case invalidKey, wrongBenefit, activationLimit, badRequest, rateLimited
        case server(Int)
        case invalidResponse
        public var errorDescription: String? {
            switch self {
            case .wrongBenefit:
                return "This key does not match the configured license benefit. Contact app support."
            case .invalidKey: return "This license is invalid, expired, or revoked."
            case .activationLimit: return "Activation was denied. Check your device limit in Polar."
            case .badRequest: return "Polar couldn't accept this license request. Check your key and try again."
            case .rateLimited: return "Too many license requests. Wait a moment and try again."
            case .server(let code): return "License verification is unavailable (HTTP \(code)). Try again."
            case .invalidResponse: return "Polar returned an invalid license response. Try again."
            }
        }
    }

    public func activate(key: String, label: String) async throws -> ActivationResponse {
        struct Payload: Encodable {
            let key: String
            let organizationId: String
            let label: String

            enum CodingKeys: String, CodingKey {
                case key, label
                case organizationId = "organization_id"
            }
        }
        return try await post(path: "activate", body: Payload(key: key, organizationId: organizationId, label: label))
    }

    public func validate(key: String, activationId: String?) async throws -> ValidationResponse {
        struct Payload: Encodable {
            let key: String
            let organizationId: String
            let benefitId: String
            let activationId: String?

            enum CodingKeys: String, CodingKey {
                case key
                case organizationId = "organization_id"
                case benefitId = "benefit_id"
                case activationId = "activation_id"
            }
        }
        return try await post(
            path: "validate",
            body: Payload(key: key, organizationId: organizationId, benefitId: benefitId, activationId: activationId)
        )
    }

    public func deactivate(key: String, activationId: String) async throws {
        struct Payload: Encodable {
            let key: String
            let organizationId: String
            let activationId: String

            enum CodingKeys: String, CodingKey {
                case key
                case organizationId = "organization_id"
                case activationId = "activation_id"
            }
        }
        let _: EmptyResponse = try await post(
            path: "deactivate", body: Payload(key: key, organizationId: organizationId, activationId: activationId),
            empty: true)
    }

    private struct APIError: Decodable { let detail: String? }
    private struct EmptyResponse: Decodable {}
    private func post<T: Encodable, R: Decodable>(path: String, body: T, empty: Bool = false) async throws -> R {
        var request = URLRequest(url: baseURL.appendingPathComponent("customer-portal/license-keys/\(path)"))
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("2026-10", forHTTPHeaderField: "Polar-Version")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw LicenseError.invalidResponse }
        switch response.statusCode {
        case 200...299:
            if empty, let result = EmptyResponse() as? R { return result }
            do { return try JSONDecoder().decode(R.self, from: data) } catch { throw LicenseError.invalidResponse }
        case 400, 422: throw LicenseError.badRequest
        case 401, 404:
            if let failure = try? JSONDecoder().decode(APIError.self, from: data),
                failure.detail == "License key does not match given benefit."
            {
                throw LicenseError.wrongBenefit
            }
            throw LicenseError.invalidKey
        case 403: throw LicenseError.activationLimit
        case 429: throw LicenseError.rateLimited
        default: throw LicenseError.server(response.statusCode)
        }
    }
}
