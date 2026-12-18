import AppStoreConnectKit
import Foundation
import MCP

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The local HTTP host's access rule: OAuth bearer tokens, checked by RFC 7662 introspection.
struct HTTPAccess: Sendable {
    /// Sends the introspection request and returns its answer. Tests substitute a stub.
    typealias Introspect = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    let port: Int
    let endpoint: URL
    let issuer: URL
    let introspection: URL
    let subject: String
    private let basic: String
    private let introspect: Introspect
    static let scope = "asc.read"
    /// A session with no session-level delegate and the default serial delegate queue; every
    /// call refuses redirects through ``URLSession/dataRefusingRedirects(for:)``.
    private static let session = URLSession(configuration: .ephemeral)

    init(_ env: [String: String], introspect: Introspect? = nil) throws {
        func required(_ key: String) throws -> String {
            guard let value = env[key], !value.isEmpty else {
                throw ASCError.invalidConfiguration(reason: "Missing \(key) for HTTP mode.")
            }
            return value
        }
        func secureURL(_ key: String) throws -> URL {
            guard let url = URL(string: try required(key)), url.scheme == "https", url.host != nil, url.user == nil,
                url.password == nil, url.fragment == nil, url.query == nil
            else { throw ASCError.invalidConfiguration(reason: "Expected an HTTPS URL for \(key).") }
            return url
        }
        guard let number = Int(try required("ASC_HTTP_PORT")), (1024...65535).contains(number),
            !WriteTools.isEnabled(env), env["ASC_WATCH_URIS"] == nil, env["ASC_ENABLE_LOCAL_MODEL"] != "1",
            let endpoint = URL(string: "http://127.0.0.1:\(number)/mcp")
        else {
            throw ASCError.invalidConfiguration(reason: "HTTP requires an unprivileged port and read-only mode without watchers or models.")
        }
        port = number
        self.endpoint = endpoint
        self.introspect = introspect ?? { try await Self.session.dataRefusingRedirects(for: $0) }
        issuer = try secureURL("ASC_OAUTH_ISSUER")
        introspection = try secureURL("ASC_OAUTH_INTROSPECTION_URL")
        subject = try required("ASC_OAUTH_SUBJECT")
        basic = try required("ASC_OAUTH_INTROSPECTION_BASIC")
        guard Data(base64Encoded: basic) != nil else { throw ASCError.invalidConfiguration(reason: "Invalid introspection credentials.") }
    }

    func verify(_ data: Data, now: Date = Date()) -> BearerTokenValidator.Result {
        struct Claims: Decodable {
            let active: Bool
            let iss: String
            let sub: String
            let exp: Double
            let scope: String?
            let aud: Value
        }
        guard let claims = try? JSONDecoder().decode(Claims.self, from: data),
            claims.active, claims.iss == issuer.absoluteString, claims.sub == subject,
            claims.exp > now.timeIntervalSince1970
        else { return .invalidToken() }
        let audience = claims.aud.arrayValue?.compactMap(\.stringValue) ?? [claims.aud.stringValue ?? ""]
        guard audience.contains(endpoint.absoluteString) else { return .invalidToken() }
        let scopes = Set((claims.scope ?? "").split(separator: " ").map(String.init))
        guard scopes.contains(Self.scope) else { return .insufficientScope(requiredScopes: [Self.scope]) }
        return .valid(.init(audience: audience, scopes: scopes, expiresAt: Date(timeIntervalSince1970: claims.exp)))
    }

    func validator() -> BearerTokenValidator {
        BearerTokenValidator(
            resourceMetadataURL: endpoint.deletingLastPathComponent().appending(path: ".well-known/oauth-protected-resource/mcp"),
            resourceIdentifier: endpoint,
            tokenVerifier: { token, _, _ in
                guard let encoded = token.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return .invalidToken() }
                var request = URLRequest(url: introspection, timeoutInterval: 10)
                request.httpMethod = "POST"
                request.setValue("Basic " + basic, forHTTPHeaderField: "Authorization")
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                request.httpBody = Data("token=\(encoded)&token_type_hint=access_token".utf8)
                guard let (body, response) = try? await introspect(request),
                    (response as? HTTPURLResponse)?.statusCode == 200
                else { return .invalidToken() }
                return verify(body)
            }, challengeScopeProvider: { _, _ in [Self.scope] })
    }
}
