import Foundation
import Testing

@testable import AppStoreConnectKit

@Suite("Review submission", .serialized)
struct ReviewSubmissionTests {
    private static let lookups: [MockHTTPResponse] = [
        .json(["data": [["id": "app-1", "attributes": ["bundleId": "com.example.app"]]]]),
        .json(["data": [["id": "ver-1", "attributes": ["versionString": "1.0.0", "appVersionState": "PREPARE_FOR_SUBMISSION"]]]]),
        .json(["data": [["id": "sub-1", "attributes": ["state": "READY_FOR_REVIEW"]]]]),
    ]

    private static func items(versionID: String) -> MockHTTPResponse {
        .json([
            "data": [
                [
                    "id": "item-1",
                    "attributes": ["state": "READY_FOR_REVIEW"],
                    "relationships": ["appStoreVersion": ["data": ["type": "appStoreVersions", "id": versionID]]],
                ]
            ]
        ])
    }

    private func submit(_ client: AppStoreConnectClient) async throws -> AppStoreReleaseService.ReviewSubmissionResult {
        try await AppStoreReleaseService(client: client).submitForReview(
            bundleID: "com.example.app", automaticRelease: false, phasedRelease: false,
            build: .alreadyAttached,
            resolveVersionString: { "1.0.0" })
    }

    @Test("A draft already holding the version is submitted, without a second submission or item")
    func finishesDraft() async throws {
        let methods = LockedBox<[String]>([])
        let client = makeClientRecording(
            observedMethods: methods,
            responses: Self.lookups + [
                Self.items(versionID: "ver-1"),
                .json(["data": ["id": "ver-1", "attributes": ["versionString": "1.0.0", "appVersionState": "PREPARE_FOR_SUBMISSION"]]]),
                .json(["data": ["id": "sub-1"]]),
            ])

        let result = try await submit(client)

        #expect(result.reviewSubmissionID == "sub-1")
        #expect(methods.value == ["GET", "GET", "GET", "GET", "PATCH", "PATCH"])
    }

    @Test("A draft holding something else is not submitted, and nothing is changed")
    func leavesForeignDraft() async throws {
        let methods = LockedBox<[String]>([])
        let client = makeClientRecording(
            observedMethods: methods, responses: Self.lookups + [Self.items(versionID: "ver-other")])

        await #expect(throws: ASCReleaseError.self) { try await submit(client) }

        #expect(methods.value.allSatisfy { $0 == "GET" })
    }

    @Test("The release type follows automaticRelease alone; a phased release is created either way", arguments: [true, false])
    func phasedReleaseKeepsReleaseType(automatic: Bool) async throws {
        let bodies = LockedBox<[[String: Any]]>([])
        let client = makeClientRecording(
            observedBodies: bodies,
            responses: [
                Self.lookups[0], Self.lookups[1], .json(["data": [[String: String]]()]),
                .json(["data": ["id": "ver-1"]]), .json(["data": NSNull()]), .json(["data": ["id": "phased-1"]]),
                .json(["data": ["id": "sub-1"]]), .json(["data": ["id": "item-1"]]), .json(["data": ["id": "sub-1"]]),
            ])

        _ = try await AppStoreReleaseService(client: client).submitForReview(
            bundleID: "com.example.app", automaticRelease: automatic, phasedRelease: true,
            build: .alreadyAttached,
            resolveVersionString: { "1.0.0" })

        let resources = bodies.value.compactMap { $0["data"] as? [String: Any] }
        let releaseTypes = resources.compactMap { ($0["attributes"] as? [String: Any])?["releaseType"] as? String }
        #expect(releaseTypes == [automatic ? "AFTER_APPROVAL" : "MANUAL"])
        #expect(resources.contains { $0["type"] as? String == "appStoreVersionPhasedReleases" })
    }

    @Test("Submitting a known version attaches the chosen build first, and only then")
    func knownVersionBuild() async throws {
        let version = MockHTTPResponse.json([
            "data": ["id": "ver-1", "attributes": ["platform": "IOS", "appVersionState": "PREPARE_FOR_SUBMISSION"]]
        ])
        let link = "PATCH /v1/appStoreVersions/ver-1/relationships/build"
        for (build, isAttached) in [
            (AppStoreReleaseService.BuildSelection.attach(buildID: "build-7"), true), (.alreadyAttached, false),
        ] {
            let requests = LockedBox<[(line: String, body: String)]>([])
            let client = makeClientAnswering { request in
                let line = "\(request.httpMethod ?? "") \(request.url?.path ?? "")"
                requests.mutate { $0.append((line, String(decoding: request.bodyData ?? Data(), as: UTF8.self))) }
                switch line {
                case "GET /v1/apps": return Self.lookups[0]
                case "GET /v1/appStoreVersions/ver-1": return version
                case "GET /v1/reviewSubmissions": return .json(["data": [String]()])
                case link: return .empty(statusCode: 204)
                default: return .json(["data": ["id": "sub-1"]])
                }
            }

            _ = try await AppStoreReleaseService(client: client).submitForReview(
                bundleID: "com.example.app", appStoreVersionID: "ver-1", automaticRelease: false,
                phasedRelease: false, build: build)

            let writes = requests.value.filter { !$0.line.hasPrefix("GET") }
            #expect((writes.first?.line == link) == isAttached)
            #expect(writes.contains { $0.line == link } == isAttached)
            #expect(writes.contains { $0.body.contains("build-7") } == isAttached)
        }
    }

    @Test("Calls written for 0.6 still compile and submit the attached build")
    @available(*, deprecated)
    func deprecatedOverloads() async throws {
        let paths = LockedBox<[String]>([])
        let version = MockHTTPResponse.json([
            "data": ["id": "ver-1", "attributes": ["platform": "IOS", "appVersionState": "PREPARE_FOR_SUBMISSION"]]
        ])
        let service = AppStoreReleaseService(
            client: makeClientAnswering { request in
                let path = request.url?.path ?? ""
                paths.mutate { $0.append(path) }
                switch (request.httpMethod, path) {
                case ("GET", "/v1/apps"): return Self.lookups[0]
                case ("GET", "/v1/apps/app-1/appStoreVersions"): return Self.lookups[1]
                case ("GET", "/v1/appStoreVersions/ver-1"): return version
                case ("GET", "/v1/reviewSubmissions"): return .json(["data": [String]()])
                default: return .json(["data": ["id": "sub-1"]])
                }
            })

        let found = try await service.submitForReview(
            bundleID: "com.example.app", automaticRelease: false, phasedRelease: false,
            resolveVersionString: { "1.0.0" })
        let known = try await service.submitForReview(
            bundleID: "com.example.app", appStoreVersionID: "ver-1", automaticRelease: false, phasedRelease: false)

        #expect(found.reviewSubmissionID == "sub-1" && known.reviewSubmissionID == "sub-1")
        #expect(!paths.value.contains { $0.hasSuffix("/relationships/build") })
    }
}
