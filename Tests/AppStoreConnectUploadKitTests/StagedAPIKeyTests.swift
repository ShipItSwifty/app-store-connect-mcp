#if os(macOS)
import Foundation
import SwiftyShell
import Synchronization
import Testing

@testable import AppStoreConnectKit
@testable import AppStoreConnectUploadKit

private func makeScratch() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("ascmcp-staged-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func permissions(_ path: String) throws -> Int {
    try #require(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
}

private func stagedDirectories(in root: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
        .filter { $0.hasPrefix(StagedAPIKey.directoryPrefix) }
}

/// What `altool` could see while it ran.
private struct SeenKey: Sendable {
    var directory: String
    var directoryPermissions: Int
    var filePermissions: Int
    var contents: Data
}

extension UploadKitTests {
    @Suite("API key while uploading")
    struct UploadKeyTests {
        private let credentials = ASCCredentials(
            keyID: "KEY", issuerID: "ISSUER", privateKeyData: Data("placeholder".utf8))

        private func shell(_ root: URL, executor: any CommandExecutor) -> ShellContext {
            ShellContext(executor: executor, environment: ["HOME": root.path, "TMPDIR": root.path])
        }

        @Test("altool gets a private copy, which is gone before the build is looked for")
        func privateCopy() async throws {
            let ipa = try await IPAFixture([("Example.app", "2.1", "42")])
            defer { ipa.remove() }
            let root = ipa.directory
            let existing = root.appendingPathComponent(".appstoreconnect/private_keys/AuthKey_KEY.p8")
            try FileManager.default.createDirectory(
                at: existing.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("someone else's".utf8).write(to: existing)

            let seen = Mutex<SeenKey?>(nil)
            let executor = FakeAltoolExecutor(
                altool: MockExecutor { command, _ in
                    let directory = try #require(command.environmentOverrides["API_PRIVATE_KEYS_DIR"])
                    let file = directory + "/AuthKey_KEY.p8"
                    let key = try SeenKey(
                        directory: directory, directoryPermissions: permissions(directory),
                        filePermissions: permissions(file), contents: Data(contentsOf: URL(fileURLWithPath: file)))
                    seen.withLock { $0 = key }
                    return ShellOutput(stdout: "{}", stderr: "", exitCode: 0)
                })
            var store = FakeStore()
            store.builds = [.init(id: "mine", version: "2.1", build: "42")]
            let answered = store
            let leftWhilePolling = Mutex<[String]?>(nil)
            let client = makeAnsweringUploadClient { url in
                if url.path == "/v1/builds" {
                    let left = stagedDirectories(in: root)
                    leftWhilePolling.withLock { $0 = left }
                }
                return answered.answer(url)
            }

            _ = try await IPAUploadService(client: client, pollMaxAttempts: 1, pollDelaySeconds: 0).uploadIPA(
                at: ipa.url, bundleID: "com.example.app", credentials: credentials,
                shell: shell(root, executor: executor))

            let key = try #require(seen.withLock { $0 })
            #expect(URL(fileURLWithPath: key.directory).deletingLastPathComponent().path == root.path)
            #expect(key.directoryPermissions == 0o700)
            #expect(key.filePermissions == 0o600)
            #expect(key.contents == credentials.privateKeyData)
            #expect(leftWhilePolling.withLock { $0 } == [])
            #expect(try Data(contentsOf: existing) == Data("someone else's".utf8))
        }

        @Test("The copy is deleted when altool fails or is cancelled", arguments: [false, true])
        func deletedOnFailure(cancelled: Bool) async throws {
            let ipa = try await IPAFixture([("Example.app", "2.1", "42")])
            defer { ipa.remove() }
            let executor = FakeAltoolExecutor(
                altool: MockExecutor { command, _ in
                    if cancelled { throw CancellationError() }
                    throw ShellError.exitFailure(
                        command: command.description, output: ShellOutput(stdout: "", stderr: "no", exitCode: 1))
                })
            let store = FakeStore()

            await #expect(throws: (any Error).self) {
                _ = try await IPAUploadService(client: makeAnsweringUploadClient(store.answer)).uploadIPA(
                    at: ipa.url, bundleID: "com.example.app", credentials: credentials,
                    shell: shell(ipa.directory, executor: executor))
            }

            #expect(executor.altool.recordedCommands.count == 1)
            #expect(stagedDirectories(in: ipa.directory) == [])
        }
    }

    @Suite("Staged API key")
    struct StagedAPIKeyTests {
        private func stage(in root: URL) throws -> StagedAPIKey {
            try StagedAPIKey(keyID: "KEY", data: Data("placeholder".utf8), root: root)
        }

        @Test("A directory nobody holds is removed, one in use is kept")
        func abandoned() throws {
            let root = try makeScratch()
            defer { try? FileManager.default.removeItem(at: root) }
            let running = try stage(in: root)
            defer { running.remove() }
            // As a killed process leaves it: there, and not locked.
            let left = root.appendingPathComponent("\(StagedAPIKey.directoryPrefix)left")
            try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
            try Data("placeholder".utf8).write(to: left.appendingPathComponent("AuthKey_KEY.p8"))

            StagedAPIKey.removeAbandoned(in: root, olderThan: 0)

            #expect(stagedDirectories(in: root) == [running.directory.lastPathComponent])
        }

        @Test("A directory just created, another name, and a link are left alone")
        func leftAlone() throws {
            let root = try makeScratch()
            defer { try? FileManager.default.removeItem(at: root) }
            let new = root.appendingPathComponent("\(StagedAPIKey.directoryPrefix)new")
            let other = root.appendingPathComponent("unrelated")
            let target = root.appendingPathComponent("target")
            for directory in [new, other, target] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            }
            let link = root.appendingPathComponent("\(StagedAPIKey.directoryPrefix)link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

            StagedAPIKey.removeAbandoned(in: root)
            #expect(FileManager.default.fileExists(atPath: new.path))

            StagedAPIKey.removeAbandoned(in: root, olderThan: 0)
            #expect(FileManager.default.fileExists(atPath: other.path))
            #expect(FileManager.default.fileExists(atPath: target.path))
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
        }

        /// Runs the installed `altool`, so an Xcode that stops reading the variable fails here. It stops
        /// at the missing key, before it contacts Apple.
        @Test("altool looks for the key in API_PRIVATE_KEYS_DIR")
        func realAltool() async throws {
            let root = try makeScratch()
            defer { try? FileManager.default.removeItem(at: root) }
            let ipa = root.appendingPathComponent("App.ipa")
            try Data("not a real ipa".utf8).write(to: ipa)
            let keys = root.appendingPathComponent("keys-here", isDirectory: true)
            try FileManager.default.createDirectory(at: keys, withIntermediateDirectories: false)
            var environment = ["HOME": root.path, "PATH": "/usr/bin:/bin"]
            // Keeps a machine that selects Xcode this way working.
            environment["DEVELOPER_DIR"] = ProcessInfo.processInfo.environment["DEVELOPER_DIR"]
            let shell = ShellContext(environment: environment, workingDirectory: root.path)

            var said = ""
            do {
                let output = try await Altool(context: shell)
                    .uploadApp(
                        ipaPath: ipa.path, platform: "ios", apiKey: "KEY0000000",
                        apiIssuer: "00000000-0000-0000-0000-000000000000", privateKeysDirectory: keys.path
                    )
                    .run()
                said = output.stdout + output.stderr
            } catch ShellError.exitFailure(_, let output) {
                said = output.stdout + output.stderr
            }

            #expect(said.contains("keys-here"))
        }
    }
}
#endif
