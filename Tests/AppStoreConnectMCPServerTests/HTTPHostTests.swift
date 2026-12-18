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

    @Test func publicCard() async throws {
        let host = try HTTPHost(access: HTTPAccess(environment))
        let response = await host.route(.init(method: "GET", path: "/mcp/server-card"))
        #expect(response.statusCode == 200)
        guard case .data(let body) = response.body else {
            Issue.record("Missing server card")
            return
        }
        let card = try JSONDecoder().decode(ServerCard.self, from: body)
        try card.validate()
        #expect(card.name == HTTPHost.info.name)
        #expect(card.version == ASCMCPVersion.current)
        #expect(!String(decoding: body, as: UTF8.self).contains("auth.example.test"))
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
