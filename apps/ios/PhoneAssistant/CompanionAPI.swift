import Foundation
import Security
import CryptoKit

enum ClientError: LocalizedError {
    case message(String)
    case http(Int, String)
    case certificateMismatch
    var errorDescription: String? {
        switch self {
        case .message(let text), .http(_, let text): return text
        case .certificateMismatch: return "电脑证书与配对指纹不一致，连接已阻止。请在电脑上核对证书指纹和地址。"
        }
    }
    var requiresPairing: Bool { if case .http(401, _) = self { return true }; return false }
    var rejectedSubmission: Bool {
        if case .http(let status, _) = self { return [400, 401, 403, 404, 409, 413, 422].contains(status) }
        return false
    }
}

protocol CompanionTransport: Sendable {
    func get<T: Decodable & Sendable>(_ path: String, as: T.Type) async throws -> T
    func post<T: Decodable & Sendable, B: Encodable & Sendable>(_ path: String, body: B, as: T.Type) async throws -> T
    func put<T: Decodable & Sendable, B: Encodable & Sendable>(_ path: String, body: B, as: T.Type) async throws -> T
    func events(after: Int, interrupt: Bool) async -> URLSessionWebSocketTask
    func close() async
}

enum ChatInterrupt {
    // Same small ASCII alphabet and length as the companion request ID.
    static func frame(_ id: String) -> String? {
        guard (1...100).contains(id.utf8.count), id.utf8.allSatisfy({
            switch $0 {
            case 45, 48...57, 65...90, 95, 97...122: true
            default: false
            }
        }) else { return nil }
        return "stop " + id
    }
}

final class PinnedTrust: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let fingerprint: String
    private let host: String
    private let lock = NSLock()
    private var mismatched = false
    var rejectedPin: Bool { lock.withLock { mismatched } }
    init(fingerprint: String, host: String) {
        self.fingerprint = fingerprint
        self.host = host
    }
    // Pairing codes and authorization headers must never follow a redirect.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host == host,
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let der = SecCertificateCopyData(leaf) as Data
        let actual = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
        lock.withLock { mismatched = actual != fingerprint }
        // Trust only the exact certificate manually paired from the desktop.
        guard actual == fingerprint else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

actor CompanionAPI: CompanionTransport {
    private let base: URL
    private let token: String
    private let session: URLSession
    private let trust: PinnedTrust
    init(config: ConnectionConfig) throws {
        guard let components = URLComponents(string: config.address.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme == "https", let host = components.host, !host.isEmpty,
              components.port == nil || (1...65535).contains(components.port!),
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/",
              let url = components.url else {
            throw ClientError.message("请输入 https://电脑地址:4319，不能包含路径或账号。")
        }
        let fingerprint = config.fingerprint.lowercased().replacingOccurrences(of: ":", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard fingerprint.count == 64, fingerprint.allSatisfy({ $0.isHexDigit && $0.isASCII }) else {
            throw ClientError.message("证书指纹必须是电脑显示的 64 位 SHA-256。")
        }
        base = url
        token = config.token
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        trust = PinnedTrust(fingerprint: fingerprint, host: host)
        session = URLSession(configuration: configuration, delegate: trust, delegateQueue: nil)
    }
    private func request(_ path: String) -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent(path))
        if !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        return request
    }
    private func decode<T: Decodable & Sendable>(_ request: URLRequest, as: T.Type) async throws -> T {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            // URLSession surfaces a rejected server-trust challenge as a
            // cancellation on some iOS versions. Preserve real task cancellation.
            if !Task.isCancelled && trust.rejectedPin && (error is CancellationError || error is URLError) {
                throw ClientError.certificateMismatch
            }
            throw error
        }
        guard let http = response as? HTTPURLResponse else { throw ClientError.message("电脑返回了无效响应。") }
        guard (200..<300).contains(http.statusCode) else {
            let error = (try? JSONSerialization.jsonObject(with: data)) as? [String: String]
            throw ClientError.http(http.statusCode, error?["error"] ?? "电脑服务返回错误（\(http.statusCode)）。")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
    func get<T: Decodable & Sendable>(_ path: String, as: T.Type) async throws -> T {
        try await decode(request(path), as: T.self)
    }
    func post<T: Decodable & Sendable, B: Encodable & Sendable>(_ path: String, body: B, as: T.Type) async throws -> T {
        try await write("POST", path: path, body: body, as: T.self)
    }
    func put<T: Decodable & Sendable, B: Encodable & Sendable>(_ path: String, body: B, as: T.Type) async throws -> T {
        try await write("PUT", path: path, body: body, as: T.self)
    }
    private func write<T: Decodable & Sendable, B: Encodable & Sendable>(_ method: String, path: String, body: B, as: T.Type) async throws -> T {
        var request = request(path)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        if body is ImageChatUpload { encoder.outputFormatting = .withoutEscapingSlashes }
        request.httpBody = try encoder.encode(body)
        return try await decode(request, as: T.self)
    }
    func events(after: Int, interrupt: Bool) -> URLSessionWebSocketTask {
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        components.scheme = "wss"
        components.path = "/v1/events"
        components.queryItems = [URLQueryItem(name: "after", value: String(after))]
        if interrupt { components.queryItems?.append(URLQueryItem(name: "interrupt", value: "1")) }
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let socket = session.webSocketTask(with: request)
        socket.resume()
        return socket
    }
    func close() { session.invalidateAndCancel() }
}

enum CredentialStore {
    private static let service = "com.phoneassistant.connection"
    static func load() -> ConnectionConfig? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: "primary",
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(ConnectionConfig.self, from: data)
    }
    static func clear() throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: "primary"]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ClientError.message("未能清除钥匙串中的设备凭证，请解锁后重试。")
        }
    }
    static func save(_ config: ConnectionConfig) throws {
        let data = try JSONEncoder().encode(config)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: "primary"]
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var entry = query
            entry[kSecValueData as String] = data
            entry[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(entry as CFDictionary, nil) == errSecSuccess else {
                throw ClientError.message("无法保存设备凭证。")
            }
        } else if status != errSecSuccess { throw ClientError.message("无法更新设备凭证。") }
    }
}
