import Foundation
import Testing

@testable import AppStoreConnectKit

/// An artifact list naming `url`, which is how a download host becomes allowed.
func artifactsNaming(_ url: String) -> MockHTTPResponse {
    .json(["data": [["id": "ar-1", "attributes": ["fileType": "LOG", "fileName": "x.log", "downloadUrl": url]]]])
}

@Suite("CI artifact download + log analysis", .serialized)
struct CIArtifactDownloadTests {
    @Test("downloadArtifact returns bytes on a 2xx response")
    func downloadsBytes() async throws {
        let client = makeClient(responses: [
            artifactsNaming("https://downloads.example.test/logs.txt"),
            .response(statusCode: 200, headers: [:], body: Data("hello logs".utf8)),
        ])
        _ = try await client.ciArtifacts(buildActionID: "act-1")
        let data = try await client.downloadArtifact(from: "https://downloads.example.test/logs.txt")
        #expect(String(decoding: data, as: UTF8.self) == "hello logs")
    }

    @Test("downloadArtifact maps a non-2xx to ASCError.apiError")
    func downloadFailureStatus() async throws {
        let client = makeClient(responses: [
            artifactsNaming("https://downloads.example.test/expired"),
            .response(statusCode: 403, headers: [:], body: Data()),
        ])
        _ = try await client.ciArtifacts(buildActionID: "act-1")
        await #expect(throws: ASCError.self) {
            _ = try await client.downloadArtifact(from: "https://downloads.example.test/expired")
        }
    }

    @Test("downloadArtifact rejects a non-http URL without a request")
    func downloadRejectsBadURL() async {
        let client = makeClient(responses: [])
        await #expect(throws: ASCError.self) {
            _ = try await client.downloadArtifact(from: "ftp://nope/logs")
        }
    }

    @Test("analyzeArtifactLog downloads then parses into findings")
    func analyzeArtifactLog() async throws {
        let log = "Sources/App/Foo.swift:10:5: error: cannot find 'bar' in scope\n** BUILD FAILED **"
        let client = makeClient(responses: [
            artifactsNaming("https://downloads.example.test/xcodebuild.log"),
            .response(statusCode: 200, headers: [:], body: Data(log.utf8)),
        ])
        _ = try await client.ciArtifacts(buildActionID: "act-1")
        let analysis = try await client.analyzeArtifactLog(from: "https://downloads.example.test/xcodebuild.log")
        #expect(analysis.findings.first?.kind == .compileError)
        #expect(analysis.findings.first?.line == 10)
    }

    @Test("analyzeArtifactLog throws for non-UTF-8 (binary) artifacts")
    func analyzeRejectsBinary() async throws {
        let client = makeClient(responses: [
            artifactsNaming("https://downloads.example.test/bundle.zip"),
            .response(statusCode: 200, headers: [:], body: Data([0xFF, 0xFE, 0x00, 0x01])),
        ])
        _ = try await client.ciArtifacts(buildActionID: "act-1")
        await #expect(throws: ASCError.self) {
            _ = try await client.analyzeArtifactLog(from: "https://downloads.example.test/bundle.zip")
        }
    }

    @Test("looksLikeTextLog accepts .log/.txt and rejects xcresult/zip")
    func textLogHeuristic() {
        func artifact(type: String?, name: String?) -> CIFailureReport.FailedAction.Artifact {
            .init(fileType: type, fileName: name, downloadUrl: "https://x")
        }
        #expect(AppStoreConnectClient.looksLikeTextLog(artifact(type: "LOG", name: "xcodebuild.log")))
        #expect(AppStoreConnectClient.looksLikeTextLog(artifact(type: nil, name: "build.txt")))
        #expect(!AppStoreConnectClient.looksLikeTextLog(artifact(type: "XCRESULT", name: "Test.xcresult")))
        #expect(!AppStoreConnectClient.looksLikeTextLog(artifact(type: "LOG_BUNDLE", name: "logs.zip")))
        #expect(!AppStoreConnectClient.looksLikeTextLog(artifact(type: nil, name: "app.ipa")))
    }

    @Test("looksLikeLogBundle recognises LOG_BUNDLE and zipped logs, not xcresult")
    func logBundleHeuristic() {
        func artifact(type: String?, name: String?) -> CIFailureReport.FailedAction.Artifact {
            .init(fileType: type, fileName: name, downloadUrl: "https://x")
        }
        #expect(AppStoreConnectClient.looksLikeLogBundle(artifact(type: "LOG_BUNDLE", name: "logs.zip")))
        #expect(AppStoreConnectClient.looksLikeLogBundle(artifact(type: "LOG", name: "all-logs.zip")))
        #expect(!AppStoreConnectClient.looksLikeLogBundle(artifact(type: "LOG", name: "xcodebuild.log")))
        #expect(!AppStoreConnectClient.looksLikeLogBundle(artifact(type: "XCRESULT", name: "Test.xcresult")))
    }

    @Test("analyzeArtifactLog expands a zipped log bundle and merges findings from every text file")
    func analyzeArtifactLogExpandsBundle() async throws {
        let zip = try makeTestZip([
            "xcodebuild.log": "Sources/App/Foo.swift:10:5: error: cannot find 'bar' in scope\n",
            "scripts/ci_post_xcodebuild.sh.log": "+ ./upload.sh\nfatal error: signing identity not found\n",
            "products/App.ipa.bin": "binary-should-be-skipped",
        ])
        let client = makeClient(responses: [
            artifactsNaming("https://downloads.example.test/all-logs.zip"),
            .response(statusCode: 200, headers: [:], body: zip),
        ])
        _ = try await client.ciArtifacts(buildActionID: "act-1")

        let analysis = try await client.analyzeArtifactLog(from: "https://downloads.example.test/all-logs.zip")
        let kinds = Set(analysis.findings.map(\.kind))
        #expect(kinds.contains(.compileError))
        #expect(analysis.findings.contains { $0.message.contains("signing identity not found") })
    }

    @Test("ciFailureReportWithLogs expands a LOG_BUNDLE artifact and captures script output")
    func failureReportExpandsLogBundle() async throws {
        let zip = try makeTestZip([
            "xcodebuild.log": "** BUILD SUCCEEDED **\n",
            "ci_post_xcodebuild.sh.log": "+ swiftlint --strict\n/src/A.swift:3:1: error: script phase failed\n",
        ])
        let client = makeClientRouting([
            (
                "/ciBuildRuns/run-1/actions",
                .json([
                    "data": [
                        ["id": "act-1", "attributes": ["name": "Archive", "actionType": "ARCHIVE", "completionStatus": "FAILED"]]
                    ]
                ])
            ),
            ("/ciBuildRuns/run-1", .json(["data": ["id": "run-1", "attributes": ["number": 1, "completionStatus": "FAILED"]]])),
            ("/issues", .json(["data": [String]()])),
            ("/testResults", .json(["data": [String]()])),
            (
                "/artifacts",
                .json([
                    "data": [
                        [
                            "id": "ar-1",
                            "attributes": [
                                "fileType": "LOG_BUNDLE", "fileName": "logs.zip", "downloadUrl": "https://dl/logs.zip",
                            ],
                        ]
                    ]
                ])
            ),
            ("dl/logs.zip", .response(statusCode: 200, headers: [:], body: zip)),
        ])

        let result = try await client.ciFailureReportWithLogs(buildRunID: "run-1")
        let analysis = try #require(result.logFindingsByAction["act-1"])
        #expect(analysis.findings.contains { $0.message.contains("script phase failed") })
    }

    @Test("A failure report with more artifacts than the URL set keeps still downloads its own logs")
    func largeReportDownloadsItsOwnLogs() async throws {
        // Six failed actions of 200 artifacts each record 1,200 URLs, so the 200 recorded
        // first, one action's log among them, are evicted before any download starts.
        let actions = (1...6).map { "act-\($0)" }
        let client = makeClientAnswering { request in
            let path = request.url?.path ?? ""
            if request.url?.host == "downloads.example.test" {
                return .response(statusCode: 200, headers: [:], body: Data("Sources/A.swift:1:1: error: boom\n".utf8))
            }
            if path.hasSuffix("/ciBuildRuns/run-1/actions") {
                return .json([
                    "data": actions.map { ["id": $0, "attributes": ["name": $0, "actionType": "BUILD", "completionStatus": "FAILED"]] }
                ])
            }
            if path.hasSuffix("/ciBuildRuns/run-1") {
                return .json(["data": ["id": "run-1", "attributes": ["number": 1, "completionStatus": "FAILED"]]])
            }
            if path.hasSuffix("/artifacts") {
                let action = path.split(separator: "/").dropLast().last.map(String.init) ?? "unknown"
                let log: [String: Any] = [
                    "id": "\(action)-log",
                    "attributes": [
                        "fileType": "LOG", "fileName": "xcodebuild.log",
                        "downloadUrl": "https://downloads.example.test/\(action)/xcodebuild.log",
                    ],
                ]
                let results: [[String: Any]] = (1..<200).map { index in
                    [
                        "id": "\(action)-\(index)",
                        "attributes": [
                            "fileType": "XCRESULT", "fileName": "Test\(index).xcresult",
                            "downloadUrl": "https://downloads.example.test/\(action)/\(index).xcresult",
                        ],
                    ]
                }
                return .json(["data": [log] + results])
            }
            return .json(["data": [String]()])
        }

        let result = try await client.ciFailureReportWithLogs(buildRunID: "run-1")
        #expect(await client.returnedDownloadURLs.count == AppStoreConnectClient.returnedDownloadURLCapacity)
        #expect(Set(result.logFindingsByAction.keys) == Set(actions))
        #expect(!result.skippedArtifacts.contains { $0.contains("Refused") })
    }

    @Test("ciFailureReportWithLogs attaches parsed findings and notes skipped binaries")
    func failureReportWithLogs() async throws {
        let client = makeClientRouting([
            (
                "/ciBuildRuns/run-1/actions",
                .json([
                    "data": [
                        ["id": "act-1", "attributes": ["name": "Build", "actionType": "BUILD", "completionStatus": "FAILED"]]
                    ]
                ])
            ),
            ("/ciBuildRuns/run-1", .json(["data": ["id": "run-1", "attributes": ["number": 3, "completionStatus": "FAILED"]]])),
            ("/issues", .json(["data": [String]()])),
            ("/testResults", .json(["data": [String]()])),
            // One text log and one bundle; the bundle's URL has no route, so its
            // download fails and must land in skippedArtifacts, not sink the report.
            (
                "/artifacts",
                .json([
                    "data": [
                        [
                            "id": "ar-1",
                            "attributes": ["fileType": "LOG", "fileName": "xcodebuild.log", "downloadUrl": "https://dl/x.log"],
                        ],
                        [
                            "id": "ar-2",
                            "attributes": ["fileType": "LOG_BUNDLE", "fileName": "all.zip", "downloadUrl": "https://dl/all.zip"],
                        ],
                    ]
                ])
            ),
            ("dl/x.log", .response(statusCode: 200, headers: [:], body: Data("Sources/A.swift:2:1: error: boom\n".utf8))),
        ])

        let result = try await client.ciFailureReportWithLogs(buildRunID: "run-1", workflowName: "Release")
        #expect(result.report.failedActions.count == 1)
        let analysis = try #require(result.logFindingsByAction["act-1"])
        #expect(analysis.findings.first?.kind == .compileError)
        #expect(result.skippedArtifacts.contains { $0.contains("all.zip") })
    }
}
