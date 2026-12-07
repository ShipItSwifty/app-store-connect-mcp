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
        "A links.next on another origin is not followed, and the refusal says what differed",
        arguments: [
            ("https://downloads.example.test/v1/ciProducts?cursor=2", "host downloads.example.test (expected api.example.test)"),
            ("//downloads.example.test/v1/ciProducts?cursor=2", "host downloads.example.test (expected api.example.test)"),
            ("http://api.example.test/v1/ciProducts?cursor=2", "scheme http (expected https)"),
            ("https://api.example.test:8443/v1/ciProducts?cursor=2", "port 8443 (expected 443)"),
        ]
    )
    func crossOriginNextIsRefused(next: String, difference: String) async throws {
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
        #expect(reason.contains(difference), "\(reason)")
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

    @Test("A relative links.next resolves against the API base URL and is followed")
    func relativeNextIsFollowed() async throws {
        let seen = LockedBox<[SeenRequest]>([])
        let client = client(seen: seen) { request in
            request.url?.query?.contains("cursor=2") == true
                ? page(ids: ["c"], next: nil)
                : page(ids: ["a", "b"], next: "/v1/ciProducts?cursor=2")
        }

        let products: ASCListResponse<CIProduct> = try await client.getAll("/v1/ciProducts", limit: 100)
        #expect(products.data.map(\.id) == ["a", "b", "c"])
        #expect(seen.value.last?.url == "https://api.example.test/v1/ciProducts?cursor=2")
    }

    @Test("Behind a proxy, a links.next on App Store Connect's own origin is re-anchored on the proxy")
    func passThroughProxyNextIsReanchored() async throws {
        let seen = LockedBox<[SeenRequest]>([])
        let proxy = URL(string: "https://proxy.example.test/asc/")
        let client = client(seen: seen, serverURL: proxy) { request in
            request.url?.query?.contains("cursor=2") == true
                ? page(ids: ["c"], next: nil)
                : page(ids: ["a", "b"], next: "https://api.appstoreconnect.apple.com/v1/ciProducts?cursor=2&limit=2")
        }

        let products: ASCListResponse<CIProduct> = try await client.getAll("/v1/ciProducts", limit: 100)
        #expect(products.data.map(\.id) == ["a", "b", "c"])
        #expect(seen.value.last?.url == "https://proxy.example.test/asc/v1/ciProducts?cursor=2&limit=2")
        #expect(seen.value.allSatisfy { $0.url.hasPrefix("https://proxy.example.test/asc/") })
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

    @Test("A download from a URL no response returned is refused without a request")
    func unreturnedDownloadURLIsRefused() async {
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
        #expect(reason.contains("exactly as a response returned it"))
        #expect(seen.value.isEmpty)
    }

    @Test(
        "A download URL that differs from the returned one in any part is refused without a request",
        arguments: [
            "https://downloads.example.test/logs/K/other.log?sig=abc;v=`1",
            "https://downloads.example.test/logs/K/xcodebuild.log",
            "https://downloads.example.test/logs/K/xcodebuild.log?sig=abc;v=`1&extra=1",
            "https://downloads.example.test/logs/K/xcodebuild.log?sig=abc;v=`1#part",
            "https://downloads.example.test:8443/logs/K/xcodebuild.log?sig=abc;v=`1",
            "https://DOWNLOADS.example.test/logs/K/xcodebuild.log?sig=abc;v=`1",
            // Canonically equivalent to the returned URL, so equal as Swift strings, but
            // different bytes: KELVIN SIGN, GREEK QUESTION MARK, GREEK VARIA.
            "https://downloads.example.test/logs/\u{212A}/xcodebuild.log?sig=abc;v=`1",
            "https://downloads.example.test/logs/K/xcodebuild.log?sig=abc\u{037E}v=`1",
            "https://downloads.example.test/logs/K/xcodebuild.log?sig=abc;v=\u{1FEF}1",
        ]
    )
    func differentURLOnReturnedHostIsRefused(url: String) async throws {
        let seen = LockedBox<[SeenRequest]>([])
        let client = client(seen: seen) { request in
            request.url?.host == "api.example.test"
                ? artifactsNaming("https://downloads.example.test/logs/K/xcodebuild.log?sig=abc;v=`1")
                : .response(statusCode: 200, headers: [:], body: Data("log".utf8))
        }

        _ = try await client.ciArtifacts(buildActionID: "act-1")
        await #expect(throws: ASCError.self) {
            _ = try await client.downloadArtifact(from: url)
        }
        #expect(seen.value.count == 1, "only the artifact list was requested")
    }

    @Test("A returned URL with surrounding whitespace is downloaded exactly as returned")
    func returnedURLWithWhitespaceIsFetched() async throws {
        let seen = LockedBox<[SeenRequest]>([])
        let returned = "https://downloads.example.test/logs/xcodebuild.log?sig=abc%2Bdef"
        let client = client(seen: seen) { request in
            request.url?.host == "api.example.test"
                ? artifactsNaming(returned)
                : .response(statusCode: 200, headers: [:], body: Data("log".utf8))
        }

        _ = try await client.ciArtifacts(buildActionID: "act-1")
        _ = try await client.downloadArtifact(from: " \(returned)\n")
        #expect(seen.value.last?.url == returned)
    }

    @Test("The returned URLs are bounded, and the oldest is evicted first")
    func returnedURLsAreBounded() async throws {
        let seen = LockedBox<[SeenRequest]>([])
        let client = client(seen: seen) { _ in .response(statusCode: 200, headers: [:], body: Data("log".utf8)) }
        let capacity = AppStoreConnectClient.returnedDownloadURLCapacity
        let urls = (0...capacity).map { "https://downloads.example.test/logs/\($0).log" }

        await client.recordDownloadURLs(urls)
        #expect(await client.returnedDownloadURLs.count == capacity)
        await #expect(throws: ASCError.self) {
            _ = try await client.downloadArtifact(from: urls[0])
        }
        _ = try await client.downloadArtifact(from: urls[capacity])
        #expect(seen.value.map(\.url) == [urls[capacity]])
    }

    @Test("A recent set keeps the newest members and refreshes one inserted again")
    func recentStringsEvictOldest() {
        var set = RecentStrings(capacity: 2)
        set.insert("a")
        set.insert("b")
        set.insert("a")
        set.insert("c")
        #expect(set.contains("a"))
        #expect(set.contains("c"))
        #expect(!set.contains("b"))
        #expect(set.count == 2)

        set.insert("K;`")
        #expect(set.contains("K;`"))
        #expect(!set.contains("\u{212A};`"))
        #expect(!set.contains("K\u{037E}`"))
        #expect(!set.contains("K;\u{1FEF}"))
    }

    @Test("A download from a URL an artifact list returned is fetched without an Authorization header")
    func returnedDownloadURLIsFetchedWithoutCredential() async throws {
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
        "A download URL that is not plain https, or not returned, is refused without a request",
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
            // The response returns one https URL and one plain http URL; neither the http
            // URL nor any URL on its host can be downloaded.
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

    @Test("An analytics segment list returns a URL that can then be downloaded")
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

    @Test(
        "A download redirected to an IP address literal or a local name is not followed",
        arguments: [
            "https://127.0.0.1/signed/xcodebuild.log",
            "https://10.0.0.1:8443/signed/xcodebuild.log",
            "https://[::1]/signed/xcodebuild.log",
            "https://2130706433/signed/xcodebuild.log",
            "https://0x7f.1/signed/xcodebuild.log",
            "https://localhost/signed/xcodebuild.log",
            "https://localhost./signed/xcodebuild.log",
            "https://cdn.localhost/signed/xcodebuild.log",
            "https://ip6-localhost/signed/xcodebuild.log",
            "https://ip6-loopback/signed/xcodebuild.log",
            "https://localhost.localdomain/signed/xcodebuild.log",
            "https://intranet/signed/xcodebuild.log",
            "https://intranet./signed/xcodebuild.log",
        ]
    )
    func downloadRedirectToAddressIsRefused(location: String) async throws {
        let seen = LockedBox<[SeenRequest]>([])
        let client = client(seen: seen) { request in
            switch request.url?.host {
            case "api.example.test": artifactsNaming("https://downloads.example.test/logs/xcodebuild.log")
            case "downloads.example.test": .redirect(statusCode: 302, location: location)
            default: .response(statusCode: 200, headers: [:], body: Data("from a local address".utf8))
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
        #expect(seen.value.count == 2, "the redirect target was never requested")
    }

    @Test("Host names are told apart from address literals and loopback names")
    func addressOrLocalHosts() throws {
        func isAddressOrLocal(_ url: String) throws -> Bool {
            let parsed = try #require(URL(string: url))
            return try #require(URLOrigin(parsed)).hostIsAddressOrLocal
        }
        for url in [
            "https://127.0.0.1", "https://[::1]", "https://[fe80::1]", "https://127.1", "https://0x7f000001",
            "https://localhost", "https://ip6-localhost", "https://ip6-loopback", "https://localhost.localdomain",
            "https://intranet", "https://intranet.",
        ] {
            #expect(try isAddressOrLocal(url), "\(url)")
        }
        for url in ["https://downloads.example.test", "https://cdn1.example.test", "https://1.example.test", "https://x0.example"] {
            #expect(try !isAddressOrLocal(url), "\(url)")
        }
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
