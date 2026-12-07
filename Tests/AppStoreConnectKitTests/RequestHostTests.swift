import Foundation
import Testing

@testable import AppStoreConnectKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What one mocked request looked like when it arrived.
struct SeenRequest: Sendable {
    let url: String
    let authorization: String?
}

/// The API credential goes only to the API origin, and downloads go only to `https` hosts
/// that an App Store Connect response named.
@Suite("Request hosts", .serialized)
struct RequestHostTests {
    private static let apiURL = URL(string: "https://api.example.test")

    /// A client on `https://api.example.test` (or `serverURL`) that records every request
    /// that reaches the network and answers it with `answer`.
    private func client(
        seen: LockedBox<[SeenRequest]>,
        serverURL: URL? = apiURL,
        _ answer: @escaping @Sendable (URLRequest) -> MockHTTPResponse
    ) -> AppStoreConnectClient {
        makeClientAnswering(serverURL: serverURL) { request in
            seen.mutate {
                $0.append(
                    SeenRequest(
                        url: request.url?.absoluteString ?? "",
                        authorization: request.value(forHTTPHeaderField: "Authorization")
                    )
                )
            }
            return answer(request)
        }
    }

    private func page(ids: [String], next: String?) -> MockHTTPResponse {
        var body: [String: Any] = ["data": ids.map { ["id": $0] }]
        if let next { body["links"] = ["next": next] }
        return .json(body)
    }

    // MARK: - Authenticated requests

    @Test(
        "A links.next on another origin is not followed, so the token never reaches it",
        arguments: [
            "https://downloads.example.test/v1/ciProducts?cursor=2",
            "http://api.example.test/v1/ciProducts?cursor=2",
            "https://api.example.test:8443/v1/ciProducts?cursor=2",
        ]
    )
    func crossOriginNextIsRefused(next: String) async throws {
        let seen = LockedBox<[SeenRequest]>([])
        let client = client(seen: seen) { request in
            request.url?.query?.contains("cursor=2") == true
                ? page(ids: ["c"], next: nil)
                : page(ids: ["a", "b"], next: next)
        }

        let error = await #expect(throws: ASCError.self) {
            let _: ASCListResponse<CIProduct> = try await client.getAll("/v1/ciProducts", limit: 100)
        }
        guard case .invalidConfiguration(let reason)? = error else {
            Issue.record("expected invalidConfiguration, got \(String(describing: error))")
            return
        }
        #expect(reason.contains("https://api.example.test"))
        #expect(seen.value.count == 1)
        #expect(seen.value.allSatisfy { $0.url.hasPrefix("https://api.example.test/v1/ciProducts?") })
    }

    @Test("A links.next on the API origin is followed behind a proxy path prefix")
    func proxyPrefixNextIsFollowed() async throws {
        let seen = LockedBox<[SeenRequest]>([])
        let proxy = URL(string: "https://api.example.test/asc-proxy")
        let client = client(seen: seen, serverURL: proxy) { request in
            request.url?.query?.contains("cursor=2") == true
                ? page(ids: ["c"], next: nil)
                : page(ids: ["a", "b"], next: "https://API.example.test:443/asc-proxy/v1/ciProducts?cursor=2")
        }

        let products: ASCListResponse<CIProduct> = try await client.getAll("/v1/ciProducts", limit: 100)
        #expect(products.data.map(\.id) == ["a", "b", "c"])
        #expect(seen.value.count == 2)
        #expect(seen.value.allSatisfy { $0.authorization == "Bearer test-token" })
    }

    @Test("An authenticated request redirected to another host is not followed")
    func authenticatedRedirectOffHostIsRefused() async throws {
        let seen = LockedBox<[SeenRequest]>([])
        let client = client(seen: seen) { request in
            request.url?.host == "api.example.test"
                ? .redirect(statusCode: 302, location: "https://downloads.example.test/v1/apps")
                : .json(["data": []])
        }

        let error = await #expect(throws: ASCError.self) {
            _ = try await client.getRaw("/v1/apps")
        }
        guard case .apiError(let statusCode, let body)? = error else {
            Issue.record("expected apiError, got \(String(describing: error))")
            return
        }
        #expect(statusCode == 302)
        #expect(body.contains("https://downloads.example.test"))
        #expect(seen.value.map(\.url) == ["https://api.example.test/v1/apps"])
    }

    @Test("An authenticated request redirected within the API origin is followed")
    func authenticatedRedirectOnHostIsFollowed() async throws {
        let seen = LockedBox<[SeenRequest]>([])
        let client = client(seen: seen) { request in
            request.url?.query == nil
                ? .redirect(statusCode: 307, location: "/v1/apps?moved=1")
                : .json(["data": [["id": "app-1"]]])
        }

        let body = try await client.getRaw("/v1/apps")
        #expect(String(decoding: body, as: UTF8.self).contains("app-1"))
        #expect(seen.value.map(\.url) == ["https://api.example.test/v1/apps", "https://api.example.test/v1/apps?moved=1"])
    }

    // MARK: - Downloads

    @Test("A download from a host no response named is refused without a request")
    func unnamedDownloadHostIsRefused() async {
        let seen = LockedBox<[SeenRequest]>([])
        let client = client(seen: seen) { _ in .response(statusCode: 200, headers: [:], body: Data("log".utf8)) }

        let error = await #expect(throws: ASCError.self) {
            _ = try await client.downloadArtifact(from: "https://downloads.example.test/logs/xcodebuild.log")
        }
        guard case .invalidConfiguration(let reason)? = error else {
            Issue.record("expected invalidConfiguration, got \(String(describing: error))")
            return
        }
        #expect(reason.contains("downloads.example.test"))
        #expect(seen.value.isEmpty)
    }

    @Test("A download from a host an artifact list named is fetched without an Authorization header")
    func namedDownloadHostIsFetchedWithoutCredential() async throws {
        let seen = LockedBox<[SeenRequest]>([])
        let client = client(seen: seen) { request in
            request.url?.host == "api.example.test"
                ? artifactsNaming("https://downloads.example.test/logs/xcodebuild.log")
                : .response(statusCode: 200, headers: [:], body: Data("hello logs".utf8))
        }

        _ = try await client.ciArtifacts(buildActionID: "act-1")
        let data = try await client.downloadArtifact(from: "https://downloads.example.test/logs/xcodebuild.log")

        #expect(String(decoding: data, as: UTF8.self) == "hello logs")
        #expect(seen.value.count == 2)
        // The API request carried the token, so its absence on the download is the client's doing.
        #expect(seen.value.first?.authorization == "Bearer test-token")
        #expect(seen.value.last?.url == "https://downloads.example.test/logs/xcodebuild.log")
        #expect(seen.value.last?.authorization == nil)
    }

    @Test(
        "A download URL that is not plain https to a named host is refused without a request",
        arguments: [
            "http://downloads.example.test/logs/xcodebuild.log",
            "https://user:secret@downloads.example.test/logs/xcodebuild.log",
            "https://plain.example.test/logs/xcodebuild.log",
            "ftp://downloads.example.test/logs/xcodebuild.log",
        ]
    )
    func nonHTTPSDownloadIsRefused(url: String) async throws {
        let seen = LockedBox<[SeenRequest]>([])
        let client = client(seen: seen) { request in
            // The response names one https host and one plain http host; only the first
            // becomes a download host.
            request.url?.host == "api.example.test"
                ? .json([
                    "data": [
                        ["id": "ar-1", "attributes": ["downloadUrl": "https://downloads.example.test/logs/xcodebuild.log"]],
                        ["id": "ar-2", "attributes": ["downloadUrl": "http://plain.example.test/logs/xcodebuild.log"]],
                    ]
                ])
                : .response(statusCode: 200, headers: [:], body: Data("log".utf8))
        }

        _ = try await client.ciArtifacts(buildActionID: "act-1")
        await #expect(throws: ASCError.self) {
            _ = try await client.downloadArtifact(from: url)
        }
        #expect(seen.value.count == 1, "only the artifact list was requested")
    }

    @Test("An analytics segment list names its download host")
    func segmentListNamesHost() async throws {
        let seen = LockedBox<[SeenRequest]>([])
        let client = client(seen: seen) { request in
            request.url?.host == "api.example.test"
                ? .json(["data": [["id": "seg-1", "attributes": ["url": "https://reports.example.test/seg.csv"]]]])
                : .response(statusCode: 200, headers: [:], body: Data("Date,Installs\n2026-01-02,9\n".utf8))
        }

        await #expect(throws: ASCError.self) {
            _ = try await client.downloadAnalyticsSegment(url: "https://reports.example.test/seg.csv")
        }
        _ = try await client.analyticsReportSegments(instanceID: "inst-1")
        let table = try await client.downloadAnalyticsSegment(url: "https://reports.example.test/seg.csv")
        #expect(table.rows == [["2026-01-02", "9"]])
        #expect(seen.value.last?.authorization == nil)
    }

    @Test("A download redirected to https on another host is followed, still without a credential")
    func downloadRedirectToHTTPSIsFollowed() async throws {
        let seen = LockedBox<[SeenRequest]>([])
        let client = client(seen: seen) { request in
            switch request.url?.host {
            case "api.example.test": artifactsNaming("https://downloads.example.test/logs/xcodebuild.log")
            case "downloads.example.test": .redirect(statusCode: 302, location: "https://cdn.example.test/signed/xcodebuild.log")
            default: .response(statusCode: 200, headers: [:], body: Data("from the cdn".utf8))
            }
        }

        _ = try await client.ciArtifacts(buildActionID: "act-1")
        let data = try await client.downloadArtifact(from: "https://downloads.example.test/logs/xcodebuild.log")

        #expect(String(decoding: data, as: UTF8.self) == "from the cdn")
        #expect(seen.value.last?.url == "https://cdn.example.test/signed/xcodebuild.log")
        #expect(seen.value.dropFirst().allSatisfy { $0.authorization == nil })
    }

    @Test("A download redirected to plain http is not followed")
    func downloadRedirectToHTTPIsRefused() async throws {
        let seen = LockedBox<[SeenRequest]>([])
        let client = client(seen: seen) { request in
            switch request.url?.host {
            case "api.example.test": artifactsNaming("https://downloads.example.test/logs/xcodebuild.log")
            case "downloads.example.test": .redirect(statusCode: 302, location: "http://cdn.example.test/signed/xcodebuild.log")
            default: .response(statusCode: 200, headers: [:], body: Data("from plain http".utf8))
            }
        }

        _ = try await client.ciArtifacts(buildActionID: "act-1")
        let error = await #expect(throws: ASCError.self) {
            _ = try await client.downloadArtifact(from: "https://downloads.example.test/logs/xcodebuild.log")
        }
        guard case .apiError(let statusCode, _)? = error else {
            Issue.record("expected apiError, got \(String(describing: error))")
            return
        }
        #expect(statusCode == 302)
        #expect(!seen.value.contains { $0.url.hasPrefix("http://") })
    }

    @Test("A download parsed in memory is refused beyond the size limit")
    func parsedDownloadSizeLimit() async throws {
        let log = "Sources/A.swift:2:1: error: boom\n"
        let client = client(seen: LockedBox([])) { request in
            request.url?.host == "api.example.test"
                ? artifactsNaming("https://downloads.example.test/logs/xcodebuild.log")
                : .response(statusCode: 200, headers: [:], body: Data(log.utf8))
        }
        _ = try await client.ciArtifacts(buildActionID: "act-1")
        #expect(await client.parsedDownloadLimit == 256 * 1024 * 1024)

        await client.setParsedDownloadLimit(log.utf8.count)
        let analysis = try await client.analyzeArtifactLog(from: "https://downloads.example.test/logs/xcodebuild.log")
        #expect(analysis.findings.first?.kind == .compileError)

        await client.setParsedDownloadLimit(log.utf8.count - 1)
        let error = await #expect(throws: ASCError.self) {
            _ = try await client.analyzeArtifactLog(from: "https://downloads.example.test/logs/xcodebuild.log")
        }
        guard case .apiError(_, let body)? = error else {
            Issue.record("expected apiError, got \(String(describing: error))")
            return
        }
        #expect(body.contains("\(log.utf8.count) bytes"))

        // The public byte download is not parsed here, so the limit does not apply to it.
        let raw = try await client.downloadArtifact(from: "https://downloads.example.test/logs/xcodebuild.log")
        #expect(raw.count == log.utf8.count)
    }
}
