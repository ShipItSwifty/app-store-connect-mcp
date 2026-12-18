import AppStoreConnectKit
import Foundation
import MCP
@preconcurrency import NIOCore
@preconcurrency import NIOPosix
import Synchronization
import Testing

@testable import AppStoreConnectMCPServer

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private func environment(port: Int = 18764) -> [String: String] {
    [
        "ASC_HTTP_PORT": String(port), "ASC_OAUTH_ISSUER": "https://auth.example.test",
        "ASC_OAUTH_INTROSPECTION_URL": "https://auth.example.test/check",
        "ASC_OAUTH_SUBJECT": "example", "ASC_OAUTH_INTROSPECTION_BASIC": Data("example:example".utf8).base64EncodedString(),
    ]
}

private let goodToken = "good-token"

/// Records each introspection request and answers it as an authorization server would:
/// `good-token` is active with the read scope, `narrow-token` lacks it, anything else is inactive.
private final class IntrospectionStub: Sendable {
    private let seen = Mutex<[URLRequest]>([])

    var requests: [URLRequest] { seen.withLock { $0 } }

    func answer(_ request: URLRequest, endpoint: URL) throws -> (Data, URLResponse) {
        seen.withLock { $0.append(request) }
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        let token = body.split(separator: "&").first { $0.hasPrefix("token=") }.map { String($0.dropFirst(6)).removingPercentEncoding }
        var claims: [String: Any] = [
            "active": token == goodToken || token == "narrow-token", "iss": "https://auth.example.test", "sub": "example",
            "exp": Date().timeIntervalSince1970 + 600, "aud": endpoint.absoluteString,
        ]
        if token == goodToken { claims["scope"] = "openid asc.read" }
        let url = try #require(request.url)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        return (try JSONSerialization.data(withJSONObject: claims), response)
    }
}

private func makeAccess(port: Int = 18764, stub: IntrospectionStub = IntrospectionStub()) throws -> HTTPAccess {
    let endpoint = try #require(URL(string: "http://127.0.0.1:\(port)/mcp"))
    return try HTTPAccess(environment(port: port)) { try stub.answer($0, endpoint: endpoint) }
}

private func freePort() async throws -> Int {
    let probe = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .bind(host: "127.0.0.1", port: 0).get()
    let port = try #require(probe.localAddress?.port)
    try await probe.close()
    return port
}

private let toolsListBody = Data(
    #"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
        .utf8)

private func post(
    port: Int, token: String? = goodToken, headers overrides: [String: String] = [:], body: Data = toolsListBody
) async throws -> (status: Int, body: Data) {
    var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/mcp")))
    request.httpMethod = "POST"
    request.httpBody = body
    var headers = [
        "Content-Type": "application/json", "Accept": "application/json, text/event-stream",
        "MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "tools/list",
    ]
    if let token { headers["Authorization"] = "Bearer " + token }
    for (name, value) in headers.merging(overrides, uniquingKeysWith: { $1 }) {
        request.setValue(value, forHTTPHeaderField: name)
    }
    let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
    return (try #require(response as? HTTPURLResponse).statusCode, data)
}

private func withLoopbackHost(
    port requestedPort: Int? = nil,
    stub: IntrospectionStub = IntrospectionStub(),
    requestTimeout: TimeAmount? = nil,
    limiter: ConnectionLimiter? = nil,
    _ operation: @Sendable (Int) async throws -> Void
) async throws {
    let port: Int
    if let requestedPort {
        port = requestedPort
    } else {
        port = try await freePort()
    }
    var host = try HTTPHost(access: makeAccess(port: port, stub: stub))
    if let requestTimeout { host.requestTimeout = requestTimeout }
    let server = try await AppStoreConnectMCP.makeServer(environment: [:], http: true) { makeMockMCPClient([]) }
    let listener = try await host.listen(server: server, limiter: limiter)
    do {
        try await operation(port)
    } catch {
        try? await listener.close()
        await server.stop()
        throw error
    }
    try? await listener.close()
    await server.stop()
}

private struct ConditionTimedOut: Error {}

/// Waits for `condition`, which reads state another thread changes, to hold.
private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition() {
        guard ContinuousClock.now < deadline else { throw ConditionTimedOut() }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private func connect(to port: Int) async throws -> Channel {
    try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .connect(host: "127.0.0.1", port: port).get()
}

@Suite("Loopback HTTP host", .serialized)
struct HTTPHostTests {
    @Test func access() throws {
        let config = try HTTPAccess(environment())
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
        for (key, value) in [
            "ASC_HTTP_PORT": "0", "ASC_ENABLE_WRITES": "1", "ASC_OAUTH_ISSUER": "http://auth.example.test",
            "ASC_WATCH_URIS": "asc://apps/1/builds", "ASC_ENABLE_LOCAL_MODEL": "1", "ASC_OAUTH_INTROSPECTION_BASIC": "%%%",
        ] {
            var invalid = environment()
            invalid[key] = value
            #expect(throws: (any Error).self) { try HTTPAccess(invalid) }
        }
        var missing = environment()
        missing["ASC_OAUTH_SUBJECT"] = nil
        #expect(throws: (any Error).self) { try HTTPAccess(missing) }
    }

    @Test func publicCard() async throws {
        let host = try HTTPHost(access: HTTPAccess(environment()))
        let response = await host.route(.init(method: "GET", path: "/mcp/server-card"))
        #expect(response.statusCode == 200)
        guard case .data(let body) = response.body else {
            Issue.record("Missing server card")
            return
        }
        let card = try JSONDecoder().decode(ServerCard.self, from: body)
        try card.validate()
        #expect(card.name == AppStoreConnectMCP.info.name)
        #expect(card.version == ASCMCPVersion.current)
        #expect(!String(decoding: body, as: UTF8.self).contains("auth.example.test"))
    }

    @Test func discoveryAndChallenge() async throws {
        let host = try HTTPHost(access: HTTPAccess(environment()))
        let metadata = await host.route(.init(method: "GET", path: "/.well-known/oauth-protected-resource/mcp"))
        #expect(metadata.statusCode == 200)
        let response = await host.route(.init(method: "POST", headers: ["Host": "127.0.0.1:18764"], path: "/mcp"))
        #expect(response.statusCode == 401)
        #expect(response.headers["WWW-Authenticate"]?.contains("asc.read") == true)
        let other = await host.route(.init(method: "POST", headers: ["Host": "127.0.0.1:18764"], path: "/other"))
        #expect(other.statusCode == 404)
    }

    @Test("An introspected token is served the read-only catalog over a real loopback socket")
    func listsTools() async throws {
        let stub = IntrospectionStub()
        try await withLoopbackHost(stub: stub) { port in
            let (status, body) = try await post(port: port)
            #expect(status == 200)
            let result = try #require(try JSONDecoder().decode(Value.self, from: body).objectValue?["result"]?.objectValue)
            let tools = try #require(result["tools"]?.arrayValue)
            #expect(tools.contains { $0.objectValue?["name"]?.stringValue == "asc_ci_latest_failure" })
            #expect(tools.allSatisfy { $0.objectValue?["annotations"]?.objectValue?["readOnlyHint"] == .bool(true) })
        }
        let request = try #require(stub.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://auth.example.test/check")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("example:example".utf8).base64EncodedString())
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        #expect(String(decoding: request.httpBody ?? Data(), as: UTF8.self) == "token=good%2Dtoken&token_type_hint=access_token")
    }

    @Test("An inactive, missing or under-scoped token never reaches the server")
    func refusesTokens() async throws {
        try await withLoopbackHost { port in
            let inactive = try await post(port: port, token: "stale-token")
            #expect(inactive.status == 401)
            #expect(!String(decoding: inactive.body, as: UTF8.self).contains("asc_ci"))
            let missing = try await post(port: port, token: nil)
            #expect(missing.status == 401)
            let narrow = try await post(port: port, token: "narrow-token")
            #expect(narrow.status == 403)
        }
    }

    @Test("A failing introspection call reads as an invalid token")
    func introspectionFailure() async throws {
        let port = try await freePort()
        let failing = try HTTPAccess(environment(port: port)) { _ in throw URLError(.cannotConnectToHost) }
        let host = try HTTPHost(access: failing)
        let server = try await AppStoreConnectMCP.makeServer(environment: [:], http: true) { makeMockMCPClient([]) }
        let listener = try await host.listen(server: server)
        let result = try await post(port: port)
        try? await listener.close()
        await server.stop()
        #expect(result.status == 401)
    }

    @Test("A cross-origin browser request and a handshake-era client are refused")
    func refusesOriginAndRevision() async throws {
        try await withLoopbackHost { port in
            let crossOrigin = try await post(port: port, headers: ["Origin": "https://example.test"])
            #expect(crossOrigin.status == 403)
            let handshake = try await post(port: port, headers: ["MCP-Protocol-Version": "2025-11-25"])
            #expect(handshake.status == 400)
        }
    }

    @Test("Binding a port that is already taken fails and stops the server it started")
    func portInUse() async throws {
        let port = try await freePort()
        let holder = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: port).get()
        let host = try HTTPHost(access: makeAccess(port: port))
        let server = try await AppStoreConnectMCP.makeServer(environment: [:], http: true) { makeMockMCPClient([]) }
        await #expect(throws: (any Error).self) {
            _ = try await host.listen(server: server)
        }
        try await holder.close()
    }

    @Test("A body is accepted up to the limit and refused one byte past it")
    func bodyLimit() {
        var body = BoundedBody()
        let nearlyFull = body.append(Data(count: HTTPHost.maximumBodyBytes - 1))
        let full = body.append(Data(count: 1))
        let overflow = body.append(Data(count: 1))
        #expect(nearlyFull)
        #expect(full)
        #expect(!overflow)
        #expect(body.data.count == HTTPHost.maximumBodyBytes)
        var fresh = BoundedBody()
        let oversized = fresh.append(Data(count: HTTPHost.maximumBodyBytes + 1))
        #expect(!oversized)
        #expect(fresh.data.isEmpty)
    }

    @Test("An oversized request is answered 413")
    func oversizedRequest() async throws {
        try await withLoopbackHost { port in
            let result = try await post(port: port, body: Data(count: HTTPHost.maximumBodyBytes + 1))
            #expect(result.status == 413)
        }
    }

    @Test("A connection that never sends a request is closed after the deadline", .timeLimit(.minutes(1)))
    func silentConnectionClosed() async throws {
        try await withLoopbackHost(requestTimeout: .milliseconds(200)) { port in
            let silent = try await connect(to: port)
            try await silent.closeFuture.get()
            let served = try await post(port: port)
            #expect(served.status == 200)
        }
    }

    @Test("Connections past the limit are closed on arrival, and a freed slot is reused", .timeLimit(.minutes(1)))
    func connectionLimit() async throws {
        let limiter = ConnectionLimiter(maximum: 2)
        try await withLoopbackHost(limiter: limiter) { port in
            let first = try await connect(to: port)
            let second = try await connect(to: port)
            try await waitUntil { limiter.open == 2 }
            let third = try await connect(to: port)
            try await third.closeFuture.get()
            #expect(first.isActive)
            #expect(second.isActive)
            #expect(limiter.open == 2)
            try await first.close()
            try await waitUntil { limiter.open == 1 }
            let served = try await post(port: port)
            #expect(served.status == 200)
            try await second.close()
        }
    }

    @Test("The port can be bound again right after a served request, with no wait for TIME_WAIT")
    func rebindAfterServing() async throws {
        let port = try await freePort()
        try await withLoopbackHost(port: port) { port in
            let served = try await post(port: port)
            #expect(served.status == 200)
        }
        try await withLoopbackHost(port: port) { port in
            let served = try await post(port: port)
            #expect(served.status == 200)
        }
    }
}
