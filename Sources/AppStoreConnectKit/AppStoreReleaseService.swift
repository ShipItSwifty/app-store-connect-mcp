import Foundation
import Logging

/// Shared App Store release operations built on top of `AppStoreConnectClient`.
///
/// This service coordinates App Store version lookup/creation, metadata localization
/// updates, and review submission workflows so multiple actions can reuse the same logic.
public struct AppStoreReleaseService: Sendable {
    private let client: AppStoreConnectClient
    private let logger = Logger.forType(subsystem: "AppStoreConnectKit", AppStoreReleaseService.self)

    /// Creates an `AppStoreReleaseService` bound to an ASC client.
    public init(client: AppStoreConnectClient) {
        self.client = client
    }

    /// Result of a metadata sync operation.
    public struct MetadataSyncResult: Sendable {
        /// Number of locales whose metadata was processed.
        public let localesProcessed: Int
        /// The App Store Connect app ID.
        public let appID: String
        /// The App Store version ID that was updated, if any.
        public let appStoreVersionID: String?

        /// Creates a `MetadataSyncResult`.
        public init(localesProcessed: Int, appID: String, appStoreVersionID: String?) {
            self.localesProcessed = localesProcessed
            self.appID = appID
            self.appStoreVersionID = appStoreVersionID
        }
    }

    /// Result of submitting an app for App Review.
    public struct ReviewSubmissionResult: Sendable {
        /// The App Store version ID that was submitted.
        public let appStoreVersionID: String
        /// The review submission ID created by ASC.
        public let reviewSubmissionID: String

        /// Creates a `ReviewSubmissionResult`.
        public init(appStoreVersionID: String, reviewSubmissionID: String) {
            self.appStoreVersionID = appStoreVersionID
            self.reviewSubmissionID = reviewSubmissionID
        }
    }

    /// Which build a version is submitted with.
    public enum BuildSelection: Sendable, Hashable {
        /// Attach this build to the version first, replacing any other. It must have finished
        /// processing. The id is that of a `builds` resource, for example an upload's build id.
        case attach(buildID: String)
        /// Submit the build that is attached to the version already, whichever it is.
        case alreadyAttached
    }

    /// Downloads App Store metadata localizations to the local filesystem.
    ///
    /// Reads the editable version and app info when there is one, else the one in review, else the
    /// live one.
    ///
    /// For each locale, creates a subdirectory under `directory` and writes
    /// `name.txt`, `subtitle.txt`, `description.txt`, `keywords.txt`, `release_notes.txt`,
    /// and `promotional_text.txt`.
    ///
    /// - Parameters:
    ///   - bundleID: The app's bundle identifier used to look up the ASC app.
    ///   - directory: Local directory path where locale subdirectories will be written.
    /// - Returns: A `MetadataSyncResult` summarising how many locales were processed.
    /// - Throws: ``ASCError``, or a file system error when a file cannot be written.
    public func pullMetadata(
        bundleID: String,
        directory: String
    ) async throws -> MetadataSyncResult {
        let app = try await client.app(bundleID: bundleID)
        let versions = try await appStoreVersions(appID: app.id)
        let unfinished = versions.filter { !VersionStates.finished.contains($0.lifecycleState ?? "") }
        let appStoreVersion =
            versions.first(inOrderOf: VersionStates.editable)
            ?? unfinished.max { ($0.attributes?.createdDate ?? "") < ($1.attributes?.createdDate ?? "") }
            ?? versions.first(inOrderOf: VersionStates.live)
        let appInfoID = try await resolveReadableAppInfoID(appID: app.id)

        // App info localizations hang off an app info, not the app: Apple documents no
        // `GET /v1/apps/{id}/appInfoLocalizations`.
        let infoLocalizations: ASCListResponse<AppInfoLocalizationResource> = try await client.getAll(
            "/v1/appInfos/\(appInfoID)/appInfoLocalizations",
            limit: AppStoreConnectClient.maxPageSize
        )

        let versionLocalizations: [AppStoreVersionLocalizationResource]
        if let appStoreVersion {
            // `/v1/appStoreVersionLocalizations` has no documented GET; the collection
            // is read through the version.
            let response: ASCListResponse<AppStoreVersionLocalizationResource> = try await client.getAll(
                "/v1/appStoreVersions/\(appStoreVersion.id)/appStoreVersionLocalizations",
                limit: AppStoreConnectClient.maxPageSize
            )
            versionLocalizations = response.data
        } else {
            versionLocalizations = []
        }

        var versionLocalizationsByLocale: [String: AppStoreVersionLocalizationResource] = [:]
        for localization in versionLocalizations {
            if let locale = localization.attributes?.locale {
                versionLocalizationsByLocale[locale] = localization
            }
        }

        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: nil)

        var localeCount = 0
        for infoLocalization in infoLocalizations.data {
            guard let locale = infoLocalization.attributes?.locale else { continue }
            let localeDir = "\(directory)/\(locale)"
            try FileManager.default.createDirectory(atPath: localeDir, withIntermediateDirectories: true, attributes: nil)

            try writeIfPresent(infoLocalization.attributes?.name, to: "\(localeDir)/name.txt")
            try writeIfPresent(infoLocalization.attributes?.subtitle, to: "\(localeDir)/subtitle.txt")

            let versionLocalization = versionLocalizationsByLocale[locale]
            try writeIfPresent(versionLocalization?.attributes?.description, to: "\(localeDir)/description.txt")
            try writeIfPresent(versionLocalization?.attributes?.keywords, to: "\(localeDir)/keywords.txt")
            try writeIfPresent(versionLocalization?.attributes?.whatsNew, to: "\(localeDir)/release_notes.txt")
            try writeIfPresent(versionLocalization?.attributes?.promotionalText, to: "\(localeDir)/promotional_text.txt")
            localeCount += 1
        }

        return MetadataSyncResult(
            localesProcessed: localeCount,
            appID: app.id,
            appStoreVersionID: appStoreVersion?.id
        )
    }

    /// Uploads local metadata files to App Store Connect localizations.
    ///
    /// Reads locale subdirectories from `directory` and upserts `name`, `subtitle`,
    /// `description`, `keywords`, `whatsNew` (release notes), and `promotionalText`
    /// for each locale, in locale order. Every file is read before the first request, so an
    /// unreadable one changes nothing, as does a directory with nothing to push. An absent or empty
    /// file leaves its field untouched.
    ///
    /// The target is the app's editable iOS version: `PREPARE_FOR_SUBMISSION`, `READY_FOR_REVIEW`,
    /// `DEVELOPER_REJECTED`, `REJECTED`, `METADATA_REJECTED` or `INVALID_BINARY`, else one in
    /// `WAITING_FOR_REVIEW`, `WAITING_FOR_EXPORT_COMPLIANCE` or `ACCEPTED`. A new version is created
    /// when there is none and every other version is live or replaced. When promotional text is the
    /// only thing to change and no version is editable, the live version is updated instead.
    ///
    /// - Parameters:
    ///   - bundleID: The app's bundle identifier used to look up the ASC app.
    ///   - directory: Local directory containing locale subdirectories with metadata files.
    ///   - resolveVersionString: Called only when a new App Store version must be created;
    ///     returns the marketing version string (e.g. `"1.4.0"`). An error it throws reaches you
    ///     unchanged, before anything was changed in App Store Connect.
    /// - Returns: A `MetadataSyncResult` summarising how many locales had something to push.
    /// - Throws: ``ASCReleaseError``, `CancellationError`, or what `resolveVersionString` threw.
    public func pushMetadata(
        bundleID: String,
        directory: String,
        resolveVersionString: @Sendable () async throws -> String
    ) async throws -> MetadataSyncResult {
        try await reportingProgress(startingAt: .readMetadata) { progress in
            let locales = try LocalizedMetadata.snapshot(directory: directory)

            progress.phase = .lookUpApp
            let app = try await client.app(bundleID: bundleID)

            progress.phase = .resolveVersion
            let versionID = try await resolveOrCreateVersion(
                appID: app.id,
                usableStates: VersionStates.editable,
                preferLive: locales.allSatisfy(\.changesOnlyPromotionalText),
                progress: &progress,
                resolveVersionString: resolveVersionString
            )

            var appInfoID: String?
            if locales.contains(where: \.hasAppInfoFields) {
                progress.phase = .resolveAppInfo
                appInfoID = try await resolveEditableAppInfoID(appID: app.id)
            }

            for metadata in locales {
                if let appInfoID {
                    progress.phase = .uploadAppInfoLocalization
                    if try await upsertAppInfoLocalization(appInfoID: appInfoID, metadata: metadata) {
                        progress.completed.append("uploaded name/subtitle for \(metadata.locale)")
                    }
                }
                progress.phase = .uploadVersionLocalization
                if try await upsertAppStoreVersionLocalization(appStoreVersionID: versionID, metadata: metadata) {
                    progress.completed.append("uploaded the version localization for \(metadata.locale)")
                }
            }

            return MetadataSyncResult(localesProcessed: locales.count, appID: app.id, appStoreVersionID: versionID)
        }
    }

    /// Submits the app's editable App Store version for App Review.
    ///
    /// The version is the one in `PREPARE_FOR_SUBMISSION`, `READY_FOR_REVIEW`, `DEVELOPER_REJECTED`,
    /// `REJECTED`, `METADATA_REJECTED` or `INVALID_BINARY`. A new one is created when there is none
    /// and every other version is live or replaced.
    ///
    /// Attaches the chosen build, sets the release type (`AFTER_APPROVAL` or `MANUAL`), optionally
    /// creates a phased release schedule, then submits in the three steps App Store Connect asks for: a review
    /// submission for the app, the version as an item of it, and the submission itself. A draft
    /// submission left by an earlier attempt is finished rather than duplicated.
    ///
    /// - Parameters:
    ///   - bundleID: The app's bundle identifier used to look up the ASC app.
    ///   - automaticRelease: If `true`, the version is released automatically after approval. If
    ///     `false`, someone releases it by hand, also when `phasedRelease` is `true`.
    ///   - phasedRelease: If `true`, a phased-release schedule is created. It starts when the version
    ///     is released.
    ///   - build: The build to submit.
    ///   - resolveVersionString: Called only when a new App Store version must be created. An error
    ///     it throws reaches you unchanged, before anything was changed in App Store Connect.
    /// - Returns: A `ReviewSubmissionResult` with the version and submission IDs.
    /// - Throws: ``ASCReleaseError``, `CancellationError`, or what `resolveVersionString` threw.
    ///   An app whose draft submission holds something other than this version fails in
    ///   ``ASCReleasePhase/checkDraftSubmission``, since submitting would send that too.
    public func submitForReview(
        bundleID: String,
        automaticRelease: Bool,
        phasedRelease: Bool,
        build: BuildSelection,
        resolveVersionString: @Sendable () async throws -> String
    ) async throws -> ReviewSubmissionResult {
        try await reportingProgress(startingAt: .lookUpApp) { progress in
            let app = try await client.app(bundleID: bundleID)
            progress.phase = .resolveVersion
            let versionID = try await resolveOrCreateVersion(
                appID: app.id,
                usableStates: VersionStates.submittable,
                preferLive: false,
                progress: &progress,
                resolveVersionString: resolveVersionString
            )
            return try await submit(
                appID: app.id,
                versionID: versionID,
                build: build,
                automaticRelease: automaticRelease,
                phasedRelease: phasedRelease,
                progress: &progress
            )
        }
    }

    /// Submits a known App Store version for App Review, without looking it up again.
    ///
    /// Pass the ``MetadataSyncResult/appStoreVersionID`` of a preceding push to submit exactly the
    /// version that was synced. The version is read first and must be an iOS version of this app in
    /// `PREPARE_FOR_SUBMISSION`, `READY_FOR_REVIEW`, `DEVELOPER_REJECTED`, `REJECTED`,
    /// `METADATA_REJECTED` or `INVALID_BINARY`; nothing is changed otherwise. Then behaves as
    /// ``submitForReview(bundleID:automaticRelease:phasedRelease:build:resolveVersionString:)``.
    ///
    /// - Parameters:
    ///   - bundleID: The app's bundle identifier used to look up the ASC app.
    ///   - appStoreVersionID: The `appStoreVersions` id to submit.
    ///   - automaticRelease: If `true`, the version is released automatically after approval. If
    ///     `false`, someone releases it by hand, also when `phasedRelease` is `true`.
    ///   - phasedRelease: If `true`, a phased-release schedule is created. It starts when the version
    ///     is released.
    ///   - build: The build to submit.
    /// - Returns: A `ReviewSubmissionResult` with the version and submission IDs.
    /// - Throws: ``ASCReleaseError``, or `CancellationError`.
    public func submitForReview(
        bundleID: String,
        appStoreVersionID: String,
        automaticRelease: Bool,
        phasedRelease: Bool,
        build: BuildSelection
    ) async throws -> ReviewSubmissionResult {
        try await reportingProgress(startingAt: .lookUpApp) { progress in
            let app = try await client.app(bundleID: bundleID)
            progress.phase = .resolveVersion
            try await requireSubmittableVersion(id: appStoreVersionID, appID: app.id)
            return try await submit(
                appID: app.id,
                versionID: appStoreVersionID,
                build: build,
                automaticRelease: automaticRelease,
                phasedRelease: phasedRelease,
                progress: &progress
            )
        }
    }

    /// Submits the app's editable App Store version with whatever build is attached to it.
    @available(*, deprecated, message: "Pass build: .attach(buildID:) or build: .alreadyAttached")
    public func submitForReview(
        bundleID: String,
        automaticRelease: Bool,
        phasedRelease: Bool,
        resolveVersionString: @Sendable () async throws -> String
    ) async throws -> ReviewSubmissionResult {
        try await submitForReview(
            bundleID: bundleID,
            automaticRelease: automaticRelease,
            phasedRelease: phasedRelease,
            build: .alreadyAttached,
            resolveVersionString: resolveVersionString
        )
    }

    /// Submits a known App Store version with whatever build is attached to it.
    @available(*, deprecated, message: "Pass build: .attach(buildID:) or build: .alreadyAttached")
    public func submitForReview(
        bundleID: String,
        appStoreVersionID: String,
        automaticRelease: Bool,
        phasedRelease: Bool
    ) async throws -> ReviewSubmissionResult {
        try await submitForReview(
            bundleID: bundleID,
            appStoreVersionID: appStoreVersionID,
            automaticRelease: automaticRelease,
            phasedRelease: phasedRelease,
            build: .alreadyAttached
        )
    }

    private func requireSubmittableVersion(id: String, appID: String) async throws {
        let response: ASCResponse<SubmittedVersionResource> = try await client.get(
            "/v1/appStoreVersions/\(id)",
            query: ["include": "app"]
        )
        let version = response.data
        if let owner = version.relationships?.app?.data?.id, owner != appID {
            throw ASCError.invalidConfiguration(reason: "App Store version '\(id)' belongs to another app.")
        }
        if let platform = version.attributes?.platform, platform != "IOS" {
            throw ASCError.invalidConfiguration(reason: "App Store version '\(id)' is for \(platform), not IOS.")
        }
        let state = version.attributes?.appVersionState ?? version.attributes?.appStoreState
        guard let state, VersionStates.submittable.contains(state) else {
            throw ASCError.invalidConfiguration(
                reason: """
                    App Store version '\(id)' is \(state ?? "in an unknown state") and cannot be submitted. The \
                    states that can be are \(VersionStates.submittable.joined(separator: ", ")).
                    """
            )
        }
    }

    private func submit(
        appID: String,
        versionID: String,
        build: BuildSelection,
        automaticRelease: Bool,
        phasedRelease: Bool,
        progress: inout ReleaseProgress
    ) async throws -> ReviewSubmissionResult {
        progress.phase = .checkDraftSubmission
        let draft = try await draftSubmission(appID: appID, versionID: versionID)

        if case .attach(let buildID) = build {
            progress.phase = .attachBuild
            let _: NoContentResponse = try await client.patch(
                "/v1/appStoreVersions/\(versionID)/relationships/build",
                body: VersionBuildLinkRequest(data: .init(type: "builds", id: buildID))
            )
            progress.completed.append("attached build \(buildID) to version \(versionID)")
        }

        progress.phase = .setReleaseType
        let releaseType = automaticRelease ? "AFTER_APPROVAL" : "MANUAL"
        let _: ASCResponse<AppStoreVersionResource> = try await client.patch(
            "/v1/appStoreVersions/\(versionID)",
            body: AppStoreVersionUpdateRequest(
                data: .init(
                    type: "appStoreVersions",
                    id: versionID,
                    attributes: .init(releaseType: releaseType)
                )
            )
        )
        progress.completed.append("set release type \(releaseType) on version \(versionID)")

        if phasedRelease {
            progress.phase = .createPhasedRelease
            if try await client.phasedRelease(versionID: versionID) == nil {
                let _: ASCResponse<AppStoreVersionPhasedReleaseResource> = try await client.post(
                    "/v1/appStoreVersionPhasedReleases",
                    body: AppStoreVersionPhasedReleaseCreateRequest(
                        data: .init(
                            type: "appStoreVersionPhasedReleases",
                            relationships: .init(
                                appStoreVersion: .init(data: .init(type: "appStoreVersions", id: versionID))
                            )
                        )
                    )
                )
                progress.completed.append("created the phased release")
            }
        }

        let submissionID: String
        if let draft {
            submissionID = draft.id
        } else {
            progress.phase = .createSubmission
            submissionID = try await createSubmission(appID: appID)
            progress.completed.append("created review submission \(submissionID)")
        }

        if draft?.holdsVersion != true {
            progress.phase = .addSubmissionItem
            let _: ASCResponse<CreatedResource> = try await client.post(
                "/v1/reviewSubmissionItems",
                body: ReviewSubmissionItemCreateRequest(
                    data: .init(
                        type: "reviewSubmissionItems",
                        relationships: .init(
                            reviewSubmission: .init(data: .init(type: "reviewSubmissions", id: submissionID)),
                            appStoreVersion: .init(data: .init(type: "appStoreVersions", id: versionID))
                        )
                    )
                )
            )
            progress.completed.append("added version \(versionID) to review submission \(submissionID)")
        }

        progress.phase = .submit
        let _: ASCResponse<ReviewSubmissionResource> = try await client.patch(
            "/v1/reviewSubmissions/\(submissionID)",
            body: ReviewSubmissionUpdateRequest(
                data: .init(type: "reviewSubmissions", id: submissionID, attributes: .init(submitted: true))
            )
        )

        logger.info("Submitted review submission '\(submissionID)' for version '\(versionID)'")
        return ReviewSubmissionResult(appStoreVersionID: versionID, reviewSubmissionID: submissionID)
    }

    /// The app's not-yet-submitted iOS review submission, if it has one. App Store Connect allows
    /// one at a time.
    private func draftSubmission(appID: String, versionID: String) async throws -> (id: String, holdsVersion: Bool)? {
        let submissions: ASCListResponse<ReviewSubmissionResource> = try await client.get(
            "/v1/reviewSubmissions",
            query: ["filter[app]": appID, "filter[platform]": "IOS", "filter[state]": "READY_FOR_REVIEW"]
        )
        guard let draft = submissions.data.first else { return nil }

        let items: ASCListResponse<DraftItemResource> = try await client.get(
            "/v1/reviewSubmissions/\(draft.id)/items",
            query: ["include": "appStoreVersion", "limit": "50"]
        )
        let present = items.data.filter { $0.attributes?.state != "REMOVED" }
        guard present.allSatisfy({ $0.relationships?.appStoreVersion?.data?.id == versionID }) else {
            throw ASCError.invalidConfiguration(
                reason: """
                    The app already has a draft review submission with other items in it. Submit or remove \
                    that draft in App Store Connect, then try again.
                    """
            )
        }
        return (draft.id, !present.isEmpty)
    }

    private func createSubmission(appID: String) async throws -> String {
        let created: ASCResponse<ReviewSubmissionResource> = try await client.post(
            "/v1/reviewSubmissions",
            body: ReviewSubmissionCreateRequest(
                data: .init(
                    type: "reviewSubmissions",
                    attributes: .init(platform: "IOS"),
                    relationships: .init(app: .init(data: .init(type: "apps", id: appID)))
                )
            )
        )
        return created.data.id
    }

    /// Updates one locale's "What's New" text on the app's editable App Store version.
    ///
    /// ``pushMetadata(bundleID:directory:resolveVersionString:)`` syncs every field of
    /// every locale from a directory of files, which is the wrong shape for changing a
    /// single string — an agent asked to fix a typo in the release notes has no
    /// directory to sync from.
    ///
    /// - Parameters:
    ///   - bundleID: The app's bundle identifier.
    ///   - locale: The locale to update, e.g. `en-US`.
    ///   - whatsNew: The release-notes text.
    /// - Returns: The App Store version that was updated.
    /// - Throws: ``ASCError/invalidConfiguration(reason:)`` when the app has no editable
    ///   version (see ``pushMetadata(bundleID:directory:resolveVersionString:)`` for the states).
    @discardableResult
    public func updateWhatsNew(bundleID: String, locale: String, whatsNew: String) async throws -> String {
        let app = try await client.app(bundleID: bundleID)
        let version = try await versionToUpdate(appID: app.id, bundleID: bundleID, allowingLive: false)
        _ = try await upsertAppStoreVersionLocalization(
            appStoreVersionID: version.id,
            metadata: LocalizedMetadata(
                locale: locale,
                name: nil,
                subtitle: nil,
                description: nil,
                keywords: nil,
                whatsNew: whatsNew,
                promotionalText: nil
            )
        )
        logger.info("Updated what's new for '\(locale)' on version '\(version.id)'")
        return version.id
    }

    /// Updates description, keywords, and/or promotional text for one locale on the
    /// app's editable App Store version. Pass only the fields to change — the rest are
    /// left untouched. Promotional text alone goes to the live version when none is editable.
    @discardableResult
    public func updateVersionLocalization(
        bundleID: String,
        locale: String,
        description: String? = nil,
        keywords: String? = nil,
        promotionalText: String? = nil
    ) async throws -> String {
        guard description != nil || keywords != nil || promotionalText != nil else {
            throw ASCError.invalidConfiguration(
                reason: "Pass at least one of description, keywords, or promotionalText."
            )
        }
        let app = try await client.app(bundleID: bundleID)
        let version = try await versionToUpdate(appID: app.id, bundleID: bundleID, allowingLive: description == nil && keywords == nil)
        _ = try await upsertAppStoreVersionLocalization(
            appStoreVersionID: version.id,
            metadata: LocalizedMetadata(
                locale: locale,
                name: nil,
                subtitle: nil,
                description: description,
                keywords: keywords,
                whatsNew: nil,
                promotionalText: promotionalText
            )
        )
        logger.info("Updated version localization for '\(locale)' on version '\(version.id)'")
        return version.id
    }

    /// Updates the app name and/or subtitle for one locale at the app-info level.
    @discardableResult
    public func updateAppInfoLocalization(
        bundleID: String,
        locale: String,
        name: String? = nil,
        subtitle: String? = nil
    ) async throws -> String {
        guard name != nil || subtitle != nil else {
            throw ASCError.invalidConfiguration(reason: "Pass at least one of name or subtitle.")
        }
        let app = try await client.app(bundleID: bundleID)
        let appInfoID = try await resolveEditableAppInfoID(appID: app.id)
        _ = try await upsertAppInfoLocalization(
            appInfoID: appInfoID,
            metadata: LocalizedMetadata(
                locale: locale,
                name: name,
                subtitle: subtitle,
                description: nil,
                keywords: nil,
                whatsNew: nil,
                promotionalText: nil
            )
        )
        logger.info("Updated app info localization for '\(locale)' on app '\(app.id)'")
        return appInfoID
    }

    private func appStoreVersions(appID: String) async throws -> [AppStoreVersionResource] {
        let response: ASCListResponse<AppStoreVersionResource> = try await client.getAll(
            "/v1/apps/\(appID)/appStoreVersions",
            query: ["filter[platform]": "IOS"],
            limit: .max
        )
        return response.data
    }

    private func appInfos(appID: String) async throws -> [AppInfoResource] {
        let response: ASCListResponse<AppInfoResource> = try await client.getAll(
            "/v1/apps/\(appID)/appInfos",
            limit: AppStoreConnectClient.maxPageSize
        )
        return response.data.sorted { $0.id < $1.id }
    }

    private func resolveEditableAppInfoID(appID: String) async throws -> String {
        let infos = try await appInfos(appID: appID)
        for state in AppInfoStates.editable {
            if let info = infos.first(where: { $0.lifecycleState == state }) { return info.id }
        }
        let found = infos.map { $0.lifecycleState ?? "unknown" }.joined(separator: ", ")
        throw ASCError.invalidConfiguration(
            reason: "App '\(appID)' has no editable app info (states found: \(found.isEmpty ? "none" : found))."
        )
    }

    private func resolveReadableAppInfoID(appID: String) async throws -> String {
        let infos = try await appInfos(appID: appID)
        let editable = AppInfoStates.editable.lazy.compactMap { state in
            infos.first { $0.lifecycleState == state }
        }.first
        let unfinished = infos.first { !AppInfoStates.finished.contains($0.lifecycleState ?? "") }
        guard let info = editable ?? unfinished ?? infos.first else {
            throw ASCError.invalidConfiguration(reason: "App '\(appID)' has no app info in App Store Connect.")
        }
        return info.id
    }

    private func versionToUpdate(
        appID: String,
        bundleID: String,
        allowingLive: Bool
    ) async throws -> AppStoreVersionResource {
        let versions = try await appStoreVersions(appID: appID)
        let live = allowingLive ? versions.first(inOrderOf: VersionStates.live) : nil
        guard let version = versions.first(inOrderOf: VersionStates.editable) ?? live else {
            let found = versions.isEmpty ? "it has none" : versions.stateSummary
            throw ASCError.invalidConfiguration(
                reason: "App '\(bundleID)' has no editable App Store version to update: \(found)."
            )
        }
        return version
    }

    /// The id of the version in one of `usableStates`, creating a version when there is none and
    /// nothing unfinished stands in the way.
    private func resolveOrCreateVersion(
        appID: String,
        usableStates: [String],
        preferLive: Bool,
        progress: inout ReleaseProgress,
        resolveVersionString: @Sendable () async throws -> String
    ) async throws -> String {
        let versions = try await appStoreVersions(appID: appID)
        if let usable = versions.first(inOrderOf: usableStates) { return usable.id }
        if preferLive, let live = versions.first(inOrderOf: VersionStates.live) { return live.id }

        let blocking = versions.filter { !VersionStates.finished.contains($0.lifecycleState ?? "") }
        guard blocking.isEmpty else {
            throw ASCError.invalidConfiguration(
                reason: """
                    No App Store version can be used and a new one cannot be created yet: \(blocking.stateSummary). \
                    The states that can be used are \(usableStates.joined(separator: ", ")).
                    """
            )
        }

        let versionString: String
        do {
            versionString = try await resolveVersionString()
        } catch {
            throw CallerError(underlying: error)
        }
        let created: ASCResponse<AppStoreVersionResource> = try await client.post(
            "/v1/appStoreVersions",
            body: AppStoreVersionCreateRequest(
                data: .init(
                    type: "appStoreVersions",
                    attributes: .init(platform: "IOS", versionString: versionString),
                    relationships: .init(app: .init(data: .init(type: "apps", id: appID)))
                )
            )
        )
        progress.completed.append("created App Store version \(versionString) (\(created.data.id))")
        return created.data.id
    }

    /// Returns `false` when `metadata` has nothing for the app info.
    private func upsertAppInfoLocalization(appInfoID: String, metadata: LocalizedMetadata) async throws -> Bool {
        guard metadata.hasAppInfoFields else { return false }

        let existing: ASCListResponse<AppInfoLocalizationResource> = try await client.get(
            "/v1/appInfos/\(appInfoID)/appInfoLocalizations",
            query: ["filter[locale]": metadata.locale]
        )

        if let localization = existing.data.first {
            let _: ASCResponse<AppInfoLocalizationResource> = try await client.patch(
                "/v1/appInfoLocalizations/\(localization.id)",
                body: AppInfoLocalizationUpdateRequest(
                    data: .init(
                        type: "appInfoLocalizations",
                        id: localization.id,
                        attributes: .init(name: metadata.name, subtitle: metadata.subtitle)
                    )
                )
            )
        } else {
            let _: ASCResponse<AppInfoLocalizationResource> = try await client.post(
                "/v1/appInfoLocalizations",
                body: AppInfoLocalizationCreateRequest(
                    data: .init(
                        type: "appInfoLocalizations",
                        attributes: .init(
                            locale: metadata.locale,
                            name: metadata.name,
                            subtitle: metadata.subtitle
                        ),
                        relationships: .init(
                            appInfo: .init(data: .init(type: "appInfos", id: appInfoID))
                        )
                    )
                )
            )
        }
        return true
    }

    /// Returns `false` when `metadata` has nothing for the version.
    private func upsertAppStoreVersionLocalization(
        appStoreVersionID: String,
        metadata: LocalizedMetadata
    ) async throws -> Bool {
        guard metadata.hasVersionFields else { return false }

        let existing: ASCListResponse<AppStoreVersionLocalizationResource> = try await client.get(
            "/v1/appStoreVersions/\(appStoreVersionID)/appStoreVersionLocalizations",
            query: ["filter[locale]": metadata.locale]
        )

        if let localization = existing.data.first {
            let _: ASCResponse<AppStoreVersionLocalizationResource> = try await client.patch(
                "/v1/appStoreVersionLocalizations/\(localization.id)",
                body: AppStoreVersionLocalizationUpdateRequest(
                    data: .init(
                        type: "appStoreVersionLocalizations",
                        id: localization.id,
                        attributes: .init(
                            description: metadata.description,
                            keywords: metadata.keywords,
                            whatsNew: metadata.whatsNew,
                            promotionalText: metadata.promotionalText
                        )
                    )
                )
            )
        } else {
            let _: ASCResponse<AppStoreVersionLocalizationResource> = try await client.post(
                "/v1/appStoreVersionLocalizations",
                body: AppStoreVersionLocalizationCreateRequest(
                    data: .init(
                        type: "appStoreVersionLocalizations",
                        attributes: .init(
                            locale: metadata.locale,
                            description: metadata.description,
                            keywords: metadata.keywords,
                            whatsNew: metadata.whatsNew,
                            promotionalText: metadata.promotionalText
                        ),
                        relationships: .init(
                            appStoreVersion: .init(data: .init(type: "appStoreVersions", id: appStoreVersionID))
                        )
                    )
                )
            )
        }
        return true
    }

    private func writeIfPresent(_ value: String?, to path: String) throws {
        guard let value, !value.isEmpty else { return }
        try value.write(toFile: path, atomically: true, encoding: .utf8)
    }
}

private struct AppInfoLocalizationResource: Codable, Sendable {
    let id: String
    let attributes: Attributes?

    struct Attributes: Codable, Sendable {
        let locale: String?
        let name: String?
        let subtitle: String?
    }
}

private struct SubmittedVersionResource: Codable, Sendable {
    let id: String
    let attributes: AppStoreVersionResource.Attributes?
    let relationships: Relationships?

    struct Relationships: Codable, Sendable {
        let app: ToOne?
    }

    struct ToOne: Codable, Sendable {
        let data: Identifier?
    }

    struct Identifier: Codable, Sendable {
        let id: String
    }
}

private struct AppInfoResource: Codable, Sendable {
    let id: String
    let attributes: Attributes?

    struct Attributes: Codable, Sendable {
        let state: String?
        let appStoreState: String?
    }

    var lifecycleState: String? {
        attributes?.state ?? attributes?.appStoreState
    }
}

private struct AppInfoLocalizationCreateRequest: Encodable, Sendable {
    let data: DataBody

    struct DataBody: Encodable, Sendable {
        let type: String
        let attributes: Attributes
        let relationships: Relationships

        struct Attributes: Encodable, Sendable {
            let locale: String
            let name: String?
            let subtitle: String?
        }

        struct Relationships: Encodable, Sendable {
            let appInfo: AppInfoRelationship
        }
    }
}

private struct AppInfoLocalizationUpdateRequest: Encodable, Sendable {
    let data: DataBody

    struct DataBody: Encodable, Sendable {
        let type: String
        let id: String
        let attributes: Attributes

        struct Attributes: Encodable, Sendable {
            let name: String?
            let subtitle: String?
        }
    }
}

private struct AppInfoRelationship: Encodable, Sendable {
    let data: ResourceIdentifier
}

private struct AppStoreVersionCreateRequest: Encodable, Sendable {
    let data: DataBody

    struct DataBody: Encodable, Sendable {
        let type: String
        let attributes: Attributes
        let relationships: Relationships

        struct Attributes: Encodable, Sendable {
            let platform: String
            let versionString: String
        }

        struct Relationships: Encodable, Sendable {
            let app: AppRelationship
        }
    }
}

private struct AppRelationship: Encodable, Sendable {
    let data: ResourceIdentifier
}

private struct ResourceIdentifier: Codable, Sendable {
    let type: String
    let id: String
}

private struct AppStoreVersionUpdateRequest: Encodable, Sendable {
    let data: DataBody

    struct DataBody: Encodable, Sendable {
        let type: String
        let id: String
        let attributes: Attributes

        struct Attributes: Encodable, Sendable {
            let releaseType: String
        }
    }
}

private struct AppStoreVersionLocalizationResource: Codable, Sendable {
    let id: String
    let attributes: Attributes?

    struct Attributes: Codable, Sendable {
        let locale: String?
        let description: String?
        let keywords: String?
        let whatsNew: String?
        let promotionalText: String?
    }
}

private struct AppStoreVersionLocalizationCreateRequest: Encodable, Sendable {
    let data: DataBody

    struct DataBody: Encodable, Sendable {
        let type: String
        let attributes: Attributes
        let relationships: Relationships

        struct Attributes: Encodable, Sendable {
            let locale: String
            let description: String?
            let keywords: String?
            let whatsNew: String?
            let promotionalText: String?
        }

        struct Relationships: Encodable, Sendable {
            let appStoreVersion: AppStoreVersionRelationship
        }
    }
}

private struct AppStoreVersionLocalizationUpdateRequest: Encodable, Sendable {
    let data: DataBody

    struct DataBody: Encodable, Sendable {
        let type: String
        let id: String
        let attributes: Attributes

        struct Attributes: Encodable, Sendable {
            let description: String?
            let keywords: String?
            let whatsNew: String?
            let promotionalText: String?
        }
    }
}

private struct AppStoreVersionRelationship: Encodable, Sendable {
    let data: ResourceIdentifier
}

private struct ReviewSubmissionCreateRequest: Encodable, Sendable {
    let data: DataBody

    struct DataBody: Encodable, Sendable {
        let type: String
        let attributes: Attributes
        let relationships: Relationships

        struct Attributes: Encodable, Sendable {
            let platform: String
        }

        struct Relationships: Encodable, Sendable {
            let app: AppRelationship
        }
    }
}

private struct ReviewSubmissionItemCreateRequest: Encodable, Sendable {
    let data: DataBody

    struct DataBody: Encodable, Sendable {
        let type: String
        let relationships: Relationships

        struct Relationships: Encodable, Sendable {
            let reviewSubmission: ReviewSubmissionRelationship
            let appStoreVersion: AppStoreVersionRelationship
        }
    }
}

private struct ReviewSubmissionRelationship: Encodable, Sendable {
    let data: ResourceIdentifier
}

private struct ReviewSubmissionUpdateRequest: Encodable, Sendable {
    let data: DataBody

    struct DataBody: Encodable, Sendable {
        let type: String
        let id: String
        let attributes: Attributes

        struct Attributes: Encodable, Sendable {
            let submitted: Bool
        }
    }
}

private struct CreatedResource: Codable, Sendable {
    let id: String
}

private struct DraftItemResource: Codable, Sendable {
    let id: String
    let attributes: Attributes?
    let relationships: Relationships?

    struct Attributes: Codable, Sendable {
        let state: String?
    }

    struct Relationships: Codable, Sendable {
        let appStoreVersion: Version?

        struct Version: Codable, Sendable {
            let data: ResourceIdentifier?
        }
    }
}

private struct AppStoreVersionPhasedReleaseResource: Codable, Sendable {
    let id: String
}

private struct AppStoreVersionPhasedReleaseCreateRequest: Encodable, Sendable {
    let data: DataBody

    struct DataBody: Encodable, Sendable {
        let type: String
        let relationships: Relationships

        struct Relationships: Encodable, Sendable {
            let appStoreVersion: AppStoreVersionRelationship
        }
    }
}

private struct VersionBuildLinkRequest: Encodable, Sendable {
    struct Linkage: Encodable, Sendable {
        let type: String
        let id: String
    }

    let data: Linkage
}
