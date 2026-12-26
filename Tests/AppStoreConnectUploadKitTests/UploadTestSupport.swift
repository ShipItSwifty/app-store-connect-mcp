#if os(macOS)
import Foundation
import SwiftyShell

/// Runs every command for real except `xcrun altool`, which it records and answers itself.
struct FakeAltoolExecutor: CommandExecutor {
    let altool: MockExecutor
    private let real = SubprocessExecutor()

    init(altoolExitCode: Int32 = 0) {
        altool = MockExecutor(stdout: "{}", exitCode: altoolExitCode)
    }

    init(altool: MockExecutor) {
        self.altool = altool
    }

    func execute(_ command: Command, in context: ShellContext) async throws -> ShellOutput {
        if command.arguments.first == "altool" { return try await altool.execute(command, in: context) }
        return try await real.execute(command, in: context)
    }

    func execute(_ pipeline: Pipeline, in context: ShellContext) async throws -> ShellOutput {
        try await real.execute(pipeline, in: context)
    }

    func spawn(
        _ command: Command, in context: ShellContext, teardown: TeardownStrategy
    ) async throws -> any SpawnedProcess {
        try await real.spawn(command, in: context, teardown: teardown)
    }
}

/// A real zip laid out like an exported IPA, with an Info.plist per bundle.
struct IPAFixture {
    let directory: URL
    var url: URL { directory.appendingPathComponent("App.ipa") }

    /// - Parameter bundles: Bundle paths under `Payload`, each with its version and build number.
    init(
        _ bundles: [(path: String, version: String, build: String)],
        format: PropertyListSerialization.PropertyListFormat = .binary
    ) async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ascmcp-ipa-\(UUID().uuidString)", isDirectory: true)
        for bundle in bundles {
            let folder = directory.appendingPathComponent("Payload/\(bundle.path)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let plist = ["CFBundleShortVersionString": bundle.version, "CFBundleVersion": bundle.build]
            try PropertyListSerialization.data(fromPropertyList: plist, format: format, options: 0)
                .write(to: folder.appendingPathComponent("Info.plist"))
        }
        // `-D` leaves out directory entries, `-r` keeps the order the bundles were given in.
        let entries = bundles.map { "Payload/\($0.path)/Info.plist" }
        _ = try await Command("zip").args(["-qD", url.path] + entries)
            .run(in: ShellContext(workingDirectory: directory.path))
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// Answers `/v1/apps` and `/v1/builds` the way App Store Connect does for the query it was sent:
/// filters compare with the stored value, and a version is returned only when it was included.
struct FakeStore: Sendable {
    struct Build: Sendable {
        var id: String
        var version: String
        var build: String
        var platform = "IOS"
        var uploaded = Date()
    }

    /// App id and bundle id, in the order they are returned.
    var apps = [(id: "app-1", bundleID: "com.example.app")]
    var builds: [Build] = []

    func answer(_ url: URL) -> UploadMockURLProtocol.Canned {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(items.map { ($0.name, $0.value ?? "") }) { first, _ in first }
        switch url.path {
        case "/v1/apps":
            // The match is loose on purpose: Apple does not document `filter[bundleId]` as exact.
            let wanted = query["filter[bundleId]"] ?? ""
            let found = apps.filter { $0.bundleID.hasPrefix(wanted) }
            return uploadJSON(["data": found.map { ["id": $0.id, "attributes": ["bundleId": $0.bundleID]] }])
        case "/v1/builds":
            guard query["filter[app]"] == "app-1", query["sort"] == "-uploadedDate" else {
                return uploadJSON(["errors": [["detail": "unexpected query \(query)"]]], statusCode: 400)
            }
            let found =
                builds
                .filter { query["filter[version]"] == nil || query["filter[version]"] == $0.build }
                .filter {
                    query["filter[preReleaseVersion.version]"] == nil
                        || query["filter[preReleaseVersion.version]"] == $0.version
                }
                .filter {
                    query["filter[preReleaseVersion.platform]"] == nil
                        || query["filter[preReleaseVersion.platform]"] == $0.platform
                }
                .sorted { $0.uploaded > $1.uploaded }
                .prefix(query["limit"].flatMap(Int.init) ?? 50)
            return uploadJSON(response(Array(found), including: query["include"] == "preReleaseVersion"))
        default:
            return uploadJSON(["errors": [["detail": "unexpected path \(url.path)"]]], statusCode: 404)
        }
    }

    private func response(_ builds: [Build], including versions: Bool) -> [String: Any] {
        var body: [String: Any] = [
            "data": builds.map { build -> [String: Any] in
                var resource: [String: Any] = [
                    "id": build.id,
                    "attributes": [
                        "version": build.build, "uploadedDate": ISO8601DateFormatter().string(from: build.uploaded),
                    ],
                ]
                if versions {
                    resource["relationships"] = [
                        "preReleaseVersion": ["data": ["type": "preReleaseVersions", "id": "train-\(build.id)"]]
                    ]
                }
                return resource
            }
        ]
        if versions {
            body["included"] = builds.map {
                [
                    "type": "preReleaseVersions", "id": "train-\($0.id)",
                    "attributes": ["version": $0.version, "platform": $0.platform],
                ]
            }
        }
        return body
    }
}
#endif
