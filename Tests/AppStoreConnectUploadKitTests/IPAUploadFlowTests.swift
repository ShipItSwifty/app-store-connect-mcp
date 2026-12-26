#if os(macOS)
import Foundation
import SwiftyShell
import Testing

@testable import AppStoreConnectKit
@testable import AppStoreConnectUploadKit

extension UploadKitTests {
    /// The whole upload against real archives, read with the real `unzip` and `plutil`, and a store that
    /// answers according to the query. Only `altool` is replaced.
    @Suite("IPA upload flow")
    struct IPAUploadFlowTests {
        private let credentials = ASCCredentials(
            keyID: "KEY", issuerID: "ISSUER", privateKeyData: Data("placeholder".utf8))

        private func upload(
            _ ipa: IPAFixture,
            executor: FakeAltoolExecutor = FakeAltoolExecutor(),
            attempts: Int = 1,
            answer: @escaping UploadMockURLProtocol.Handler
        ) async throws -> IPAUploadService.Result {
            let client = makeAnsweringUploadClient(answer)
            // Test keys are staged in a scratch directory, never in the user's.
            let shell = ShellContext(
                executor: executor, environment: ["HOME": ipa.directory.path, "TMPDIR": ipa.directory.path])
            return try await IPAUploadService(client: client, pollMaxAttempts: attempts, pollDelaySeconds: 0)
                .uploadIPA(at: ipa.url, bundleID: "com.example.app", credentials: credentials, shell: shell)
        }

        private func upload(
            _ ipa: IPAFixture, to store: FakeStore, executor: FakeAltoolExecutor = FakeAltoolExecutor()
        ) async throws -> IPAUploadService.Result {
            try await upload(ipa, executor: executor, answer: store.answer)
        }

        // MARK: - Reading the archive

        @Test(
            "The main bundle's versions are used when the IPA nests other apps",
            arguments: [PropertyListSerialization.PropertyListFormat.binary, .xml])
        func nestedBundles(format: PropertyListSerialization.PropertyListFormat) async throws {
            let ipa = try await IPAFixture(
                [
                    ("Example.app/Watch/ExampleWatch.app", "9.9", "7"),
                    ("Example.app/AppClips/ExampleClip.app", "9.9", "8"),
                    ("Example.app", "2.1", "42"),
                    ("Example.app/PlugIns/ExampleWidget.appex", "9.9", "9"),
                ], format: format)
            defer { ipa.remove() }
            var store = FakeStore()
            store.builds = [
                .init(id: "nested", version: "9.9", build: "7"), .init(id: "main", version: "2.1", build: "42"),
            ]

            let result = try await upload(ipa, to: store)

            #expect(result.buildID == "main")
        }

        @Test("A bundle name with pattern characters, spaces or accents is read", arguments: ["Ex [Beta]* 1.app", "Café.app"])
        func unusualBundleNames(name: String) async throws {
            let ipa = try await IPAFixture([(name, "2.1", "42"), ("\(name)/Watch/W.app", "9.9", "7")])
            defer { ipa.remove() }
            var store = FakeStore()
            store.builds = [.init(id: "main", version: "2.1", build: "42")]

            let result = try await upload(ipa, to: store)

            #expect(result.buildID == "main")
        }

        // MARK: - Matching the build

        @Test(
            "A build App Store Connect lists under an equivalent version is found",
            arguments: [
                ("2026.01.05", "0042", "2026.1.5", "42"), ("2.1.0", "42", "2.1", "42"), ("2.1", "42", "2.1.0", "42"),
                ("2.1", "1.0", "2.1", "1"), ("2.1", "202612240930001122334455", "2.1", "202612240930001122334455"),
            ])
        func equivalentVersions(version: String, build: String, storedVersion: String, storedBuild: String) async throws {
            let ipa = try await IPAFixture([("Example.app", version, build)])
            defer { ipa.remove() }
            var store = FakeStore()
            store.builds = [.init(id: "mine", version: storedVersion, build: storedBuild)]

            let result = try await upload(ipa, to: store)

            #expect(result.buildID == "mine")
        }

        @Test("Other numbers, another platform and earlier uploads are never taken for this build")
        func differentBuilds() async throws {
            let ipa = try await IPAFixture([("Example.app", "2.1", "42")])
            defer { ipa.remove() }
            let earlier = Date().addingTimeInterval(-86_400)
            var store = FakeStore()
            store.builds = [
                .init(id: "b1", version: "2.1", build: "420"), .init(id: "b2", version: "2.1", build: "4.2"),
                .init(id: "b3", version: "2.10", build: "42"), .init(id: "b4", version: "2.1.1", build: "42"),
                .init(id: "b5", version: "21", build: "42"),
                .init(id: "b6", version: "2.1", build: "42", platform: "TV_OS"),
                .init(id: "b7", version: "2.1", build: "42", uploaded: earlier),
            ]
            let executor = FakeAltoolExecutor()

            await #expect(throws: ASCUploadedBuildError.self) {
                try await upload(ipa, to: store, executor: executor)
            }
            #expect(executor.altool.recordedCommands.count == 1)
        }

        // MARK: - Before the upload

        @Test("Nothing is uploaded when no app has exactly this bundle id")
        func unknownApp() async throws {
            let ipa = try await IPAFixture([("Example.app", "2.1", "42")])
            defer { ipa.remove() }
            var store = FakeStore()
            store.apps = [("app-dev", "com.example.app.dev")]
            let executor = FakeAltoolExecutor()

            await #expect(throws: ASCError.self) {
                try await upload(ipa, to: store, executor: executor)
            }
            #expect(executor.altool.recordedCommands.isEmpty)
        }

        @Test("Nothing is uploaded when the archive has no readable Info.plist")
        func unreadableArchive() async throws {
            let ipa = try await IPAFixture([("Example.app/Watch/W.app", "2.1", "42")])
            defer { ipa.remove() }
            let executor = FakeAltoolExecutor()

            await #expect(throws: ASCError.self) {
                try await upload(ipa, to: FakeStore(), executor: executor)
            }
            #expect(executor.altool.recordedCommands.isEmpty)
        }

        @Test("The app with exactly this bundle id is used, not the first one returned")
        func exactApp() async throws {
            let ipa = try await IPAFixture([("Example.app", "2.1", "42")])
            defer { ipa.remove() }
            var store = FakeStore()
            store.apps = [("app-dev", "com.example.app.dev"), ("app-1", "com.example.app")]
            store.builds = [.init(id: "mine", version: "2.1", build: "42")]

            let result = try await upload(ipa, to: store)

            #expect(result.appID == "app-1")
        }

        // MARK: - After the upload

        /// Answers `store`, except for the listed attempts at reading builds, counted from 1.
        private func answering(
            _ store: FakeStore, buildReads: @escaping @Sendable (Int) throws -> UploadMockURLProtocol.Canned?
        ) -> UploadMockURLProtocol.Handler {
            { url in
                guard url.path == "/v1/builds" else { return store.answer(url) }
                let attempt = UploadMockURLProtocol.requestedURLs.filter { $0.path == "/v1/builds" }.count
                return try buildReads(attempt) ?? store.answer(url)
            }
        }

        private var listed: FakeStore {
            var store = FakeStore()
            store.builds = [.init(id: "mine", version: "2.1", build: "42")]
            return store
        }

        @Test("The wait goes on while only an earlier upload with the same numbers is listed")
        func waitsForNewBuild() async throws {
            let ipa = try await IPAFixture([("Example.app", "2.1", "42")])
            defer { ipa.remove() }
            var before = FakeStore()
            before.builds = [.init(id: "old", version: "2.1", build: "42", uploaded: Date().addingTimeInterval(-86_400))]
            let reads = URLComponents(
                string: "https://api.example.test/v1/builds?filter[app]=app-1&sort=-uploadedDate&include=preReleaseVersion")
            let onlyOld = before.answer(try #require(reads?.url))

            let result = try await upload(ipa, attempts: 2, answer: answering(listed) { $0 == 1 ? onlyOld : nil })

            #expect(result.buildID == "mine")
        }

        @Test("A dropped connection or server error while polling does not end the wait")
        func transientPollFailures() async throws {
            let ipa = try await IPAFixture([("Example.app", "2.1", "42")])
            defer { ipa.remove() }

            let result = try await upload(
                ipa, attempts: 3,
                answer: answering(listed) { attempt in
                    switch attempt {
                    case 1: throw URLError(.networkConnectionLost)
                    case 2: return uploadJSON([String: String](), statusCode: 503)
                    default: return nil
                    }
                })

            #expect(result.buildID == "mine")
        }

        @Test("A lookup that fails after the upload says the build is uploaded", arguments: [401, 503, nil])
        func uploadedButUnconfirmed(status: Int?) async throws {
            let ipa = try await IPAFixture([("Example.app", "2.1", "42")])
            defer { ipa.remove() }
            let executor = FakeAltoolExecutor()
            var reported: ASCUploadedBuildError?
            do {
                _ = try await upload(
                    ipa, executor: executor, attempts: 3,
                    answer: answering(FakeStore()) { _ in status.map { uploadJSON([String: String](), statusCode: $0) } })
            } catch let error as ASCUploadedBuildError {
                reported = error
            }

            let error = try #require(reported)
            #expect(error.appID == "app-1" && error.version == "2.1" && error.buildNumber == "42")
            #expect((error.underlying == nil) == (status == nil))
            #expect(executor.altool.recordedCommands.count == 1)
            // A refused credential does not improve by waiting; a server error or an unlisted build may.
            let reads = UploadMockURLProtocol.requestedURLs.filter { $0.path == "/v1/builds" }.count
            #expect(reads == (status == 401 ? 1 : 3))
        }

        @Test("A failed altool run is an upload failure, not an uploaded build")
        func failedUpload() async throws {
            let ipa = try await IPAFixture([("Example.app", "2.1", "42")])
            defer { ipa.remove() }

            await #expect(throws: ASCError.self) {
                try await upload(ipa, to: listed, executor: FakeAltoolExecutor(altoolExitCode: 1))
            }
        }

        @Test("Cancellation after the upload stays a cancellation")
        func cancelledPoll() async throws {
            let ipa = try await IPAFixture([("Example.app", "2.1", "42")])
            defer { ipa.remove() }

            await #expect(throws: URLError.self) {
                try await upload(ipa, attempts: 3, answer: answering(listed) { _ in throw URLError(.cancelled) })
            }
        }
    }
}
#endif
