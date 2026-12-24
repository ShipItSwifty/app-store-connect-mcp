#if os(macOS)
import Foundation

@testable import AppStoreConnectKit

/// Minimal FIFO-queued `URLProtocol` mock for the upload-kit tests (test targets
/// don't share code, so this mirrors the one in `AppStoreConnectKitTests`).
final class UploadMockURLProtocol: URLProtocol {
    struct Canned: Sendable {
        let statusCode: Int
        let body: Data
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var queue: [Canned] = []

    nonisolated(unsafe) private static var urls: [URL] = []

    /// The URLs requested since the responses were last set.
    static var requestedURLs: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return urls
    }

    private static func record(_ url: URL?) {
        lock.lock()
        defer { lock.unlock() }
        if let url { urls.append(url) }
    }

    static func setResponses(_ responses: [Canned]) {
        lock.lock()
        defer { lock.unlock() }
        urls = []
        queue = responses
    }

    private static func next() -> Canned {
        lock.lock()
        defer { lock.unlock() }
        return queue.isEmpty ? Canned(statusCode: 500, body: Data("no mock".utf8)) : queue.removeFirst()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.record(request.url)
        let canned = Self.next()
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: canned.statusCode,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: canned.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

func makeMockUploadClient(_ responses: [UploadMockURLProtocol.Canned]) -> AppStoreConnectClient {
    UploadMockURLProtocol.setResponses(responses)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [UploadMockURLProtocol.self]
    let session = URLSession(configuration: configuration)
    return AppStoreConnectClient(
        keyID: "KEY",
        issuerID: "ISSUER",
        privateKeyData: Data("placeholder".utf8),
        session: session,
        tokenProvider: { "test-token" }
    )
}

func uploadJSON(_ object: Any, statusCode: Int = 200) -> UploadMockURLProtocol.Canned {
    .init(statusCode: statusCode, body: try! JSONSerialization.data(withJSONObject: object))
}
#endif
