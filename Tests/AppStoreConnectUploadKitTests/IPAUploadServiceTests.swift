#if os(macOS)
import Foundation
import SwiftyShell
import Testing

@testable import AppStoreConnectKit
@testable import AppStoreConnectUploadKit

@Suite("IPAUploadService", .serialized)
struct IPAUploadServiceTests {
    private func makeTempIPA() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ascmcp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("App.ipa")
        try Data("not a real ipa".utf8).write(to: url)
        return url
    }

    /// Give only the mock shell a simulated home; never stage test keys in the user's home.
    private func mockShell(for ipa: URL, executor: any CommandExecutor) -> ShellContext {
        ShellContext(executor: executor, environment: ["HOME": ipa.deletingLastPathComponent().path])
    }

    private let credentials = ASCCredentials(
        keyID: "KEY",
        issuerID: "ISSUER",
        privateKeyData: Data("placeholder".utf8)
    )

    private func client() -> AppStoreConnectClient {
        AppStoreConnectClient(
            keyID: "KEY",
            issuerID: "ISSUER",
            privateKeyData: Data("placeholder".utf8),
            tokenProvider: { "test-token" }
        )
    }

    @Test("missing IPA throws uploadFailed")
    func missingIPA() async throws {
        let shell = ShellContext(executor: MockExecutor { _, _ in ShellOutput(stdout: "", stderr: "", exitCode: 0) })
        await #expect(throws: ASCError.self) {
            _ = try await IPAUploadService(client: client()).uploadIPA(
                at: URL(fileURLWithPath: "/no/such/App.ipa"),
                bundleID: "com.example.app",
                credentials: credentials,
                shell: shell
            )
        }
    }

    @Test("altool non-zero exit throws uploadFailed")
    func altoolFailure() async throws {
        let ipa = try makeTempIPA()
        defer { try? FileManager.default.removeItem(at: ipa.deletingLastPathComponent()) }

        let shell = mockShell(
            for: ipa,
            executor: MockExecutor { command, _ in
                if command.description.contains("altool") {
                    throw ShellError.exitFailure(
                        command: command.description,
                        output: ShellOutput(stdout: "", stderr: "auth failure", exitCode: 1)
                    )
                }
                return ShellOutput(stdout: "", stderr: "", exitCode: 0)
            }
        )

        await #expect(throws: ASCError.self) {
            _ = try await IPAUploadService(client: client()).uploadIPA(
                at: ipa,
                bundleID: "com.example.app",
                credentials: credentials,
                shell: shell
            )
        }
    }

    @Test("altool success with resolveBuildID false returns a result")
    func altoolSuccessNoResolve() async throws {
        let ipa = try makeTempIPA()
        defer { try? FileManager.default.removeItem(at: ipa.deletingLastPathComponent()) }

        let shell = mockShell(for: ipa, executor: MockExecutor { _, _ in ShellOutput(stdout: "{}", stderr: "", exitCode: 0) })

        let result = try await IPAUploadService(client: client()).uploadIPA(
            at: ipa,
            bundleID: "com.example.app",
            credentials: credentials,
            shell: shell,
            resolveBuildID: false
        )
        #expect(result.fileName == ipa.lastPathComponent)
        #expect(result.buildID == nil)
    }

    @Test("altool success with resolveBuildID true resolves the app and polls for the build")
    func altoolSuccessResolvesBuild() async throws {
        let ipa = try makeTempIPA()
        defer { try? FileManager.default.removeItem(at: ipa.deletingLastPathComponent()) }

        let shell = mockShell(
            for: ipa,
            executor: MockExecutor { command, _ in
                if command.description.contains("plutil") {
                    return ShellOutput(stdout: "142\n", stderr: "", exitCode: 0)
                }
                return ShellOutput(stdout: "{}", stderr: "", exitCode: 0)
            }
        )
        let mockClient = makeMockUploadClient([
            uploadJSON(["data": [["id": "app-1", "attributes": ["bundleId": "com.example.app"]]]]),
            uploadJSON(["data": [build("build-99", uploaded: Date())]]),
        ])

        let result = try await IPAUploadService(client: mockClient, pollMaxAttempts: 1, pollDelaySeconds: 0).uploadIPA(
            at: ipa,
            bundleID: "com.example.app",
            credentials: credentials,
            shell: shell,
            resolveBuildID: true
        )
        #expect(result.appID == "app-1")
        #expect(result.buildID == "build-99")

        let query = try #require(UploadMockURLProtocol.requestedURLs.last?.query(percentEncoded: false))
        #expect(query.contains("filter[preReleaseVersion.version]="))
        #expect(query.contains("filter[preReleaseVersion.platform]=IOS"))
    }

    private func build(_ id: String, uploaded: Date) -> [String: Any] {
        ["id": id, "attributes": ["version": "142", "uploadedDate": ISO8601DateFormatter().string(from: uploaded)]]
    }

    @Test("an earlier upload with the same numbers is never returned")
    func earlierBuildIsIgnored() async throws {
        let ipa = try makeTempIPA()
        defer { try? FileManager.default.removeItem(at: ipa.deletingLastPathComponent()) }

        let shell = mockShell(
            for: ipa,
            executor: MockExecutor { command, _ in
                if command.description.contains("plutil") {
                    return ShellOutput(stdout: "142\n", stderr: "", exitCode: 0)
                }
                return ShellOutput(stdout: "{}", stderr: "", exitCode: 0)
            }
        )
        let mockClient = makeMockUploadClient([
            uploadJSON(["data": [["id": "app-1", "attributes": ["bundleId": "com.example.app"]]]]),
            uploadJSON(["data": [build("old-build", uploaded: Date().addingTimeInterval(-86_400))]]),
            uploadJSON(["data": [build("new-build", uploaded: Date())]]),
        ])

        let result = try await IPAUploadService(client: mockClient, pollMaxAttempts: 2, pollDelaySeconds: 0).uploadIPA(
            at: ipa,
            bundleID: "com.example.app",
            credentials: credentials,
            shell: shell
        )
        #expect(result.buildID == "new-build")
    }

    @Test("resolveBuildID true throws when the build never appears in App Store Connect")
    func pollExhaustsWithoutBuild() async throws {
        let ipa = try makeTempIPA()
        defer { try? FileManager.default.removeItem(at: ipa.deletingLastPathComponent()) }

        let shell = mockShell(
            for: ipa,
            executor: MockExecutor { command, _ in
                if command.description.contains("plutil") {
                    return ShellOutput(stdout: "142\n", stderr: "", exitCode: 0)
                }
                return ShellOutput(stdout: "{}", stderr: "", exitCode: 0)
            }
        )
        let mockClient = makeMockUploadClient([
            uploadJSON(["data": [["id": "app-1", "attributes": ["bundleId": "com.example.app"]]]]),
            uploadJSON(["data": [String]()]),
        ])

        await #expect(throws: ASCError.self) {
            _ = try await IPAUploadService(client: mockClient, pollMaxAttempts: 1, pollDelaySeconds: 0).uploadIPA(
                at: ipa,
                bundleID: "com.example.app",
                credentials: credentials,
                shell: shell,
                resolveBuildID: true
            )
        }
    }
}
#endif
