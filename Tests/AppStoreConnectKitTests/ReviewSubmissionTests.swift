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
}
