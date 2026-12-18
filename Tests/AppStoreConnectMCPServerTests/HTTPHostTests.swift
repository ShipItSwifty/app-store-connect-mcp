import Foundation
import MCP
import Testing

@testable import AppStoreConnectMCPServer

struct HTTPHostTests {
    let environment = [
        "ASC_HTTP_PORT": "18764", "ASC_OAUTH_ISSUER": "https://auth.example.test",
        "ASC_OAUTH_INTROSPECTION_URL": "https://auth.example.test/check",
        "ASC_OAUTH_SUBJECT": "example", "ASC_OAUTH_INTROSPECTION_BASIC": Data("example:example".utf8).base64EncodedString(),
    ]

    @Test func access() throws {
        let config = try HTTPAccess(environment)
        var claims: [String: Any] = [
            "active": true, "iss": config.issuer.absoluteString, "sub": "example", "scope": "asc.read",
            "exp": 200, "aud": config.endpoint.absoluteString,
        ]
        func accepted(_ fields: [String: Any]) throws -> Bool {
            config.verify(try JSONSerialization.data(withJSONObject: fields), now: Date(timeIntervalSince1970: 100)).tokenInfo != nil
        }
        #expect(try accepted(claims))
        for key in claims.keys {
            var missing = claims
            missing[key] = nil
            #expect(try !accepted(missing))
        }
        claims["aud"] = ["another"]
        #expect(try !accepted(claims))
        claims["aud"] = [config.endpoint.absoluteString]
        #expect(try accepted(claims))
        claims["exp"] = 100
        #expect(try !accepted(claims))
    }

    @Test func configuration() {
        for (key, value) in ["ASC_HTTP_PORT": "0", "ASC_ENABLE_WRITES": "1", "ASC_OAUTH_ISSUER": "http://auth.example.test"] {
            var invalid = environment
            invalid[key] = value
            #expect(throws: (any Error).self) { try HTTPAccess(invalid) }
        }
    }

    @Test func discoveryAndChallenge() async throws {
        let host = try HTTPHost(access: HTTPAccess(environment))
        let metadata = await host.route(.init(method: "GET", path: "/.well-known/oauth-protected-resource/mcp"))
        #expect(metadata.statusCode == 200)
        let response = await host.route(.init(method: "POST", headers: ["Host": "127.0.0.1:18764"], path: "/mcp"))
        #expect(response.statusCode == 401)
        #expect(response.headers["WWW-Authenticate"]?.contains("asc.read") == true)
    }
}
