import Foundation
import Testing

@testable import AppStoreConnectKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Redirects through the real `URLSession` loader against loopback servers, where the
/// platform itself decides what a redirect carries and when the task's delegate is asked.
@Suite("Loopback redirects", .serialized)
struct LoopbackRedirectTests {
    private static let json = ["Content-Type": "application/json"]

    private func client(_ server: LoopbackHTTPServer) -> AppStoreConnectClient {
        AppStoreConnectClient(
            keyID: "KEY",
            issuerID: "ISSUER",
            privateKeyData: Data("placeholder".utf8),
            serverURL: server.baseURL,
            session: URLSession(configuration: .ephemeral),
            tokenProvider: { "loopback-token" },
            retryPolicy: .disabled
        )
    }

    @Test("An authenticated request redirected to another port never reaches it with the token")
    func authenticatedRedirectToAnotherPort() async throws {
        let second = try LoopbackHTTPServer { _ in .init(status: 200, headers: Self.json, body: Data(#"{"data":[]}"#.utf8)) }
        defer { second.stop() }
        let first = try LoopbackHTTPServer { _ in
            .init(status: 302, headers: ["Location": "http://127.0.0.1:\(second.port)/v1/apps"])
        }
        defer { first.stop() }

        let error = await #expect(throws: ASCError.self) {
            _ = try await client(first).getRaw("/v1/apps")
        }
        if case .apiError(let statusCode, _)? = error {
            #expect(statusCode == 302)
        } else {
            Issue.record("expected apiError, got \(String(describing: error))")
        }
        #expect(first.requests.first?.headers["authorization"] == "Bearer loopback-token")
        #expect(second.requests.allSatisfy { $0.headers["authorization"] == nil }, "the token reached the second port")
        #expect(second.requests.isEmpty, "the redirect off the API origin is not followed")
    }

    /// Requests per worker in ``cancelDuringRedirects()``.
    private static let cancelRounds = 30

    /// swift-corelibs-foundation traps if a redirect is answered after the task was
    /// cancelled, so this cancels requests at random points while their redirects are
    /// followed and refused. Reaching the end at all is the assertion; the time limit turns
    /// a hang into a failure.
    @Test("Cancelling requests while their redirects are decided does not crash", .timeLimit(.minutes(1)))
    func cancelDuringRedirects() async throws {
        let second = try LoopbackHTTPServer { _ in .init(status: 200, headers: Self.json, body: Data(#"{"data":[]}"#.utf8)) }
        defer { second.stop() }
        let first = try LoopbackHTTPServer { request in
            switch request.target {
            case "/v1/followed": .init(status: 307, headers: ["Location": "/v1/landed"])
            case "/v1/refused": .init(status: 302, headers: ["Location": "http://127.0.0.1:\(second.port)/v1/landed"])
            default: .init(status: 200, headers: Self.json, body: Data(#"{"data":[]}"#.utf8))
            }
        }
        defer { first.stop() }
        let client = client(first)

        let clock = ContinuousClock()
        var elapsed = Duration.zero
        for _ in 0..<10 {
            elapsed += try await clock.measure { _ = try await client.getRaw("/v1/followed") }
        }
        let window = max(Int((elapsed / 10).components.attoseconds / 1_000_000_000) * 3 / 2, 1_000)

        let outcomes = await withTaskGroup(of: Int.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    var finished = 0
                    for round in 0..<Self.cancelRounds {
                        let path = (round + worker) % 4 == 0 ? "/v1/refused" : "/v1/followed"
                        let request = Task { try await client.getRaw(path) }
                        try? await Task.sleep(nanoseconds: UInt64(Int.random(in: 0...window)))
                        request.cancel()
                        _ = await request.result
                        finished += 1
                    }
                    return finished
                }
            }
            return await group.reduce(0, +)
        }
        #expect(outcomes == 8 * Self.cancelRounds)
        #expect(second.requests.allSatisfy { $0.headers["authorization"] == nil })
    }
}
