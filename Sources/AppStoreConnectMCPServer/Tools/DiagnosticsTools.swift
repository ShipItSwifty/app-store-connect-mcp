import AppStoreConnectKit
import AppStoreConnectMCPSDK
import Foundation

/// Tools for what real devices report, as opposed to what CI reports: hang, launch and
/// disk-write signatures with their call stacks, TestFlight crash logs, and the Xcode
/// Organizer power-and-performance metrics.
///
/// Every payload here is normalized before it leaves the server — the raw Apple
/// responses (a call-stack tree per thread per report; every percentile of every
/// metric of every version) are orders of magnitude larger than what a reader acts
/// on, and handing them over verbatim would crowd out the answer.
///
/// Part of the single catalog; see ``CITools/specs``.
enum DiagnosticsTools {
    static let specs: [ToolSpec] = [
        ToolSpec(
            name: "asc_list_diagnostic_signatures",
            description: """
                List the hang, slow-launch, and excessive-disk-write signatures real devices \
                reported against a build — the data behind Xcode's Organizer. Each signature \
                is one class of problem rolled up across every device that hit it, with a \
                'weight' (how many reports) and an insight saying whether it is worse than \
                previous versions. Pass a build_id, or an app_id/bundle_id to let the tool \
                pick a build: the one live on the App Store, else the newest build approved \
                for external TestFlight testing, else the newest processed build. 'build' \
                names the build used (version, build number, id) and why. Apple keeps \
                diagnostics only for builds enough devices ran, and only for a while, so \
                {"available": false} with a note is the normal answer for a build it holds \
                nothing for, not an error. Feed a signature id to asc_get_diagnostic_logs \
                for the stacks.
                """,
            arguments: [
                .string("build_id", "Build id (from asc_list_builds). Omit to let the tool pick one for the app."),
                .string("app_id", "App Store Connect app id — the tool picks the build."),
                .string("bundle_id", "Bundle identifier — the tool picks the build."),
                .string("diagnostic_type", "Filter: DISK_WRITES, HANGS, or LAUNCHES."),
                .integer("limit", "Max signatures to return (default 50)."),
            ]
        ) { args, makeClient in
            let client = try makeClient()
            let build = try await resolveBuild(args, client: client)
            do {
                let signatures = try await client.diagnosticSignatures(
                    buildID: build.id,
                    diagnosticType: args.string("diagnostic_type"),
                    limit: args.int("limit", default: 50)
                )
                return try json(
                    DiagnosticSignaturesPayload(
                        available: true, build: build, data: signatures.data, links: signatures.links, note: nil))
            } catch let error as ASCError {
                // Apple answers 404 for a build it holds no diagnostics for; that is an
                // answer about the build, not a failure of the call.
                guard case .apiError(let statusCode, _) = error, statusCode == 404 else { throw error }
                return try json(
                    DiagnosticSignaturesPayload(
                        available: false, build: build, data: [], links: nil, note: build.noDiagnosticsNote))
            }
        },

        ToolSpec(
            name: "asc_get_diagnostic_logs",
            description: """
                Fetch the call stacks behind one diagnostic signature, reduced to the frames \
                Apple blames: symbol name, binary, and file/line where the frames are \
                symbolicated, ranked by sample count, with the app version, OS version and \
                device of each report. This is the closest the API gets to a stack trace from \
                a real user. 'totalFrames' says how many frames the raw report held, so you \
                can tell how much was elided.
                """,
            arguments: [
                .string("signature_id", "Diagnostic signature id (from asc_list_diagnostic_signatures).", required: true),
                .integer("limit", "Max device reports to fetch (default 10)."),
                .integer("max_frames", "Max frames kept per report (default 25)."),
            ],
            outputSchema: CITools.diagnosticLogSummaryOutputSchema
        ) { args, makeClient in
            try json(
                await makeClient().diagnosticLogSummary(
                    signatureID: args.require("signature_id"),
                    limit: args.int("limit", default: 10, max: 50),
                    maxFramesPerReport: args.int("max_frames", default: 25, max: 200)
                ))
        },

        ToolSpec(
            name: "asc_get_beta_crash_log",
            description: """
                Download the crash log attached to a TestFlight crash feedback submission. \
                feedback_id is the 'id' of an item asc_list_beta_feedback returns with \
                kind='crash'. Returns the symbolicated log text. Apple attaches logs \
                asynchronously and holds none for some submissions, so {"available": false} \
                with a note is a normal answer, not an error.
                """,
            arguments: [
                .string(
                    "feedback_id",
                    "The id of a crash submission, as listed by asc_list_beta_feedback with kind='crash'.",
                    required: true
                )
            ]
        ) { args, makeClient in
            let feedbackID = try args.require("feedback_id")
            let text: String?
            do {
                text = try await makeClient().betaCrashLog(feedbackID: feedbackID)
            } catch let error as ASCError {
                guard case .apiError(let statusCode, _) = error, statusCode == 404 else { throw error }
                throw error.addingHint(
                    "feedback_id takes the 'id' of an item asc_list_beta_feedback returns with kind='crash'."
                )
            }
            guard let text else {
                return try json(
                    BetaCrashLogPayload(
                        available: false,
                        logText: nil,
                        note: "Apple holds no crash log for crash submission \(feedbackID). Logs are attached "
                            + "asynchronously, so a recent submission may get one later, and some never do. The "
                            + "submission's device, OS and build are in asc_list_beta_feedback."
                    ))
            }
            return try json(BetaCrashLogPayload(available: true, logText: text, note: nil))
        },

        ToolSpec(
            name: "asc_perf_power_metrics",
            description: """
                Power and performance metrics from real devices: launch time, hang rate, \
                memory, disk writes, battery, animation hitches and terminations. Returns \
                Apple's flagged regressions (with its own summary text and the worst-hit \
                device/percentile) plus the newest measurement of each metric per percentile, \
                with its unit and goal band. Use this to answer "did the last release make \
                the app slower". Pass either app_id or bundle_id.
                """,
            arguments: [
                .string("app_id", "App Store Connect app id (or pass bundle_id)."),
                .string("bundle_id", "Bundle identifier, resolved to an app id."),
                .string("metric_type", "DISK, HANG, BATTERY, LAUNCH, MEMORY, ANIMATION, TERMINATION, or STORAGE."),
                .string("platform", "Platform filter. Apple documents IOS as the only value."),
                .string("device_type", "Device filter: all_iphones, all_ipads, or a device model."),
                .boolean("raw", "Return Apple's full unreduced payload instead of the summary."),
            ],
            outputSchema: CITools.perfPowerMetricsOutputSchema
        ) { args, makeClient in
            let client = try makeClient()
            let appID = try await AppStoreTools.resolveAppID(args, client: client)
            let platform = try args.string("platform")
            let metricType = try args.string("metric_type")
            let deviceType = try args.string("device_type")
            if try args.bool("raw") {
                return try json(
                    await client.perfPowerMetrics(
                        appID: appID, platform: platform, metricType: metricType, deviceType: deviceType))
            }
            return try json(
                await client.perfPowerMetricsSummary(
                    appID: appID, platform: platform, metricType: metricType, deviceType: deviceType))
        },
    ]

    /// `asc_get_beta_crash_log` payload.
    private struct BetaCrashLogPayload: Encodable {
        let available: Bool
        let logText: String?
        /// Why there is no log; `nil` when there is one.
        let note: String?
    }

    /// `asc_list_diagnostic_signatures` payload. `data` and `links` keep the shape of
    /// Apple's list so a reader of the old payload still finds the signatures there.
    private struct DiagnosticSignaturesPayload: Encodable {
        /// `false` when Apple holds no diagnostics for the build.
        let available: Bool
        let build: DiagnosticsBuild
        let data: [ASCDiagnosticSignature]
        let links: PagedLinks?
        /// What `available: false` means for this build and how to ask about another.
        let note: String?
    }

    /// The build a diagnostics call ran against, named the way a person knows it.
    struct DiagnosticsBuild: Encodable, Sendable {
        let id: String
        /// The marketing version (`CFBundleShortVersionString`), when known.
        let version: String?
        /// The build number (`CFBundleVersion`), when known.
        let buildNumber: String?
        let uploadedDate: String?
        /// Why this build was used: the caller named it, or which rule picked it.
        let chosenBecause: String

        /// `1.4.0 (42), id 1234567890`, or as much of it as is known.
        var label: String {
            switch (version, buildNumber) {
            case (let version?, let number?): return "\(version) (\(number)), id \(id)"
            case (nil, let number?): return "build number \(number), id \(id)"
            case (let version?, nil): return "\(version), id \(id)"
            case (nil, nil): return "id \(id)"
            }
        }

        /// The answer for a build Apple returned `404` for.
        var noDiagnosticsNote: String {
            let reason =
                "Apple collects hang, launch and disk-write diagnostics only from devices that share analytics, "
                + "so a build has them only once enough App Store or TestFlight users have run it, and older builds "
                + "age out."
            if chosenBecause == Self.requested {
                return "Apple holds no diagnostics for build \(label). \(reason) A 404 also means the id is not a build "
                    + "this key can see. asc_list_builds lists build ids."
            }
            return "Apple holds no diagnostics for build \(label), which this tool chose as \(chosenBecause). "
                + "\(reason) To inspect another build, pass its id as build_id; asc_list_builds lists them."
        }

        static let requested = "the build_id passed"
    }

    /// Resolves `build_id`, or picks the app's build most likely to have diagnostics.
    ///
    /// Signatures hang off a build, but a caller investigating "is the app hanging"
    /// starts from the app. The newest upload is often one nobody outside the team has
    /// run, which Apple answers with a 404, so the pick prefers builds real users run:
    /// the one live on the App Store, then the newest approved for external TestFlight
    /// testing, then the newest processed build.
    static func resolveBuild(_ args: ToolArguments, client: AppStoreConnectClient) async throws -> DiagnosticsBuild {
        if let buildID = try args.string("build_id") {
            return DiagnosticsBuild(
                id: buildID, version: nil, buildNumber: nil, uploadedDate: nil, chosenBecause: DiagnosticsBuild.requested)
        }
        let appID = try await AppStoreTools.resolveAppID(args, client: client)

        let live: ASCListResponse<ASCAppStoreVersion> = try await client.get(
            "/v1/apps/\(appID)/appStoreVersions",
            query: ["filter[appVersionState]": "READY_FOR_DISTRIBUTION", "limit": "1"]
        )
        if let version = live.data.first {
            let attached: BuildsPage = try await client.get(
                "/v1/builds",
                query: ["filter[appStoreVersion]": version.id, "limit": "1"]
            )
            if let build = attached.data.first {
                return DiagnosticsBuild(
                    id: build.id,
                    version: version.attributes?.versionString,
                    buildNumber: build.attributes?.version,
                    uploadedDate: build.attributes?.uploadedDate,
                    chosenBecause: "the build of the version live on the App Store"
                )
            }
        }

        let candidates: [(filter: [String: String], reason: String)] = [
            (
                ["filter[betaAppReviewSubmission.betaReviewState]": "APPROVED"],
                "the newest build approved for external TestFlight testing"
            ),
            (["filter[processingState]": "VALID"], "the newest processed build"),
        ]
        for candidate in candidates {
            let query = candidate.filter.merging([
                "filter[app]": appID,
                "sort": "-uploadedDate",
                "include": "preReleaseVersion",
                "fields[preReleaseVersions]": "version",
                "limit": "1",
            ]) { _, shared in shared }
            let page: BuildsPage = try await client.get("/v1/builds", query: query)
            if let build = page.data.first {
                return DiagnosticsBuild(
                    id: build.id,
                    version: page.marketingVersion,
                    buildNumber: build.attributes?.version,
                    uploadedDate: build.attributes?.uploadedDate,
                    chosenBecause: candidate.reason
                )
            }
        }
        throw ASCError.apiError(statusCode: 404, body: "App '\(appID)' has no processed builds.")
    }

    /// One page of `GET /v1/builds`, with the `preReleaseVersions` it was asked to include.
    private struct BuildsPage: Decodable, Sendable {
        let data: [ASCBuild]
        let included: [Included]?

        struct Included: Decodable, Sendable {
            let type: String
            let id: String
            let attributes: Attributes?

            struct Attributes: Decodable, Sendable {
                let version: String?
            }
        }

        /// The marketing version of the page's build. Pages here hold one build, so
        /// the one included pre-release version is that build's.
        var marketingVersion: String? {
            included?.first { $0.type == "preReleaseVersions" }?.attributes?.version
        }
    }

    private static func json<T: Encodable>(_ value: T) throws -> CallTool.Result {
        try CITools.json(value)
    }
}
