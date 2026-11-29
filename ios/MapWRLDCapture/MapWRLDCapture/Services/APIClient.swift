import Foundation
import Security

/// Device token lives in the Keychain (this-device-only). Nothing secret is compiled into the app:
/// the token is pasted once during pairing (issued by scripts/field/issue-token.ts).
enum Keychain {
    private static let service = "org.mapwrld.capture"

    static func set(_ value: String?, for account: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        guard let value, !value.isEmpty else { return }
        var item = base
        item[kSecValueData as String] = Data(value.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }

    static func get(_ account: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

enum APIError: LocalizedError {
    case notPaired
    case http(Int, String)
    case sessionExpired
    case offline(String)

    var errorDescription: String? {
        switch self {
        case .notPaired: "Pair this phone in Settings first."
        case .http(let code, let message): "Server \(code): \(message)"
        case .sessionExpired: "Capture session expired."
        case .offline(let why): "Offline: \(why)"
        }
    }

    /// Worth retrying later (network, server hiccup) as opposed to a request the server rejected.
    var isTransient: Bool {
        switch self {
        case .offline, .sessionExpired: true
        case .http(let code, _): code >= 500 || code == 429 || code == 408
        case .notPaired: false
        }
    }
}

struct APIClient {
    var baseURL: URL
    var token: String

    static func fromSettings() -> APIClient? {
        var token = Keychain.get("deviceToken")
        #if DEBUG
        // unsigned simulator builds cannot write the Keychain; debug runs may pass the token instead
        token = token ?? ProcessInfo.processInfo.environment["MWRLD_TOKEN"]
        #endif
        guard let base = UserDefaults.standard.string(forKey: "serverURL").flatMap(URL.init(string:)),
              let token, !token.isEmpty else { return nil }
        return APIClient(baseURL: base, token: token)
    }

    private func request(_ path: String, method: String = "GET", query: [String: String] = [:], body: Encodable? = nil) throws -> URLRequest {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        var request = URLRequest(url: components.url!, timeoutInterval: 30)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(AnyEncodable(body))
        }
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw APIError.offline("no HTTP response") }
            if http.statusCode == 410 { throw APIError.sessionExpired }
            guard (200..<300).contains(http.statusCode) else {
                let message = (try? JSONDecoder().decode([String: String].self, from: data))?["error"] ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
                throw APIError.http(http.statusCode, message)
            }
            return (data, http)
        } catch let error as APIError {
            throw error
        } catch {
            throw APIError.offline(error.localizedDescription)
        }
    }

    func package(buildingId: String) async throws -> (BuildingPackage, Data) {
        let (data, _) = try await send(request("api/field/buildings/\(buildingId)/package"))
        return (try JSONDecoder().decode(BuildingPackage.self, from: data), data)
    }

    func openSession(buildingId: String, clientSessionId: String) async throws -> SessionDTO {
        let (data, _) = try await send(request("api/field/sessions", method: "POST", body: ["clientSessionId": clientSessionId, "buildingId": buildingId]))
        return try JSONDecoder().decode(SessionReply.self, from: data).session
    }

    func renewSession(_ id: String) async throws -> SessionDTO {
        let (data, _) = try await send(request("api/field/sessions/\(id)/renew", method: "POST"))
        return try JSONDecoder().decode(SessionReply.self, from: data).session
    }

    func register(_ payload: RegisterPayload) async throws -> RegisterReply {
        let (data, _) = try await send(request("api/field/captures", method: "POST", body: payload))
        return try JSONDecoder().decode(RegisterReply.self, from: data)
    }

    func complete(captureId: String) async throws -> CompleteReply {
        let (data, _) = try await send(request("api/field/captures/\(captureId)/complete", method: "POST"))
        return try JSONDecoder().decode(CompleteReply.self, from: data)
    }

    func status(buildingId: String, surfaceId: String) async throws -> SurfaceStatus {
        let (data, _) = try await send(request("api/field/surfaces/status", query: ["buildingId": buildingId, "surfaceId": surfaceId]))
        return try JSONDecoder().decode(SurfaceStatus.self, from: data)
    }

    /// PUT a stored file to a signed URL. Streams from disk; the URL carries its own authorisation.
    func put(file: URL, to target: UploadTarget) async throws {
        guard let url = URL(string: target.url) else { throw APIError.http(0, "bad upload URL") }
        var request = URLRequest(url: url, timeoutInterval: 300)
        request.httpMethod = target.method
        for (key, value) in target.headers { request.setValue(value, forHTTPHeaderField: key) }
        do {
            let (_, response) = try await URLSession.shared.upload(for: request, fromFile: file)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code) else { throw APIError.http(code, "upload of \(target.name) rejected") }
        } catch let error as APIError {
            throw error
        } catch {
            throw APIError.offline(error.localizedDescription)
        }
    }
}

struct RegisterPayload: Encodable {
    struct File: Encodable { var name: String; var sha256: String; var bytes: Int; var contentType: String }
    var captureId: String
    var sessionId: String
    var surfaceIds: [String]
    var imageSha256: String
    var files: [File]
    var metadata: CaptureDocument
}

private struct AnyEncodable: Encodable {
    let value: Encodable
    init(_ value: Encodable) { self.value = value }
    func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
}
