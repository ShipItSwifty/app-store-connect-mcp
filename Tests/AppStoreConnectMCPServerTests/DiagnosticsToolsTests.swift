import Foundation
import MCP
import Testing

@testable import AppStoreConnectKit
@testable import AppStoreConnectMCPServer

/// Covers the diagnostics tools' argument resolution and the shape of what they hand back.
@Suite("DiagnosticsTools (MCP)", .serialized)
struct DiagnosticsToolsTests {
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

    @Test("The diagnostics tools are advertised in the one catalog, read-only")
    func advertised() {
        let byName = Dictionary(uniqueKeysWithValues: CITools.all.map { ($0.name, $0) })
        for expected in [
            "asc_list_diagnostic_signatures", "asc_get_diagnostic_logs",
            "asc_get_beta_crash_log", "asc_perf_power_metrics",
        ] {
            #expect(byName[expected]?.annotations.readOnlyHint == true, "\(expected) missing or not read-only")
        }
    }

    /// Apple's answer for a build it holds no diagnostics for, as the live API sends it.
    private static var noDiagnostics: [String: Any] {
        [
            "errors": [
                [
                    "status": "404", "code": "NOT_FOUND",
                    "title": "The specified resource does not exist",
                    "detail": "There is no resource of type '/v1/builds/{id}/diagnosticSignatures' with id '1234567890'",
                ]
            ]
        ]
    }

    @Test("asc_list_diagnostic_signatures picks the build live on the App Store and names it")
    func resolvesLiveBuild() async throws {
        let result = try await call(
            "asc_list_diagnostic_signatures",
            ["bundle_id": .string("com.example.app"), "diagnostic_type": .string("HANGS")],
            [
                jsonCanned(
                    ["data": [["id": "app-1", "attributes": ["bundleId": "com.example.app"]]]], pathContains: "/v1/apps?"),
                jsonCanned(
                    ["data": [["id": "ver-1", "attributes": ["versionString": "1.4.0"]]]],
                    pathContains: "appStoreVersions?"
                ),
                jsonCanned(["data": [["id": "b9", "attributes": ["version": "142"]]]], pathContains: "/v1/builds?"),
                jsonCanned(
                    ["data": [["id": "sig-1", "attributes": ["diagnosticType": "HANGS", "weight": 3.0]]]],
                    pathContains: "diagnosticSignatures"
                ),
            ]
        )
        let payload = text(result)
        #expect(payload.contains("sig-1"))
        #expect(payload.contains("\"available\":true"))
        #expect(payload.contains("\"id\":\"b9\""))
        #expect(payload.contains("\"version\":\"1.4.0\""))
        #expect(payload.contains("\"buildNumber\":\"142\""))
        #expect(payload.contains("live on the App Store"))

        let urls = MCPMockURLProtocol.observedRequests().map(\.url)
        #expect(urls.contains { $0.contains("appVersionState") && $0.contains("READY_FOR_DISTRIBUTION") })
        #expect(urls.contains { $0.contains("/v1/builds?") && $0.contains("ver-1") })
        #expect(urls.contains { $0.contains("/v1/builds/b9/diagnosticSignatures") })
    }

    @Test("Without a live version, the newest build approved for external testing is used")
    func resolvesApprovedBetaBuild() async throws {
        let result = try await call(
            "asc_list_diagnostic_signatures",
            ["app_id": .string("app-1")],
            [
                jsonCanned(["data": []], pathContains: "appStoreVersions?"),
                jsonCanned(
                    [
                        "data": [["id": "b7", "attributes": ["version": "77"]]],
                        "included": [["type": "preReleaseVersions", "id": "pre-1", "attributes": ["version": "2.0.0"]]],
                    ],
                    pathContains: "/v1/builds?"
                ),
                jsonCanned(["data": []], pathContains: "diagnosticSignatures"),
            ]
        )
        let payload = text(result)
        #expect(payload.contains("\"id\":\"b7\""))
        #expect(payload.contains("\"version\":\"2.0.0\""))
        #expect(payload.contains("approved for external TestFlight testing"))
        let builds = MCPMockURLProtocol.observedRequests().map(\.url).filter { $0.contains("/v1/builds?") }
        #expect(builds.first?.contains("APPROVED") == true)
        #expect(builds.first?.contains("include=preReleaseVersion") == true)
    }

    @Test("A build Apple holds no diagnostics for is an answer naming the build, not a failure")
    func noDiagnosticsForChosenBuild() async throws {
        let result = try await call(
            "asc_list_diagnostic_signatures",
            ["app_id": .string("app-1")],
            [
                jsonCanned(["data": []], pathContains: "appStoreVersions?"),
                jsonCanned(["data": []], pathContains: "APPROVED"),
                jsonCanned(
                    [
                        "data": [["id": "1234567890", "attributes": ["version": "42"]]],
                        "included": [["type": "preReleaseVersions", "id": "pre-1", "attributes": ["version": "1.2.0"]]],
                    ],
                    pathContains: "VALID"
                ),
                jsonCanned(Self.noDiagnostics, statusCode: 404, pathContains: "diagnosticSignatures"),
            ]
        )
        #expect(result.isError != true)
        let payload = text(result)
        #expect(payload.contains("\"available\":false"))
        #expect(payload.contains("\"data\":[]"))
        #expect(payload.contains("1.2.0 (42), id 1234567890"))
        #expect(payload.contains("the newest processed build"))
        #expect(payload.contains("build_id"))
    }

    @Test("A build_id Apple holds no diagnostics for is answered without guessing at a build")
    func noDiagnosticsForRequestedBuild() async throws {
        let result = try await call(
            "asc_list_diagnostic_signatures",
            ["build_id": .string("1234567890")],
            [jsonCanned(Self.noDiagnostics, statusCode: 404)]
        )
        #expect(result.isError != true)
        let payload = text(result)
        #expect(payload.contains("\"available\":false"))
        #expect(payload.contains("the build_id passed"))
        #expect(payload.contains("asc_list_builds"))
        #expect(MCPMockURLProtocol.observedRequests().count == 1, "a named build needs no lookup")
    }

    @Test("A failure other than 404 on the signatures still surfaces")
    func otherFailuresStillThrow() async throws {
        await #expect(throws: ASCError.self) {
            _ = try await call(
                "asc_list_diagnostic_signatures",
                ["build_id": .string("b1")],
                [jsonCanned(["errors": [["status": "403", "detail": "forbidden"]]], statusCode: 403)]
            )
        }
    }

    @Test("asc_list_diagnostic_signatures says so when the app has no builds to look at")
    func noBuilds() async throws {
        do {
            _ = try await call(
                "asc_list_diagnostic_signatures",
                ["app_id": .string("123")],
                [
                    jsonCanned(["data": []], pathContains: "appStoreVersions?"),
                    jsonCanned(["data": []], pathContains: "/v1/builds"),
                    jsonCanned(["data": []], pathContains: "/v1/builds"),
                ]
            )
            Issue.record("expected a not-found error")
        } catch let error as ASCError {
            #expect(error.localizedDescription.contains("no processed builds"))
        }
    }

    @Test("asc_get_diagnostic_logs returns blamed frames with file and line, not the raw tree")
    func diagnosticLogs() async throws {
        let result = try await call(
            "asc_get_diagnostic_logs",
            ["signature_id": .string("sig-1")],
            [
                jsonCanned([
                    "productData": [
                        [
                            "signatureId": "sig-1",
                            "diagnosticLogs": [
                                [
                                    "diagnosticMetaData": ["appVersion": "1.4.0", "event": "Hang"],
                                    "callStackTree": [
                                        [
                                            "callStacks": [
                                                [
                                                    "callStackRootFrames": [
                                                        [
                                                            "symbolName": "loadEverything()",
                                                            "fileName": "AppDelegate.swift",
                                                            "lineNumber": "42",
                                                            "isBlameFrame": true,
                                                        ]
                                                    ]
                                                ]
                                            ]
                                        ]
                                    ],
                                ]
                            ],
                        ]
                    ]
                ])
            ]
        )
        let payload = text(result)
        #expect(payload.contains("loadEverything()"))
        #expect(payload.contains("AppDelegate.swift"))
        #expect(payload.contains("\"totalFrames\":1"))
        // The raw tree keys must not leak through the normalization.
        #expect(!payload.contains("callStackRootFrames"))
    }

    @Test("asc_get_beta_crash_log distinguishes 'no log yet' from an error")
    func crashLog() async throws {
        let attached = try await call(
            "asc_get_beta_crash_log",
            ["feedback_id": .string("f1")],
            [jsonCanned(["data": ["id": "c1", "attributes": ["logText": "Thread 0 crashed"]]])]
        )
        #expect(text(attached).contains("Thread 0 crashed"))
        #expect(text(attached).contains("\"available\":true"))

        let pending = try await call(
            "asc_get_beta_crash_log",
            ["feedback_id": .string("f2")],
            [jsonCanned(["data": ["id": "c2", "attributes": [:]]])]
        )
        #expect(text(pending).contains("\"available\":false"))
        #expect(pending.isError != true, "a log Apple hasn't attached yet is not a failure")
    }

    @Test("asc_get_beta_crash_log answers a submission without a log plainly, not as a 404")
    func crashLogMissing() async throws {
        let result = try await call(
            "asc_get_beta_crash_log",
            ["feedback_id": .string("1234567890")],
            [
                jsonCanned(
                    [
                        "errors": [
                            [
                                "status": "404", "code": "NOT_FOUND",
                                "title": "The specified resource does not exist",
                                "detail": "There is no resource of type 'betaCrashLogs' with id '1234567890'",
                            ]
                        ]
                    ],
                    statusCode: 404,
                    pathContains: "/v1/betaFeedbackCrashSubmissions/1234567890/crashLog"
                )
            ]
        )
        #expect(result.isError != true)
        #expect(text(result).contains("\"available\":false"))
        #expect(text(result).contains("no crash log for crash submission 1234567890"))
    }

    @Test("asc_get_beta_crash_log says which id it takes when the submission does not exist")
    func crashLogWrongID() async throws {
        do {
            _ = try await call(
                "asc_get_beta_crash_log",
                ["feedback_id": .string("not-a-submission")],
                [
                    jsonCanned(
                        [
                            "errors": [
                                [
                                    "status": "404",
                                    "detail": "There is no resource of type 'betaFeedbackCrashSubmissions' with id 'not-a-submission'",
                                ]
                            ]
                        ],
                        statusCode: 404
                    )
                ]
            )
            Issue.record("expected a not-found error")
        } catch let error as ASCError {
            #expect(error.localizedDescription.contains("asc_list_beta_feedback"))
        }
    }

    @Test("asc_perf_power_metrics summarizes by default and passes the raw payload on request")
    func perfPowerMetrics() async throws {
        let payload: [String: Any] = [
            "insights": [
                "regressions": [["metric": "launchTime", "summaryString": "50% slower", "highImpact": true]]
            ],
            "productData": [
                [
                    "platform": "IOS",
                    "metricCategories": [
                        [
                            "identifier": "LAUNCH",
                            "metrics": [
                                [
                                    "identifier": "launchTime",
                                    "unit": ["displayName": "ms"],
                                    "datasets": [
                                        [
                                            "filterCriteria": ["percentile": "P90"],
                                            "points": [["version": "1.4.0", "value": 1600.0]],
                                        ]
                                    ],
                                ]
                            ],
                        ]
                    ],
                ]
            ],
        ]

        // Apple serves this endpoint only as its metrics media type, and answers a plain
        // JSON `Accept` with 406; the mock does the same.
        let metricsType = "application/vnd.apple.xcode-metrics+json"
        let summary = try await call(
            "asc_perf_power_metrics",
            ["app_id": .string("123"), "metric_type": .string("LAUNCH")],
            [jsonCanned(payload, requiredAccept: metricsType)]
        )
        #expect(text(summary).contains("50% slower"))
        #expect(text(summary).contains("\"regressions\""))
        #expect(!text(summary).contains("metricCategories"), "the reduced view drops Apple's nesting")

        let raw = try await call(
            "asc_perf_power_metrics",
            ["app_id": .string("123"), "raw": .bool(true)],
            [jsonCanned(payload, requiredAccept: metricsType)]
        )
        #expect(text(raw).contains("metricCategories"))
    }

    @Test("asc_api_get sends the media type Apple requires for metrics and diagnostic logs")
    func rawToolAcceptHeaders() async throws {
        let metrics = try await call(
            "asc_api_get",
            ["path": .string("/v1/builds/b1/perfPowerMetrics")],
            [jsonCanned(["productData": []], requiredAccept: "application/vnd.apple.xcode-metrics+json")]
        )
        #expect(text(metrics).contains("productData"))

        let logs = try await call(
            "asc_api_get",
            ["path": .string("/v1/diagnosticSignatures/sig-1/logs?limit=1")],
            [jsonCanned(["productData": []], requiredAccept: "application/vnd.apple.diagnostic-logs+json")]
        )
        #expect(text(logs).contains("productData"))

        let apps = try await call(
            "asc_api_get",
            ["path": .string("/v1/apps")],
            [jsonCanned(["data": []], requiredAccept: "application/json")]
        )
        #expect(text(apps).contains("data"))
    }

    @Test("asc_api_get says so when Apple answers with an empty body")
    func rawToolEmptyBody() async throws {
        let result = try await call(
            "asc_api_get",
            ["path": .string("/v1/apps/123/appStoreVersions")],
            [.init(statusCode: 200, body: Data())]
        )
        #expect(text(result).contains("empty body"))
    }
}
