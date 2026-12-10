//
//  PlusStoreAPI.swift
//  Feather
//
//  Typed client for the idk plus edge Worker. Mirrors the routes implemented in
//  `worker/worker.js`; keep the two in step.
//
//  Deliberately uses plain URLSession + Codable rather than pulling in a
//  networking dependency: Feather already carries Nuke, Vapor, IDeviceSwift and
//  Zsign, and the fork should not add weight upstream maintainers must carry.
//

import Foundation

// MARK: - Wire types

struct PSGate: Codable, Equatable {
    let valid: Bool
    let reason: String?
    let deviceName: String?
    let udidMasked: String?
    let expiresAt: Date?
    let signingReady: Bool?

    enum CodingKeys: String, CodingKey {
        case valid, reason
        case deviceName = "device_name"
        case udidMasked = "udid_masked"
        case expiresAt = "expires_at"
        case signingReady = "signing_ready"
    }
}

struct PSApp: Codable, Identifiable, Hashable {
    let id: String
    let slug: String
    let nameAr: String
    let nameEn: String
    let subtitleAr: String?
    let subtitleEn: String?
    let accentHex: String
    let iconURL: URL?
    let build: Build

    struct Build: Codable, Hashable {
        let id: String
        let version: String
        let buildNumber: Int
        let minOS: String
        let sizeBytes: Int64
        let releaseNotesAr: String?

        enum CodingKeys: String, CodingKey {
            case id, version
            case buildNumber = "build_number"
            case minOS = "min_os"
            case sizeBytes = "size_bytes"
            case releaseNotesAr = "release_notes_ar"
        }

        var sizeLabel: String {
            ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
        }
    }

    enum CodingKeys: String, CodingKey {
        case id, slug, build
        case nameAr = "name_ar"
        case nameEn = "name_en"
        case subtitleAr = "subtitle_ar"
        case subtitleEn = "subtitle_en"
        case accentHex = "accent_hex"
        case iconURL = "icon_url"
    }

    /// Display name respecting the current app language.
    var displayName: String {
        let isArabic = Locale.current.language.languageCode?.identifier == "ar"
        return isArabic ? nameAr : nameEn
    }
}

enum PSGateFailure: Error, Equatable {
    case notRegistered
    case pending
    case suspended
    case expired
    case offline
    case server(String)

    /// Arabic copy. Upstream Feather localizes via Localizable.xcstrings; these
    /// keys are added there too (see patches/README.md) so the text follows the
    /// user's language rather than being hardcoded Arabic.
    var messageKey: String {
        switch self {
        case .notRegistered: return "You are not registered in the control panel"
        case .pending:       return "Activation is pending review"
        case .suspended:     return "Your device activation has been suspended"
        case .expired:       return "Activation expired"
        case .offline:       return "Could not reach the server"
        case .server:        return "Register your device with support to activate"
        }
    }

    var detailKey: String {
        switch self {
        case .notRegistered:
            return "Send your device UDID to support so it can be registered."
        case .pending:
            return "Your device is registered but no signing certificate has been issued yet."
        case .suspended:
            return "Contact support to restore access."
        case .expired:
            return "Renew your subscription to receive a new certificate."
        case .offline:
            return "Check your internet connection and try again."
        case .server(let detail):
            return detail
        }
    }

    static func from(reason: String?) -> PSGateFailure {
        switch reason {
        case "unknown_device", "missing_token": return .notRegistered
        case "status_pending":                  return .pending
        case "status_suspended":                return .suspended
        case "status_expired", "expired":       return .expired
        default:                                return .notRegistered
        }
    }
}

// MARK: - Errors

enum PSAPIError: LocalizedError {
    case notEntitled(String)
    case unauthorized
    case transport
    case decoding
    case server(Int, String)

    var errorDescription: String? {
        switch self {
        case .notEntitled(let why): return why
        case .unauthorized:         return "Session is no longer valid."
        case .transport:            return "Could not reach the server."
        case .decoding:             return "Unexpected response from the server."
        case .server(let code, let message): return "Server error \(code): \(message)"
        }
    }
}

// MARK: - Client

actor PlusStoreAPI {

    static let shared = PlusStoreAPI()

    private let session: URLSession
    private let decoder: JSONDecoder

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = PlusStoreConfig.gateTimeout
        config.timeoutIntervalForResource = 900     // large IPA downloads
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpAdditionalHeaders = ["accept": "application/json"]
        self.session = URLSession(configuration: config)

        // Supabase returns fractional-second timestamps; the stock .iso8601
        // strategy rejects them outright, so a custom strategy is required.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let raw = try decoder.singleValueContainer().decode(String.self)
            let withFraction = ISO8601DateFormatter()
            withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let plain = ISO8601DateFormatter()
            plain.formatOptions = [.withInternetDateTime]
            if let date = withFraction.date(from: raw) ?? plain.date(from: raw) { return date }
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "Unrecognised timestamp: \(raw)")
            )
        }
        self.decoder = decoder
    }

    // MARK: Token

    private var token: String? {
        UserDefaults.standard.string(forKey: PlusStoreConfig.Keys.deviceToken)
    }

    func storeToken(_ value: String) {
        UserDefaults.standard.set(value, forKey: PlusStoreConfig.Keys.deviceToken)
    }

    func clearToken() {
        UserDefaults.standard.removeObject(forKey: PlusStoreConfig.Keys.deviceToken)
    }

    // MARK: Requests

    private func request(_ path: String, method: String = "GET", body: Data? = nil) -> URLRequest {
        var req = URLRequest(url: PlusStoreConfig.apiBase.appendingPathComponent(path))
        req.httpMethod = method
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "authorization") }
        if body != nil { req.setValue("application/json", forHTTPHeaderField: "content-type") }
        req.httpBody = body
        return req
    }

    private func send<T: Decodable>(_ req: URLRequest, as type: T.Type) async throws -> T {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw PSAPIError.transport
        }
        guard let http = response as? HTTPURLResponse else { throw PSAPIError.transport }

        switch http.statusCode {
        case 200...299:
            do { return try decoder.decode(T.self, from: data) }
            catch { throw PSAPIError.decoding }
        case 401:
            throw PSAPIError.unauthorized
        case 403:
            let reason = Self.stringField("reason", in: data)
            throw PSAPIError.notEntitled(PSGateFailure.from(reason: reason).detailKey)
        default:
            throw PSAPIError.server(http.statusCode,
                                    Self.stringField("message", in: data) ?? "unknown")
        }
    }

    private static func stringField(_ key: String, in data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any],
              let value = dict[key] as? String else { return nil }
        return value
    }

    // MARK: Public surface

    /// Launch gate. Throws `PSAPIError.notEntitled` carrying a user-facing
    /// reason when the device should be locked out.
    func verify() async throws -> PSGate {
        guard token != nil else {
            throw PSAPIError.notEntitled(PSGateFailure.notRegistered.detailKey)
        }
        let req = request("v1/verify", method: "POST", body: Data("{}".utf8))
        return try await send(req, as: PSGate.self)
    }

    func catalog() async throws -> [PSApp] {
        struct Reply: Decodable { let apps: [PSApp] }
        return try await send(request("v1/catalog"), as: Reply.self).apps
    }

    /// Resolves the short-lived signed download URL for a build. Feather hands
    /// the resulting URL to its own DownloadManager, so the fork only needs the
    /// redirect target — not the bytes.
    func resolveInstallURL(buildID: String) async throws -> URL {
        var req = request("v1/install/\(buildID)")
        req.httpMethod = "GET"

        let noRedirect = URLSession(configuration: {
            let c = URLSessionConfiguration.ephemeral
            c.httpShouldSetCookies = false
            return c
        }(), delegate: PSNoRedirect(), delegateQueue: nil)

        let (_, response) = try await noRedirect.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw PSAPIError.transport }

        if http.statusCode == 302 || http.statusCode == 307,
           let location = http.value(forHTTPHeaderField: "location"),
           let url = URL(string: location) {
            return url
        }
        if http.statusCode == 403 {
            throw PSAPIError.notEntitled("This app is not available for your device.")
        }
        throw PSAPIError.server(http.statusCode, "No download URL was issued.")
    }

    /// One-time signing material for this device. Feather's own certificate
    /// importer consumes the result, so the fork reuses all upstream signing UI.
    struct SigningMaterial: Decodable {
        let p12Base64: String
        let p12Password: String
        let provisionBase64: String
        let expiresAt: Date

        enum CodingKeys: String, CodingKey {
            case p12Base64 = "p12_base64"
            case p12Password = "p12_password"
            case provisionBase64 = "provision_base64"
            case expiresAt = "expires_at"
        }
    }

    func signingMaterial() async throws -> SigningMaterial {
        let req = request("v1/signing-material", method: "POST", body: Data("{}".utf8))
        return try await send(req, as: SigningMaterial.self)
    }
}

/// Prevents URLSession from following the storage redirect so the signed
/// Location header can be captured instead.
final class PSNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
