import Foundation
import Testing

@testable import AppStoreConnectKit

@Suite("Release hardening", .serialized)
struct ReleaseHardeningTests {
    private static let app = MockHTTPResponse.json(["data": [["id": "app-1", "attributes": ["bundleId": "com.example.app"]]]])
    private static let ok = MockHTTPResponse.json(["data": ["id": "ok"]])
    private static let empty = MockHTTPResponse.json(["data": [String]()])

    private static func versions(_ entries: [(id: String, state: String)]) -> MockHTTPResponse {
        .json([
            "data": entries.map { entry in
                ["id": entry.id, "attributes": ["versionString": entry.id, "appVersionState": entry.state]]
            }
        ])
    }

    private static func version(_ state: String, app: String = "app-1") -> MockHTTPResponse {
        .json([
            "data": [
                "id": "v", "attributes": ["platform": "IOS", "appVersionState": state],
                "relationships": ["app": ["data": ["type": "apps", "id": app]]],
            ]
        ])
    }

    private static func infos(_ entries: [(id: String, state: String)]) -> MockHTTPResponse {
        .json(["data": entries.map { ["id": $0.id, "attributes": ["state": $0.state]] }])
    }

    /// A metadata directory holding `files`, keyed by `locale/file`.
    private func directory(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ascmcp-hardening-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        return root
    }

    private func push(
        _ client: AppStoreConnectClient, _ directory: URL
    ) async throws
        -> AppStoreReleaseService.MetadataSyncResult
    {
        try await AppStoreReleaseService(client: client).pushMetadata(
            bundleID: "com.example.app", directory: directory.path, resolveVersionString: { "2.0.0" })
    }

    private func failure(_ operation: () async throws -> Void) async throws -> ASCReleaseError {
        try #require(await #expect(throws: ASCReleaseError.self) { try await operation() })
    }

    /// Requires an ``ASCError/invalidConfiguration(reason:)``: App Store Connect answered, and what
    /// it holds is what stands in the way.
    private func expectConfigurationError(_ operation: () async throws -> Void) async throws {
        let error = try #require(await #expect(throws: ASCError.self) { try await operation() })
        guard case .invalidConfiguration = error else {
            Issue.record("expected a configuration error, got \(error)")
            return
        }
    }

    @Test("An app this key cannot see, or without an app info, is a configuration error", arguments: [true, false])
    func missingRecords(appExists: Bool) async throws {
        let client = makeClient(responses: appExists ? [Self.app, Self.empty, Self.empty] : [Self.empty])
        try await expectConfigurationError {
            _ = try await AppStoreReleaseService(client: client)
                .pullMetadata(bundleID: "com.example.app", directory: "/nonexistent")
        }
    }

    private struct VersionLookupError: Error, Equatable {
        let id: Int
    }

    @Test("An error from the version closure is rethrown unchanged", arguments: [true, false])
    func closureErrorIsUnchanged(pushing: Bool) async throws {
        let dir = try directory(["en-US/keywords.txt": "a"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let methods = LockedBox<[String]>([])
        let client = makeClientRecording(observedMethods: methods, responses: [Self.app, Self.empty])
        let service = AppStoreReleaseService(client: client)

        await #expect(throws: VersionLookupError(id: 7)) {
            if pushing {
                _ = try await service.pushMetadata(
                    bundleID: "com.example.app", directory: dir.path,
                    resolveVersionString: { throw VersionLookupError(id: 7) })
            } else {
                _ = try await service.submitForReview(
                    bundleID: "com.example.app", automaticRelease: false, phasedRelease: false,
                    build: .alreadyAttached,
                    resolveVersionString: { throw VersionLookupError(id: 7) })
            }
        }
        #expect(methods.value == ["GET", "GET"])
    }

    @Test("An unreadable metadata file fails before any request")
    func unreadableFile() async throws {
        let dir = try directory(["de-DE/name.txt": "Name", "en-US/name.txt": "Name"])
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data([0xFF, 0xFE, 0xFD]).write(to: dir.appendingPathComponent("en-US/description.txt"))
        let requests = LockedBox<[String]>([])
        let client = makeClientRecording(observedURLs: requests, responses: [])

        let failed = try await failure { _ = try await push(client, dir) }

        #expect(failed.phase == .readMetadata)
        #expect(failed.completed.isEmpty)
        #expect(failed.underlying.localizedDescription.contains("en-US/description.txt"))
        #expect(requests.value.isEmpty)
    }

    @Test("A directory or dangling link in place of a metadata file fails", arguments: [true, false])
    func unusableEntry(isDirectory: Bool) async throws {
        let dir = try directory(["en-US/name.txt": "Name"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let entry = dir.appendingPathComponent("en-US/keywords.txt")
        if isDirectory {
            try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: true)
        } else {
            try FileManager.default.createSymbolicLink(
                atPath: entry.path, withDestinationPath: dir.appendingPathComponent("gone").path)
        }

        let failed = try await failure { _ = try await push(makeClient(responses: []), dir) }

        #expect(failed.phase == .readMetadata)
    }

    @Test("A missing metadata directory fails before any request")
    func missingDirectory() async throws {
        let failed = try await failure {
            _ = try await push(makeClient(responses: []), URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)"))
        }
        #expect(failed.phase == .readMetadata)
    }

    @Test("The snapshot is sorted by locale and skips hidden entries")
    func sortedSnapshot() throws {
        let dir = try directory([
            "fr-FR/name.txt": "c", "de-DE/name.txt": " a \n", "en-US/name.txt": "b", ".hidden/name.txt": "x",
            "notes.md": "x",
        ])
        defer { try? FileManager.default.removeItem(at: dir) }

        let snapshot = try LocalizedMetadata.snapshot(directory: dir.path)

        #expect(snapshot.map(\.locale) == ["de-DE", "en-US", "fr-FR"])
        #expect(snapshot.first?.name == "a")
        #expect(snapshot.first?.subtitle == nil)
    }

    @Test("Push targets the editable version and app info, not the first of the page")
    func selectsEditable() async throws {
        let dir = try directory(["en-US/name.txt": "Name", "en-US/keywords.txt": "a"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let urls = LockedBox<[String]>([])
        let client = makeClientRecording(
            observedURLs: urls,
            responses: [
                Self.app,
                Self.versions([("live", "READY_FOR_DISTRIBUTION"), ("next", "METADATA_REJECTED")]),
                Self.infos([("info-live", "READY_FOR_DISTRIBUTION"), ("info-next", "PREPARE_FOR_SUBMISSION")]),
                Self.empty, Self.ok, Self.empty, Self.ok,
            ])

        let result = try await push(client, dir)

        #expect(result.appStoreVersionID == "next")
        #expect(urls.value.contains { $0.contains("/v1/appInfos/info-next/appInfoLocalizations") })
        #expect(urls.value.contains { $0.contains("/v1/appStoreVersions/next/appStoreVersionLocalizations") })
        #expect(!urls.value.contains { $0.contains("limit=1&") || $0.hasSuffix("limit=1") })
    }

    @Test("A version in review is not replaced by a new one")
    func inReviewBlocks() async throws {
        let dir = try directory(["en-US/keywords.txt": "a"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let methods = LockedBox<[String]>([])
        let client = makeClientRecording(
            observedMethods: methods,
            responses: [Self.app, Self.versions([("live", "READY_FOR_DISTRIBUTION"), ("next", "IN_REVIEW")])])

        let failed = try await failure { _ = try await push(client, dir) }

        #expect(failed.phase == .resolveVersion)
        #expect(failed.underlying.localizedDescription.contains("next is IN_REVIEW"))
        #expect(methods.value == ["GET", "GET"])
    }

    @Test("Promotional text alone goes to the live version")
    func promotionalTextOnLive() async throws {
        let dir = try directory(["en-US/promotional_text.txt": "Sale"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let client = makeClient(responses: [
            Self.app, Self.versions([("live", "READY_FOR_DISTRIBUTION")]), Self.empty, Self.ok,
        ])

        #expect(try await push(client, dir).appStoreVersionID == "live")
    }

    @Test("A failed upload names the phase and what was already done")
    func partialPush() async throws {
        let dir = try directory(["de-DE/keywords.txt": "a", "en-US/keywords.txt": "b"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let client = makeClient(responses: [
            Self.app, Self.empty,
            .json(["data": ["id": "new", "attributes": ["versionString": "2.0.0"]]]),
            Self.empty, Self.ok,
            Self.empty, .error(statusCode: 409, body: "conflict"),
        ])

        let failed = try await failure { _ = try await push(client, dir) }

        #expect(failed.phase == .uploadVersionLocalization)
        #expect(
            failed.completed == [
                "created App Store version 2.0.0 (new)", "uploaded the version localization for de-DE",
            ])
        guard case ASCError.apiError(409, _) = failed.underlying else {
            Issue.record("unexpected underlying error \(failed.underlying)")
            return
        }
    }

    @Test("A synced version id is submitted without looking versions up")
    func submitsGivenVersion() async throws {
        let urls = LockedBox<[String]>([])
        let client = makeClientRecording(
            observedURLs: urls,
            responses: [Self.app, Self.version("READY_FOR_REVIEW"), Self.empty, Self.ok, Self.ok, Self.ok, Self.ok])

        let result = try await AppStoreReleaseService(client: client).submitForReview(
            bundleID: "com.example.app", appStoreVersionID: "synced", automaticRelease: false, phasedRelease: false, build: .alreadyAttached
        )

        #expect(result.appStoreVersionID == "synced")
        #expect(!urls.value.contains { $0.contains("/appStoreVersions?") })
    }

    @Test("A failed submit step lists the earlier steps")
    func partialSubmit() async throws {
        let client = makeClient(responses: [
            Self.app, Self.version("PREPARE_FOR_SUBMISSION"), Self.empty, Self.ok,
            .json(["data": ["id": "sub-1"]]), Self.ok, .error(statusCode: 409, body: "not ready"),
        ])

        let failed = try await failure {
            _ = try await AppStoreReleaseService(client: client).submitForReview(
                bundleID: "com.example.app", appStoreVersionID: "v", automaticRelease: false, phasedRelease: false, build: .alreadyAttached)
        }

        #expect(failed.phase == .submit)
        #expect(
            failed.completed == [
                "set release type MANUAL on version v", "created review submission sub-1",
                "added version v to review submission sub-1",
            ])
        let message = failed.localizedDescription
        #expect(message.hasPrefix("Failed to submit the review submission."))
        #expect(message.contains("Already completed: set release type MANUAL"))
    }

    @Test("A live version is not submitted; a new one is created")
    func submitSkipsLive() async throws {
        let client = makeClient(responses: [
            Self.app, Self.versions([("live", "READY_FOR_DISTRIBUTION")]),
            .json(["data": ["id": "new"]]), Self.empty, Self.ok, .json(["data": ["id": "sub"]]), Self.ok, Self.ok,
        ])

        let result = try await AppStoreReleaseService(client: client).submitForReview(
            bundleID: "com.example.app", automaticRelease: false, phasedRelease: false,
            build: .alreadyAttached,
            resolveVersionString: { "2.0.0" })

        #expect(result.appStoreVersionID == "new")
    }

    @Test("Updating release notes needs an editable version")
    func whatsNewNeedsEditable() async throws {
        let client = makeClient(responses: [Self.app, Self.versions([("live", "READY_FOR_DISTRIBUTION")])])

        try await expectConfigurationError {
            try await AppStoreReleaseService(client: client)
                .updateWhatsNew(bundleID: "com.example.app", locale: "en-US", whatsNew: "x")
        }
    }

    @Test("Updating the app info needs an editable one")
    func appInfoNeedsEditable() async throws {
        let client = makeClient(responses: [Self.app, Self.infos([("live", "READY_FOR_DISTRIBUTION")])])

        try await expectConfigurationError {
            _ = try await AppStoreReleaseService(client: client)
                .updateAppInfoLocalization(bundleID: "com.example.app", locale: "en-US", name: "x")
        }
    }

    @Test("Pull reads the editable version and app info beside live ones")
    func pullPrefersEditable() async throws {
        let dir = try directory([:])
        defer { try? FileManager.default.removeItem(at: dir) }
        let urls = LockedBox<[String]>([])
        let client = makeClientRecording(
            observedURLs: urls,
            responses: [
                Self.app,
                Self.versions([("live", "READY_FOR_DISTRIBUTION"), ("next", "PREPARE_FOR_SUBMISSION")]),
                Self.infos([("info-live", "READY_FOR_DISTRIBUTION"), ("info-next", "PREPARE_FOR_SUBMISSION")]),
                Self.empty, Self.empty,
            ])

        let result = try await AppStoreReleaseService(client: client)
            .pullMetadata(bundleID: "com.example.app", directory: dir.path)

        #expect(result.appStoreVersionID == "next")
        #expect(urls.value.contains { $0.contains("/v1/appInfos/info-next/") })
    }

    @Test(
        "A passed version that cannot be submitted is refused before any change",
        arguments: [("WAITING_FOR_REVIEW", "app-1"), ("READY_FOR_DISTRIBUTION", "app-1"), ("REJECTED", "app-2")])
    func refusesUnsubmittableVersion(state: String, owner: String) async throws {
        let methods = LockedBox<[String]>([])
        let client = makeClientRecording(
            observedMethods: methods, responses: [Self.app, Self.version(state, app: owner)])

        let failed = try await failure {
            _ = try await AppStoreReleaseService(client: client).submitForReview(
                bundleID: "com.example.app", appStoreVersionID: "v", automaticRelease: false, phasedRelease: false, build: .alreadyAttached)
        }

        #expect(failed.phase == .resolveVersion)
        #expect(methods.value == ["GET", "GET"])
    }

    @Test("The underlying status stays readable", arguments: [401, 429])
    func keepsUnderlyingStatus(status: Int) async throws {
        let failed = try await failure {
            _ = try await AppStoreReleaseService(client: makeClient(responses: [.error(statusCode: status, body: "no")]))
                .submitForReview(
                    bundleID: "com.example.app", appStoreVersionID: "v", automaticRelease: false, phasedRelease: false,
                    build: .alreadyAttached)
        }

        guard case .apiError(let code, _) = failed.ascError else {
            Issue.record("unexpected underlying error \(failed.underlying)")
            return
        }
        #expect(code == status)
    }

    @Test(
        "A directory with nothing to push fails before any request",
        arguments: [[:], ["en-US/keywords.txt": " \n"], ["notes.md": "x"]])
    func nothingToPush(files: [String: String]) async throws {
        let dir = try directory(files)
        defer { try? FileManager.default.removeItem(at: dir) }
        let requests = LockedBox<[String]>([])
        let client = makeClientRecording(observedURLs: requests, responses: [])

        let failed = try await failure { _ = try await push(client, dir) }

        #expect(failed.phase == .readMetadata)
        #expect(requests.value.isEmpty)
    }

    @Test("An empty field file leaves the remote field alone")
    func emptyFileIsNotSent() async throws {
        let dir = try directory(["en-US/keywords.txt": "\n", "en-US/description.txt": "Text", "fr-FR/keywords.txt": ""])
        defer { try? FileManager.default.removeItem(at: dir) }
        let bodies = LockedBox<[[String: Any]]>([])
        let client = makeClientRecording(
            observedBodies: bodies,
            responses: [Self.app, Self.versions([("v", "PREPARE_FOR_SUBMISSION")]), Self.empty, Self.ok])

        let result = try await push(client, dir)

        #expect(result.localesProcessed == 1)
        let data = try #require(bodies.value.last?["data"] as? [String: Any])
        let attributes = try #require(data["attributes"] as? [String: Any])
        #expect(attributes["description"] as? String == "Text")
        #expect(attributes["keywords"] == nil)
    }
}
