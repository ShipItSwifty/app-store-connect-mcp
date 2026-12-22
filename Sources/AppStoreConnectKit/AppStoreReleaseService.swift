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

    /// Downloads App Store metadata localizations to the local filesystem.
    ///
    /// For each locale, creates a subdirectory under `directory` and writes
    /// `name.txt`, `subtitle.txt`, `description.txt`, `keywords.txt`, `release_notes.txt`,
    /// and `promotional_text.txt`.
    ///
    /// - Parameters:
    ///   - bundleID: The app's bundle identifier used to look up the ASC app.
    ///   - directory: Local directory path where locale subdirectories will be written.
    /// - Returns: A `MetadataSyncResult` summarising how many locales were processed.
    /// - Throws: `ASCError.apiError` if the app or API calls fail.
    public func pullMetadata(
        bundleID: String,
        directory: String
    ) async throws -> MetadataSyncResult {
        let app = try await client.app(bundleID: bundleID)
        let appStoreVersion = try await resolveLatestAppStoreVersion(appID: app.id)
        let appInfoID = try await resolveAppInfoID(appID: app.id)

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
    /// for each locale.
    ///
    /// - Parameters:
    ///   - bundleID: The app's bundle identifier used to look up the ASC app.
    ///   - directory: Local directory containing locale subdirectories with metadata files.
    ///   - resolveVersionString: Called only when a new App Store version must be created;
    ///     returns the marketing version string (e.g. `"1.4.0"`).
    /// - Returns: A `MetadataSyncResult` summarising how many locales were processed.
    /// - Throws: `ASCError.apiError` if the app or API calls fail.
    public func pushMetadata(
        bundleID: String,
        directory: String,
        resolveVersionString: @Sendable () async throws -> String
    ) async throws -> MetadataSyncResult {
        let app = try await client.app(bundleID: bundleID)
        let appStoreVersion = try await resolveOrCreateAppStoreVersion(
            appID: app.id,
            resolveVersionString: resolveVersionString
        )
        let appInfoID = try await resolveAppInfoID(appID: app.id)
        let localeDirs = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        var localeCount = 0

        for locale in localeDirs {
            let localeDir = "\(directory)/\(locale)"
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: localeDir, isDirectory: &isDirectory), isDirectory.boolValue else {
                continue
            }

            let metadata = LocalizedMetadata(
                locale: locale,
                name: try? readTrimmedText(at: "\(localeDir)/name.txt"),
                subtitle: try? readTrimmedText(at: "\(localeDir)/subtitle.txt"),
                description: try? readTrimmedText(at: "\(localeDir)/description.txt"),
                keywords: try? readTrimmedText(at: "\(localeDir)/keywords.txt"),
                whatsNew: try? readTrimmedText(at: "\(localeDir)/release_notes.txt"),
                promotionalText: try? readTrimmedText(at: "\(localeDir)/promotional_text.txt")
            )

            try await upsertAppInfoLocalization(appInfoID: appInfoID, metadata: metadata)
            try await upsertAppStoreVersionLocalization(appStoreVersionID: appStoreVersion.id, metadata: metadata)
            localeCount += 1
        }

        return MetadataSyncResult(
            localesProcessed: localeCount,
            appID: app.id,
            appStoreVersionID: appStoreVersion.id
        )
    }

    /// Submits the current App Store version for App Review.
    ///
    /// Sets the release type (`AFTER_APPROVAL` or `MANUAL`), optionally creates a phased
    /// release schedule, then submits in the three steps App Store Connect asks for: a review
    /// submission for the app, the version as an item of it, and the submission itself. A draft
    /// submission left by an earlier attempt is finished rather than duplicated.
    ///
    /// - Parameters:
    ///   - bundleID: The app's bundle identifier used to look up the ASC app.
    ///   - automaticRelease: If `true`, the build is released automatically after approval.
    ///   - phasedRelease: If `true`, a phased-release schedule is created.
    ///   - resolveVersionString: Called only when a new App Store version must be created.
    /// - Returns: A `ReviewSubmissionResult` with the version and submission IDs.
    /// - Throws: `ASCError.apiError` if the app or API calls fail, or
    ///   ``ASCError/invalidConfiguration(reason:)`` before anything is changed when the app's draft
    ///   submission holds something other than this version, which submitting would send too.
    public func submitForReview(
        bundleID: String,
        automaticRelease: Bool,
        phasedRelease: Bool,
        resolveVersionString: @Sendable () async throws -> String
    ) async throws -> ReviewSubmissionResult {
        let app = try await client.app(bundleID: bundleID)
        let appStoreVersion = try await resolveOrCreateAppStoreVersion(
            appID: app.id,
            resolveVersionString: resolveVersionString
        )

        let draft = try await draftSubmission(appID: app.id, versionID: appStoreVersion.id)

        let releaseType = automaticRelease || phasedRelease ? "AFTER_APPROVAL" : "MANUAL"
        let _: ASCResponse<AppStoreVersionResource> = try await client.patch(
            "/v1/appStoreVersions/\(appStoreVersion.id)",
            body: AppStoreVersionUpdateRequest(
                data: .init(
                    type: "appStoreVersions",
                    id: appStoreVersion.id,
                    attributes: .init(releaseType: releaseType)
                )
            )
        )

        if phasedRelease, try await client.phasedRelease(versionID: appStoreVersion.id) == nil {
            let _: ASCResponse<AppStoreVersionPhasedReleaseResource> = try await client.post(
                "/v1/appStoreVersionPhasedReleases",
                body: AppStoreVersionPhasedReleaseCreateRequest(
                    data: .init(
                        type: "appStoreVersionPhasedReleases",
                        relationships: .init(
                            appStoreVersion: .init(data: .init(type: "appStoreVersions", id: appStoreVersion.id))
                        )
                    )
                )
            )
        }

        let submissionID: String
        if let draft {
            submissionID = draft.id
        } else {
            submissionID = try await createSubmission(appID: app.id)
        }

        if draft?.holdsVersion != true {
            let _: ASCResponse<CreatedResource> = try await client.post(
                "/v1/reviewSubmissionItems",
                body: ReviewSubmissionItemCreateRequest(
                    data: .init(
                        type: "reviewSubmissionItems",
                        relationships: .init(
                            reviewSubmission: .init(data: .init(type: "reviewSubmissions", id: submissionID)),
                            appStoreVersion: .init(data: .init(type: "appStoreVersions", id: appStoreVersion.id))
                        )
                    )
                )
            )
        }

        let _: ASCResponse<ReviewSubmissionResource> = try await client.patch(
            "/v1/reviewSubmissions/\(submissionID)",
            body: ReviewSubmissionUpdateRequest(
                data: .init(type: "reviewSubmissions", id: submissionID, attributes: .init(submitted: true))
            )
        )

        logger.info("Submitted review submission '\(submissionID)' for version '\(appStoreVersion.id)'")
        return ReviewSubmissionResult(appStoreVersionID: appStoreVersion.id, reviewSubmissionID: submissionID)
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
                    that draft in App Store Connect, then try again. Nothing was changed.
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

    /// Updates one locale's "What's New" text on the app's latest App Store version.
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
    /// - Throws: ``ASCError/apiError(statusCode:body:)`` when the app has no editable
    ///   version — a version already in review cannot be edited.
    @discardableResult
    public func updateWhatsNew(bundleID: String, locale: String, whatsNew: String) async throws -> String {
        let app = try await client.app(bundleID: bundleID)
        guard let version = try await resolveLatestAppStoreVersion(appID: app.id) else {
            throw ASCError.apiError(
                statusCode: 404,
                body: "App '\(bundleID)' has no App Store version to update."
            )
        }
        try await upsertAppStoreVersionLocalization(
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
    /// app's latest App Store version. Pass only the fields to change — the rest are
    /// left untouched.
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
        guard let version = try await resolveLatestAppStoreVersion(appID: app.id) else {
            throw ASCError.apiError(
                statusCode: 404,
                body: "App '\(bundleID)' has no App Store version to update."
            )
        }
        try await upsertAppStoreVersionLocalization(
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
        let appInfoID = try await resolveAppInfoID(appID: app.id)
        try await upsertAppInfoLocalization(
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

    private func resolveLatestAppStoreVersion(appID: String) async throws -> AppStoreVersionResource? {
        let response: ASCListResponse<AppStoreVersionResource> = try await client.get(
            "/v1/apps/\(appID)/appStoreVersions",
            query: ["filter[platform]": "IOS", "limit": "1"]
        )
        return response.data.first
    }

    private func resolveAppInfoID(appID: String) async throws -> String {
        let response: ASCListResponse<AppInfoResource> = try await client.get(
            "/v1/apps/\(appID)/appInfos",
            query: ["limit": "1"]
        )

        guard let appInfo = response.data.first else {
            throw ASCError.apiError(statusCode: 404, body: "App info for app '\(appID)' not found in App Store Connect")
        }

        return appInfo.id
    }

    private func resolveOrCreateAppStoreVersion(
        appID: String,
        resolveVersionString: @Sendable () async throws -> String
    ) async throws -> AppStoreVersionResource {
        if let existing = try await resolveLatestAppStoreVersion(appID: appID) {
            return existing
        }

        let versionString = try await resolveVersionString()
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
        return created.data
    }

    private func upsertAppInfoLocalization(appInfoID: String, metadata: LocalizedMetadata) async throws {
        guard metadata.name != nil || metadata.subtitle != nil else { return }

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
    }

    private func upsertAppStoreVersionLocalization(appStoreVersionID: String, metadata: LocalizedMetadata) async throws {
        guard
            metadata.description != nil || metadata.keywords != nil || metadata.whatsNew != nil
                || metadata.promotionalText != nil
        else { return }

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
    }

    private func writeIfPresent(_ value: String?, to path: String) throws {
        guard let value, !value.isEmpty else { return }
        try value.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func readTrimmedText(at path: String) throws -> String {
        try String(contentsOfFile: path, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct LocalizedMetadata: Sendable {
    let locale: String
    let name: String?
    let subtitle: String?
    let description: String?
    let keywords: String?
    let whatsNew: String?
    let promotionalText: String?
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

private struct AppInfoResource: Codable, Sendable {
    let id: String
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
