import AppStoreConnectMCPSDK
import Foundation
import Testing

@testable import AppStoreConnectKit
@testable import AppStoreConnectMCPServer

/// Covers the App Store / TestFlight half of the tool catalog: argument resolution,
/// the passthrough tool's path handling, and the read-only hints hosts rely on.
@Suite("AppStoreTools (MCP)", .serialized)
struct AppStoreToolsTests {
    private func text(_ result: CallTool.Result) -> String {
        for content in result.content {
            if case .text(let value, _, _) = content { return value }
        }
        return ""
    }

    private func call(
        _ name: String,
        _ arguments: [String: Value],
        _ responses: [MCPMockURLProtocol.Canned]
    ) async throws -> CallTool.Result {
        let client = makeMockMCPClient(responses)
        return try await CITools.dispatch(name: name, arguments: arguments, makeClient: { client })
    }

    // MARK: - Catalog

    @Test("Every tool advertises itself as read-only, since none of them write")
    func toolsAreAnnotatedReadOnly() {
        for tool in CITools.all {
            #expect(tool.annotations.readOnlyHint == true, "\(tool.name) should be marked read-only")
            #expect(tool.annotations.destructiveHint == false)
        }
    }

    @Test("The App Store tools are part of the single advertised catalog")
    func appToolsAreAdvertised() {
        let names = Set(CITools.all.map(\.name))
        for expected in [
            "asc_list_apps", "asc_list_builds", "asc_testflight_build_status",
            "asc_list_beta_feedback", "asc_list_customer_reviews", "asc_api_get",
            "asc_list_in_app_purchases", "asc_list_subscriptions",
        ] {
            #expect(names.contains(expected))
        }
    }

    // MARK: - In-app purchases and subscriptions

    @Test("asc_list_in_app_purchases returns the purchases with their type and state")
    func listInAppPurchases() async throws {
        let result = try await call(
            "asc_list_in_app_purchases",
            ["app_id": .string("123"), "state": .string("REJECTED")],
            [
                jsonCanned(
                    [
                        "data": [
                            [
                                "id": "iap-1",
                                "attributes": [
                                    "productId": "com.example.coins100", "inAppPurchaseType": "CONSUMABLE",
                                    "state": "REJECTED", "familySharable": false,
                                ],
                            ]
                        ]
                    ],
                    pathContains: "/v1/apps/123/inAppPurchasesV2"
                )
            ]
        )
        #expect(result.isError != true)
        #expect(text(result).contains("com.example.coins100"))
        #expect(text(result).contains("\"state\":\"REJECTED\""))
    }

    @Test("asc_list_subscriptions groups subscriptions and orders each group by level")
    func listSubscriptions() async throws {
        let result = try await call(
            "asc_list_subscriptions",
            ["app_id": .string("123")],
            [
                jsonCanned(
                    ["data": [["id": "grp-1", "attributes": ["referenceName": "Pro"]]]],
                    pathContains: "/v1/apps/123/subscriptionGroups"
                ),
                jsonCanned(
                    [
                        "data": [
                            ["id": "sub-month", "attributes": ["productId": "pro.monthly", "groupLevel": 2]],
                            ["id": "sub-year", "attributes": ["productId": "pro.yearly", "groupLevel": 1]],
                        ]
                    ],
                    pathContains: "/v1/subscriptionGroups/grp-1/subscriptions"
                ),
            ]
        )
        let payload = text(result)
        #expect(payload.contains("\"referenceName\":\"Pro\""))
        let yearly = try #require(payload.range(of: "pro.yearly"))
        let monthly = try #require(payload.range(of: "pro.monthly"))
        #expect(yearly.lowerBound < monthly.lowerBound, "level 1 should be listed before level 2")
    }

    // MARK: - App resolution

    @Test("An app-scoped tool accepts a bundle id and resolves it to an app id")
    func resolvesBundleID() async throws {
        let result = try await call(
            "asc_list_builds",
            ["bundle_id": .string("com.example.app")],
            [
                jsonCanned(["data": [["id": "app-1", "attributes": ["bundleId": "com.example.app"]]]], pathContains: "/v1/apps"),
                jsonCanned(["data": [["id": "b1", "attributes": ["version": "142"]]]], pathContains: "/v1/builds"),
            ]
        )
        #expect(text(result).contains("\"version\":\"142\""))
    }

    @Test("An app-scoped tool with neither app_id nor bundle_id says which argument is missing")
    func requiresAnAppIdentifier() async throws {
        await #expect(throws: ASCError.self) {
            _ = try await call("asc_list_beta_groups", [:], [])
        }
    }

    @Test("An unknown bundle id fails with a message naming it, not an empty list")
    func unknownBundleID() async throws {
        do {
            _ = try await call(
                "asc_list_customer_reviews",
                ["bundle_id": .string("com.nope")],
                [jsonCanned(["data": []], pathContains: "/v1/apps")]
            )
            Issue.record("expected a not-found error")
        } catch let error as ASCError {
            #expect(error.localizedDescription.contains("com.nope"))
        }
    }

    @Test("asc_list_beta_feedback rejects an unknown kind instead of silently querying crashes")
    func rejectsUnknownFeedbackKind() async throws {
        do {
            _ = try await call(
                "asc_list_beta_feedback",
                ["app_id": .string("123"), "kind": .string("video")],
                []
            )
            Issue.record("expected an invalid-configuration error")
        } catch let error as ASCError {
            #expect(error.localizedDescription.contains("video"))
        }
    }

    @Test("asc_testflight_build_status folds the build, its beta state, and its notes into one payload")
    func testFlightBuildStatus() async throws {
        let result = try await call(
            "asc_testflight_build_status",
            ["app_id": .string("123")],
            [
                jsonCanned(["data": [["id": "b1", "attributes": ["version": "142"]]]], pathContains: "/v1/builds?"),
                jsonCanned(
                    ["data": ["id": "d1", "attributes": ["externalBuildState": "WAITING_FOR_BETA_REVIEW"]]],
                    pathContains: "buildBetaDetail"
                ),
                jsonCanned(
                    ["data": [["id": "l1", "attributes": ["locale": "en-US", "whatsNew": "Fixed it."]]]],
                    pathContains: "betaBuildLocalizations"
                ),
            ]
        )
        let payload = text(result)
        #expect(payload.contains("WAITING_FOR_BETA_REVIEW"))
        #expect(payload.contains("Fixed it."))
        #expect(payload.contains("\"found\":true"))
    }

    @Test("asc_testflight_build_status reports found:false rather than failing when there is no build")
    func testFlightBuildStatusWithNoBuilds() async throws {
        let result = try await call(
            "asc_testflight_build_status",
            ["app_id": .string("123")],
            [jsonCanned(["data": []], pathContains: "/v1/builds")]
        )
        #expect(text(result).contains("\"found\":false"))
    }

    @Test("Each remaining App Store tool returns the resource it advertises")
    func remainingToolsReturnTheirResource() async throws {
        // One canned page per tool, asserting the payload the agent actually reads
        // back — the schema tests above only prove the handlers are reachable.
        let cases: [(name: String, arguments: [String: Value], response: Any, expected: String)] = [
            (
                "asc_list_apps", ["bundle_id": .string("com.example.app")],
                ["data": [["id": "app-1", "attributes": ["bundleId": "com.example.app", "sku": "EX1"]]]], "EX1"
            ),
            (
                "asc_list_app_store_versions", ["app_id": .string("123")],
                ["data": [["id": "v1", "attributes": ["versionString": "1.4.0", "appVersionState": "REJECTED"]]]],
                "REJECTED"
            ),
            (
                "asc_get_version_metadata", ["version_id": .string("v1")],
                ["data": [["id": "l1", "attributes": ["locale": "en-US", "whatsNew": "Bug fixes."]]]], "Bug fixes."
            ),
            (
                "asc_list_beta_groups", ["app_id": .string("123")],
                ["data": [["id": "g1", "attributes": ["name": "QA", "publicLinkEnabled": false]]]], "QA"
            ),
            (
                "asc_list_beta_testers", ["beta_group_id": .string("g1")],
                ["data": [["id": "t1", "attributes": ["email": "a@b.c", "state": "INSTALLED"]]]], "INSTALLED"
            ),
            (
                "asc_list_beta_feedback", ["app_id": .string("123"), "kind": .string("screenshot")],
                ["data": [["id": "f1", "attributes": ["comment": "Layout broken"]]]], "Layout broken"
            ),
            (
                "asc_list_customer_reviews", ["app_id": .string("123"), "rating": .int(1)],
                ["data": [["id": "r1", "attributes": ["rating": 1, "body": "Crashes"]]]], "Crashes"
            ),
        ]

        for testCase in cases {
            let result = try await call(testCase.name, testCase.arguments, [jsonCanned(testCase.response)])
            #expect(text(result).contains(testCase.expected), "\(testCase.name) returned \(text(result))")
        }
    }

    @Test("asc_rate_limit_status reports the position already parsed by the client")
    func rateLimitStatus() async throws {
        let client = makeMockMCPClient([])
        await client.rateLimiter.update(from: ["X-Rate-Limit": "user-hour-lim:3500;user-hour-rem:700"])
        let result = try await CITools.dispatch(name: "asc_rate_limit_status", arguments: [:]) { client }
        let payload = text(result)
        #expect(payload.contains("\"known\":true"))
        #expect(payload.contains("3500"))
        #expect(payload.contains("700"))
    }

    @Test("asc_rate_limit_status fetches a reading when no header has been seen")
    func rateLimitStatusFetches() async throws {
        let result = try await call(
            "asc_rate_limit_status",
            [:],
            [jsonCanned(["data": []], headers: ["X-Rate-Limit": "user-hour-lim:3500;user-hour-rem:700"])]
        )
        let payload = text(result)
        #expect(payload.contains("\"known\":true"))
        #expect(payload.contains("3500"))
        #expect(payload.contains("700"))
    }

    @Test("asc_rate_limit_status reuses a position another call just reported instead of requesting")
    func rateLimitStatusReusesRecentReading() async throws {
        // The queued response would report 100 remaining; seeing 700 proves no request was made.
        let client = makeMockMCPClient([
            jsonCanned(["data": []], headers: ["X-Rate-Limit": "user-hour-lim:3500;user-hour-rem:100"])
        ])
        await client.rateLimiter.update(from: ["X-Rate-Limit": "user-hour-lim:3500;user-hour-rem:700"])

        let result = try await CITools.dispatch(name: "asc_rate_limit_status", arguments: [:], makeClient: { client })
        let payload = text(result)
        #expect(payload.contains("\"known\":true"))
        #expect(payload.contains("\"remaining\":700"))
    }

    @Test("asc_rate_limit_status says so rather than guessing when no header has been seen")
    func rateLimitStatusUnknown() async throws {
        let result = try await call("asc_rate_limit_status", [:], [jsonCanned(["data": []])])
        #expect(text(result).contains("\"known\":false"))
    }

    @Test("Bundle-id app resolution is cached by the client")
    func bundleIDResolutionIsCached() async throws {
        let client = makeMockMCPClient([
            jsonCanned(["data": [["id": "app-1", "attributes": ["bundleId": "com.example.app"]]]], pathContains: "/v1/apps"),
            jsonCanned(["data": [["id": "b1", "attributes": ["version": "1"]]]], pathContains: "/v1/builds"),
            jsonCanned(["data": [["id": "b2", "attributes": ["version": "2"]]]], pathContains: "/v1/builds"),
        ])
        let arguments: [String: Value] = ["bundle_id": .string("com.example.app")]
        let first = try await CITools.dispatch(name: "asc_list_builds", arguments: arguments) { client }
        let second = try await CITools.dispatch(name: "asc_list_builds", arguments: arguments) { client }
        #expect(first.isError != true)
        #expect(second.isError != true)
        #expect(text(first).contains("b1"))
        #expect(text(second).contains("b2"))
    }

    // MARK: - Passthrough

    @Test("asc_api_get accepts a bare path, a full URL, and an inline query string")
    func parsesPaths() throws {
        let bare = try AppStoreTools.parseAPIPath("/v1/apps")
        #expect(bare.path == "/v1/apps")
        #expect(bare.query.isEmpty)

        // A `links.next` value can be pasted straight back in.
        let full = try AppStoreTools.parseAPIPath(
            "https://api.appstoreconnect.apple.com/v1/apps?limit=5&filter%5BbundleId%5D=com.example.app"
        )
        #expect(full.path == "/v1/apps")
        #expect(full.query["limit"] == "5")
        #expect(full.query["filter[bundleId]"] == "com.example.app")

        #expect(try AppStoreTools.parseAPIPath("  /v2/inAppPurchases  ").path == "/v2/inAppPurchases")
    }

    @Test("asc_api_get refuses anything that is not an App Store Connect API path")
    func rejectsForeignPaths() {
        for bad in ["https://evil.example.com/v1/apps", "/etc/passwd", "v1/apps", "/v3/apps"] {
            #expect(throws: ASCError.self) { _ = try AppStoreTools.parseAPIPath(bad) }
        }
    }

    /// The query items of the one request a call sent, keyed by name.
    private func sentQuery() throws -> [String: String] {
        let requests = MCPMockURLProtocol.observedRequests()
        #expect(requests.count == 1)
        let url = try #require(requests.first?.url)
        let items = try #require(URLComponents(string: url)?.queryItems)
        return items.reduce(into: [String: String]()) { result, item in result[item.name] = item.value ?? "" }
    }

    @Test("asc_api_get sends a 'query' given as a JSON object, over the inline query string")
    func objectQueryIsSent() async throws {
        let result = try await call(
            "asc_api_get",
            [
                "path": .string("/v1/apps?limit=2&include=builds"),
                "query": .object([
                    "limit": .int(5),
                    "filter[platform]": .string("IOS"),
                    "fields[apps]": .array([.string("name"), .string("bundleId")]),
                    "exists[builds]": .bool(false),
                    "sort": .double(3),
                    "skipped": .null,
                ]),
            ],
            [jsonCanned(["data": []])]
        )
        #expect(result.isError != true)
        let query = try sentQuery()
        #expect(query["limit"] == "5", "an explicit key wins over the inline one")
        #expect(query["include"] == "builds", "the inline query string still applies")
        #expect(query["filter[platform]"] == "IOS")
        #expect(query["fields[apps]"] == "name,bundleId")
        #expect(query["exists[builds]"] == "false")
        #expect(query["sort"] == "3", "an integral number has no fractional part")
        #expect(query["skipped"] == nil, "a null member is left out")
    }

    @Test("asc_api_get still reads a 'query' given as a string holding a JSON object")
    func jsonStringQueryIsSent() async throws {
        _ = try await call(
            "asc_api_get",
            [
                "path": .string("/v1/apps?include=builds"),
                "query": .string("{\"limit\":\"5\",\"count\":3,\"exists[builds]\":true,\"include\":\"appInfos\"}"),
            ],
            [jsonCanned(["data": []])]
        )
        let query = try sentQuery()
        #expect(query["limit"] == "5")
        #expect(query["count"] == "3")
        #expect(query["exists[builds]"] == "true", "a boolean is sent as true, not as 1")
        #expect(query["include"] == "appInfos")
    }

    @Test("asc_api_get reads a 'query' given as a URL query string")
    func queryStringIsSent() async throws {
        _ = try await call(
            "asc_api_get",
            ["path": .string("/v1/apps"), "query": .string("?limit=5&filter%5Bplatform%5D=IOS&fields[apps]=name,bundleId")],
            [jsonCanned(["data": []])]
        )
        let query = try sentQuery()
        #expect(query["limit"] == "5")
        #expect(query["filter[platform]"] == "IOS")
        #expect(query["fields[apps]"] == "name,bundleId")
    }

    @Test(
        "asc_api_get refuses a 'query' it cannot use instead of sending the request without it",
        arguments: [
            Value.array([.string("limit=5")]),
            .int(5),
            .bool(true),
            .string("limit"),
            .string("{\"limit\":5"),
            .string("[\"limit\"]"),
            .object(["filter": .object(["platform": .string("IOS")])]),
            .object(["fields[apps]": .array([.object([:])])]),
        ]
    )
    func unusableQueryIsRefused(query: Value) async throws {
        let error = await #expect(throws: ASCError.self) {
            _ = try await call("asc_api_get", ["path": .string("/v1/apps"), "query": query], [jsonCanned(["data": []])])
        }
        let message = error?.localizedDescription ?? ""
        #expect(message.contains("'query'"), "the refusal names the argument: \(message)")
        #expect(message.contains("limit=5") || message.contains("Query parameter"), "it shows the accepted form")
        #expect(MCPMockURLProtocol.observedRequests().isEmpty, "nothing is sent")
    }

    @Test("asc_api_get advertises 'query' as an object or a string; other arguments keep their types")
    func querySchema() throws {
        let tool = try #require(CITools.all.first { $0.name == "asc_api_get" })
        let properties = try #require(tool.inputSchema.objectValue?["properties"]?.objectValue)
        let query = try #require(properties["query"]?.objectValue)
        #expect(query["type"] == .array([.string("object"), .string("string")]))
        #expect(query["additionalProperties"]?.objectValue?["type"] != nil)
        #expect(properties["path"]?.objectValue?["type"] == .string("string"))

        for tool in CITools.all where tool.name != "asc_api_get" {
            let arguments = tool.inputSchema.objectValue?["properties"]?.objectValue ?? [:]
            for (name, schema) in arguments {
                let type = schema.objectValue?["type"]?.stringValue
                #expect(["string", "integer", "boolean"].contains(type), "\(tool.name).\(name) is \(String(describing: type))")
            }
        }
    }

    @Test("A wrong-typed filter is refused end to end instead of running the tool unfiltered")
    func wrongTypedFilterIsRefused() async throws {
        let error = await #expect(throws: ASCError.self) {
            _ = try await call(
                "asc_list_customer_reviews",
                ["app_id": .string("123"), "rating": .string("one")],
                [jsonCanned(["data": []])]
            )
        }
        #expect(error?.localizedDescription.contains("'rating' must be an integer") == true)
        #expect(MCPMockURLProtocol.observedRequests().isEmpty, "no unfiltered request is sent")

        _ = try await call(
            "asc_list_customer_reviews",
            ["app_id": .string("123"), "rating": .string("1")],
            [jsonCanned(["data": []])]
        )
        #expect(try sentQuery()["filter[rating]"] == "1", "a numeric string is an integer")
    }

    @Test("asc_api_get returns Apple's JSON verbatim, including resources with no typed model")
    func passthroughReturnsRawJSON() async throws {
        let result = try await call(
            "asc_api_get",
            ["path": .string("/v1/apps/123/appPriceSchedule"), "query": .string("{\"include\":\"manualPrices\"}")],
            [jsonCanned(["data": ["id": "p1", "attributes": ["someFutureAttribute": true]]])]
        )
        #expect(text(result).contains("someFutureAttribute"))
        #expect(result.isError != true)
    }

    // MARK: - Argument handling

    @Test("A limit is clamped to a sane page walk instead of being passed through raw")
    func limitIsClamped() throws {
        let arguments = ToolArguments(["limit": .int(100_000), "zero": .int(0), "ok": .int(7)])
        #expect(try arguments.int("limit", default: 20) == 200)
        #expect(try arguments.int("zero", default: 20) == 1)
        #expect(try arguments.int("ok", default: 20) == 7)
        #expect(try arguments.int("absent", default: 20) == 20)
        #expect(try arguments.int("limit", default: 1, max: 5) == 5)
    }

    @Test("asc_testflight_build_status reads a build beta detail of data null as unknown, not a failure")
    func testFlightBuildStatusWithoutBetaDetail() async throws {
        let result = try await call(
            "asc_testflight_build_status",
            ["app_id": .string("123")],
            [
                jsonCanned(["data": [["id": "b1", "attributes": ["version": "142"]]]], pathContains: "/v1/builds?"),
                jsonCanned(
                    ["data": NSNull(), "links": ["self": "https://api.example.test/v1/builds/b1/buildBetaDetail"]],
                    pathContains: "buildBetaDetail"
                ),
                jsonCanned(["data": []], pathContains: "betaBuildLocalizations"),
            ]
        )
        #expect(result.isError != true)
        let payload = text(result)
        #expect(payload.contains("\"found\":true"))
        #expect(payload.contains("no TestFlight beta detail for build b1"))
        #expect(schemaViolations(result.addingStructuredContent(), tool: "asc_testflight_build_status") == [])
    }

    @Test("asc_list_beta_feedback says which tool takes a crash item's id")
    func betaFeedbackNamesCrashLogTool() async throws {
        let crashes = try await call(
            "asc_list_beta_feedback",
            ["app_id": .string("123"), "kind": .string("crash")],
            [jsonCanned(["data": [["id": "1234567890", "attributes": ["deviceModel": "iPhone15,2"]]]])]
        )
        let payload = text(crashes)
        #expect(payload.contains("\"id\":\"1234567890\""))
        #expect(payload.contains("asc_get_beta_crash_log"))

        let screenshots = try await call(
            "asc_list_beta_feedback",
            ["app_id": .string("123"), "kind": .string("screenshot")],
            [jsonCanned(["data": [["id": "s1", "attributes": ["comment": "Looks off"]]]])]
        )
        #expect(!text(screenshots).contains("asc_get_beta_crash_log"))
    }
}
