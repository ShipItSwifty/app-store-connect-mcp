#if os(macOS)
import AppStoreConnectKit
import Foundation
import Logging
import SwiftyShell

/// Coordinates uploading an IPA to App Store Connect / TestFlight.
///
/// Uses `xcrun altool --upload-app` (the standard Apple CLI tool) to upload the
/// binary, then resolves the resulting build id from the ASC REST API. The
/// `/v1/builds` REST endpoint does not support `CREATE`; all actual IPA uploads
/// must go through altool / Transporter.
///
/// **Key file placement:** `altool --apiKey` looks for the p8 key at
/// `~/.appstoreconnect/private_keys/AuthKey_<KEY_ID>.p8`. If the key isn't
/// already there, this service writes it for the duration of the upload and
/// removes it on completion.
///
/// This type is macOS-only because it shells out to `xcrun altool`.
public struct IPAUploadService: Sendable {
    private let client: AppStoreConnectClient
    private let pollMaxAttempts: Int
    private let pollDelaySeconds: UInt64
    private let logger = Logger(label: "AppStoreConnectUploadKit.IPAUploadService")

    /// Creates an `IPAUploadService` bound to an ASC client.
    ///
    /// - Parameters:
    ///   - client: The ASC client used for app and build lookups.
    ///   - pollMaxAttempts: Maximum number of times to poll ASC for the build after upload. Default: 10.
    ///   - pollDelaySeconds: Seconds between poll attempts. Default: 15.
    public init(
        client: AppStoreConnectClient,
        pollMaxAttempts: Int = 10,
        pollDelaySeconds: UInt64 = 15
    ) {
        self.client = client
        self.pollMaxAttempts = pollMaxAttempts
        self.pollDelaySeconds = pollDelaySeconds
    }

    /// Result of a completed IPA upload.
    public struct Result: Codable, Sendable {
        /// The App Store Connect app id the IPA was uploaded to, if resolved.
        public let appID: String?
        /// The build id assigned by App Store Connect, if resolved.
        public let buildID: String?
        /// The original IPA file name.
        public let fileName: String

        /// Creates an `IPAUploadService.Result`.
        public init(appID: String? = nil, buildID: String? = nil, fileName: String) {
            self.appID = appID
            self.buildID = buildID
            self.fileName = fileName
        }
    }

    /// Uploads an IPA file for the given bundle identifier.
    ///
    /// With `resolveBuildID`, the app is looked up and the IPA's version and build number are read
    /// first, so nothing is uploaded when either fails. Once `altool` has succeeded, a failure is an
    /// `ASCUploadedBuildError`: the build is uploaded and must not be uploaded again. Cancelling
    /// while waiting for the build still throws a cancellation error, and leaves the build uploaded.
    ///
    /// - Parameters:
    ///   - ipaURL: Local path to the IPA file.
    ///   - bundleID: App bundle identifier used to resolve the ASC app.
    ///   - credentials: App Store Connect API credentials for `altool`.
    ///   - shell: Shell context used to run `unzip`, `plutil`, and `xcrun altool`.
    ///   - resolveBuildID: Whether to resolve the uploaded build id from ASC after `altool` succeeds.
    /// - Returns: The uploaded build metadata.
    /// - Throws: `ASCUploadedBuildError` when the upload succeeded and the build could not be found
    ///   afterwards. Any other error, cancellation aside, was thrown before the upload completed.
    public func uploadIPA(
        at ipaURL: URL,
        bundleID: String,
        credentials: ASCCredentials,
        shell: ShellContext,
        resolveBuildID: Bool = true
    ) async throws -> Result {
        guard FileManager.default.fileExists(atPath: ipaURL.path) else {
            throw ASCError.uploadFailed(
                asset: ipaURL.lastPathComponent,
                reason: "IPA file not found at: \(ipaURL.path)"
            )
        }

        let keyID = credentials.keyID
        let issuerID = credentials.issuerID
        let keyData = credentials.privateKeyData

        logger.info("Uploading IPA '\(ipaURL.lastPathComponent)' for bundle ID '\(bundleID)'")

        // Everything that can fail without the upload is done before it.
        let target = resolveBuildID ? try await uploadTarget(ipaURL: ipaURL, bundleID: bundleID, shell: shell) : nil

        // altool looks for the p8 key at ~/.appstoreconnect/private_keys/AuthKey_<KEY_ID>.p8.
        // Stage it there if it isn't already present. The key grants full ASC API
        // access for the team, so restrict it to the owning user (0700 dir, 0600 file).
        let keyDir = shell.homeDirectory
            .appendingPathComponent(".appstoreconnect/private_keys", isDirectory: true)
        try FileManager.default.createDirectory(
            at: keyDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let standardKeyPath = keyDir.appendingPathComponent("AuthKey_\(keyID).p8")
        let wroteKey = !FileManager.default.fileExists(atPath: standardKeyPath.path)
        if wroteKey {
            logger.debug("Writing p8 key to standard altool location: \(standardKeyPath.path)")
            try keyData.write(to: standardKeyPath, options: [.atomic])
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: standardKeyPath.path
            )
        }
        defer {
            if wroteKey {
                logger.debug("Removing staged p8 key from altool location")
                try? FileManager.default.removeItem(at: standardKeyPath)
            }
        }

        // Anything App Store Connect received before this moment is an earlier upload.
        let uploadStarted = Date()
        logger.info("Running xcrun altool --upload-app")
        do {
            _ = try await Altool(context: shell)
                .uploadApp(ipaPath: ipaURL.path, platform: "ios", apiKey: keyID, apiIssuer: issuerID)
                .run()
        } catch ShellError.exitFailure(_, let shellOutput) {
            let detail = shellOutput.stderr.isEmpty ? shellOutput.stdout : shellOutput.stderr
            throw ASCError.uploadFailed(
                asset: ipaURL.lastPathComponent,
                reason: "altool upload failed (exit \(shellOutput.exitCode)): \(detail)"
            )
        }

        guard let target else {
            logger.info("altool upload completed; skipping App Store Connect build lookup")
            return Result(fileName: ipaURL.lastPathComponent)
        }

        logger.info("altool upload completed, looking for build \(target.label) (app: \(target.appID))")
        let buildID = try await pollForBuild(target, uploadedAfter: uploadStarted.addingTimeInterval(-Self.clockTolerance))

        logger.info("Completed IPA upload for build '\(buildID)'")
        return Result(appID: target.appID, buildID: buildID, fileName: ipaURL.lastPathComponent)
    }

    // MARK: - Private Helpers

    /// How far App Store Connect's clock may trail this machine's when judging whether a build is from this upload.
    private static let clockTolerance: TimeInterval = 300

    /// The build an upload produces.
    private struct UploadTarget: Sendable {
        let appID: String
        let version: String
        let buildNumber: String

        var label: String { "\(version) (\(buildNumber))" }
    }

    private func uploadTarget(ipaURL: URL, bundleID: String, shell: ShellContext) async throws -> UploadTarget {
        UploadTarget(
            appID: try await client.appID(bundleID: bundleID),
            version: try await extractInfoValue("CFBundleShortVersionString", from: ipaURL, shell: shell),
            buildNumber: try await extractInfoValue("CFBundleVersion", from: ipaURL, shell: shell)
        )
    }

    /// Extracts a string from the `Info.plist` of an IPA's main bundle by piping
    /// `unzip -p` into `plutil` through SwiftyShell without shell parsing.
    ///
    /// `unzip`'s `*` also matches `/`, so the first pattern alone would include the plists of nested
    /// watch apps and App Clips. The excluded pattern is every `Info.plist` further down.
    private func extractInfoValue(_ key: String, from ipaURL: URL, shell: ShellContext) async throws -> String {
        logger.debug("Extracting \(key) from IPA")
        do {
            let output = try await Command("unzip")
                .args(["-p", ipaURL.path, "Payload/*.app/Info.plist", "-x", "Payload/*/*/Info.plist"])
                .pipe(
                    to: Command("plutil")
                        .args(["-extract", key, "raw", "-o", "-", "-"])
                )
                .run(in: shell)
            let value = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else {
                throw ASCError.uploadFailed(
                    asset: ipaURL.lastPathComponent,
                    reason: "\(key) is empty in IPA Info.plist"
                )
            }
            return value
        } catch ShellError.exitFailure(_, let shellOutput) {
            logger.error("Failed to extract \(key) from IPA")
            throw ASCError.uploadFailed(
                asset: ipaURL.lastPathComponent,
                reason: "Could not extract \(key) from IPA (exit \(shellOutput.exitCode)): \(shellOutput.stderr)"
            )
        }
    }

    /// Polls the ASC API until the build from this upload appears, then returns its id.
    ///
    /// A build number can repeat across versions, and the new build takes a while to be listed, so
    /// a match needs the version, the build number, the platform and an upload time from this run.
    /// The numbers are compared here rather than by the query's filters, because App Store Connect
    /// can list a build under another spelling of them (see ``VersionNumber``).
    private func pollForBuild(_ target: UploadTarget, uploadedAfter: Date) async throws -> String {
        let maxAttempts = max(1, pollMaxAttempts)
        var lastFailure: (any Error)?
        for attempt in 1...maxAttempts {
            logger.debug("Checking for build \(target.label) (attempt \(attempt)/\(maxAttempts))")
            do {
                let builds: UploadedBuilds = try await client.get(
                    "/v1/builds",
                    query: [
                        "filter[app]": target.appID,
                        "filter[preReleaseVersion.platform]": "IOS",
                        "include": "preReleaseVersion",
                        "sort": "-uploadedDate",
                        "limit": "200",
                    ]
                )
                lastFailure = nil
                if let id = builds.id(version: target.version, buildNumber: target.buildNumber, uploadedAfter: uploadedAfter) {
                    logger.info("Found build '\(id)' for \(target.label)")
                    return id
                }
            } catch let error as CancellationError {
                logger.warning("Cancelled after build \(target.label) was uploaded")
                throw error
            } catch let error as URLError where error.code == .cancelled {
                logger.warning("Cancelled after build \(target.label) was uploaded")
                throw error
            } catch {
                logger.error("Looking for uploaded build \(target.label) failed: \(error.localizedDescription)")
                lastFailure = error
                if !Self.isTransient(error) { break }
            }

            if attempt < maxAttempts {
                logger.debug("Build not yet visible in ASC, waiting \(pollDelaySeconds)s…")
                try await Task.sleep(nanoseconds: pollDelaySeconds * 1_000_000_000)
            }
        }

        throw ASCUploadedBuildError(
            appID: target.appID,
            version: target.version,
            buildNumber: target.buildNumber,
            underlying: lastFailure
        )
    }

    /// Whether a later poll can succeed where this one failed.
    private static func isTransient(_ error: any Error) -> Bool {
        switch error {
        case is URLError: true
        case ASCError.apiError(let status, _): status == 429 || (500...599).contains(status)
        default: false
        }
    }
}

/// A page of builds with the version each belongs to.
private struct UploadedBuilds: Codable, Sendable {
    let data: [Build]
    let included: [Version]?

    struct Build: Codable, Sendable {
        let id: String
        let attributes: ASCBuild.Attributes?
        let relationships: Relationships?
    }

    struct Relationships: Codable, Sendable {
        let preReleaseVersion: ToOne?
    }

    struct ToOne: Codable, Sendable {
        let data: Identifier?
    }

    struct Identifier: Codable, Sendable {
        let id: String
    }

    struct Version: Codable, Sendable {
        let id: String
        let attributes: Attributes?

        struct Attributes: Codable, Sendable {
            let version: String?
        }
    }

    /// The build with these numbers uploaded since `uploadedAfter`.
    func id(version: String, buildNumber: String, uploadedAfter: Date) -> String? {
        data.first { build in
            guard let uploaded = Self.date(build.attributes?.uploadedDate), uploaded >= uploadedAfter,
                let listedNumber = build.attributes?.version,
                let versionID = build.relationships?.preReleaseVersion?.data?.id,
                let listedVersion = included?.first(where: { $0.id == versionID })?.attributes?.version
            else { return false }
            return VersionNumber(listedNumber) == VersionNumber(buildNumber)
                && VersionNumber(listedVersion) == VersionNumber(version)
        }?.id
    }

    private static func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }
}

extension ShellContext {
    fileprivate var homeDirectory: URL {
        if let home = environment["HOME"], !home.isEmpty {
            return URL(fileURLWithPath: home, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }
}
#endif
