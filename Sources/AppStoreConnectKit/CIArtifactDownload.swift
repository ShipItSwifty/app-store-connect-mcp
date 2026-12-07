import Foundation
import Logging

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Artifact download + log analysis
//
// Xcode Cloud artifact `downloadUrl`s are short-lived signed URLs served directly by
// Apple's asset host — they take no `Authorization` header (and reject one). These
// helpers fetch the bytes and, for text-decodable artifacts, run `CILogParser`.
//
// A download starts only at an `https` URL that an App Store Connect response decoded by
// the same client returned, exactly as returned (`returnedDownloadURLs`), so a URL from
// anywhere else, such as one an agent was talked into passing, is refused before any
// request is sent.

/// A decoded App Store Connect response value that names URLs the client may download.
///
/// ``AppStoreConnectClient`` records each URL when it decodes such a value, which is what
/// lets ``AppStoreConnectClient/downloadArtifact(from:)`` start a download there.
protocol DownloadURLSource {
    /// The download URLs this value names.
    var downloadURLs: [String] { get }
}

extension CIArtifact: DownloadURLSource {
    var downloadURLs: [String] { attributes?.downloadUrl.map { [$0] } ?? [] }
}

extension ASCAnalyticsReportSegment: DownloadURLSource {
    var downloadURLs: [String] { attributes?.url.map { [$0] } ?? [] }
}

extension ASCListResponse: DownloadURLSource where T: DownloadURLSource {
    var downloadURLs: [String] { data.flatMap(\.downloadURLs) }
}

extension ASCResponse: DownloadURLSource where T: DownloadURLSource {
    var downloadURLs: [String] { data.downloadURLs }
}

extension AppStoreConnectClient {
    /// The default for ``parsedDownloadLimit``: 256 MiB, the most ``ZipArchive`` inflates
    /// from one log bundle. Text inflates to more bytes than a ZIP stores, so a log bundle
    /// larger than this would run into that cap anyway. The limit bounds what is parsed;
    /// `URLSession` has already buffered the whole body when it is checked.
    static let defaultParsedDownloadLimit = 256 * 1024 * 1024

    /// The most download URLs ``returnedDownloadURLs`` keeps: 1,000. That is five full
    /// 200-item artifact pages, more than one investigation lists, and at most about a
    /// megabyte of URLs. Signed URLs are short-lived, so the oldest one evicted beyond it
    /// has normally expired anyway; listing the artifacts again records it afresh.
    static let returnedDownloadURLCapacity = 1_000

    /// The redirect rule for downloads: a signed URL may redirect, but only to an `https`
    /// host name.
    private static let downloadRedirectGuard = RedirectGuard(.httpsHostName)

    /// Changes ``parsedDownloadLimit``, so the limit can be exercised without hundreds of
    /// megabytes of test data.
    func setParsedDownloadLimit(_ bytes: Int) {
        parsedDownloadLimit = bytes
    }

    /// Records `urls`, exactly as returned apart from surrounding whitespace, as URLs a
    /// download may start at.
    func recordDownloadURLs(_ urls: [String]) {
        for url in urls {
            let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            returnedDownloadURLs.insert(trimmed)
        }
    }

    /// Downloads the raw bytes of a CI artifact from its signed `downloadUrl`.
    ///
    /// The download starts only at a URL that an App Store Connect response decoded by this
    /// same client returned, passed exactly as returned (surrounding whitespace is ignored):
    /// an artifact `downloadUrl` from ``ciArtifacts(buildActionID:limit:)``,
    /// ``ciFailureReport(buildRunID:workflowName:)`` and the reports built on it, or an
    /// analytics segment `url` from ``analyticsReportSegments(instanceID:limit:)``. The
    /// client keeps the most recent 1,000 such URLs. The URL must also use `https` and carry
    /// no user name or password. Any other URL is refused before a request is sent. The
    /// request never carries the API credential, and a redirect is followed only to another
    /// `https` host name, never to an IP address literal or a local name such as `localhost`.
    ///
    /// URLs are recorded only from the typed responses above. A URL read from
    /// ``getRaw(_:query:)`` or decoded into your own model types is not recorded, so it
    /// cannot be downloaded through this client; use `URLSession` directly for it.
    ///
    /// The body is not size-capped here, since build products can be large; the methods that
    /// parse a download in memory refuse one over 256 MiB.
    ///
    /// - Parameter urlString: The `downloadUrl` from a ``CIArtifact``.
    /// - Returns: The artifact's bytes.
    /// - Throws: ``ASCError/invalidConfiguration(reason:)`` for a URL that is refused, and
    ///   ``ASCError/apiError(statusCode:body:)`` on a non-2xx response, including a redirect
    ///   that was not followed.
    public func downloadArtifact(from urlString: String) async throws -> Data {
        try await download(from: urlString, maxBytes: nil)
    }

    /// Where a download URL came from, which decides whether it must still be among
    /// ``returnedDownloadURLs``.
    enum DownloadURLSourcing: Sendable {
        /// A caller passed it in: it must be among ``returnedDownloadURLs``.
        case caller
        /// The same call read it from a response it had just decoded, as
        /// ``ciFailureReportWithLogs(buildRunID:workflowName:parser:)`` does. Such a URL was
        /// returned by App Store Connect whether or not that same report's other URLs have
        /// since evicted it from the bounded set.
        case responseInHand
    }

    /// Downloads from a URL a response returned, refusing a body over `maxBytes`.
    ///
    /// Every download this client makes goes through here, so this is where the download
    /// rules are enforced: `https` only, no credentials, a URL a response returned, and a
    /// redirect only to an `https` host name.
    func download(
        from urlString: String,
        maxBytes: Int?,
        sourcing: DownloadURLSourcing = .caller
    ) async throws -> Data {
        let url = try returnedDownloadURL(urlString, sourcing: sourcing)

        var request = URLRequest(url: url)
        request.httpMethod = "GET"

        let (data, response) = try await session.cancellationSafeData(
            for: request,
            redirectGuard: Self.downloadRedirectGuard
        )
        guard let http = response as? HTTPURLResponse else {
            throw ASCError.apiError(statusCode: 0, body: "Invalid response type for artifact download")
        }
        guard (200..<300).contains(http.statusCode) else {
            let redirected =
                (300..<400).contains(http.statusCode) && http.value(forHTTPHeaderField: "Location") != nil
            throw ASCError.apiError(
                statusCode: http.statusCode,
                body: redirected
                    ? "Artifact download of \(url.lastPathComponent) redirected to a URL that is not an https "
                        + "host name; the redirect was not followed"
                    : "Artifact download failed (\(http.statusCode)) for \(url.lastPathComponent)"
            )
        }
        if let maxBytes, data.count > maxBytes {
            throw ASCError.apiError(
                statusCode: http.statusCode,
                body: "Artifact download of \(url.lastPathComponent) returned \(data.count) bytes, more than the "
                    + "\(maxBytes) this client reads into memory to parse; download it out of band instead."
            )
        }
        return data
    }

    /// Parses `urlString` and checks it against the download rules, throwing the reason a
    /// URL is refused.
    private func returnedDownloadURL(_ urlString: String, sourcing: DownloadURLSourcing) throws -> URL {
        let candidate = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: candidate), let origin = URLOrigin(url) else {
            throw ASCError.invalidConfiguration(reason: "Invalid artifact download URL: \(urlString)")
        }
        guard origin.scheme == "https" else {
            throw ASCError.invalidConfiguration(
                reason: "Refused to download from \(origin): artifact downloads must use https."
            )
        }
        guard url.user == nil, url.password == nil else {
            throw ASCError.invalidConfiguration(
                reason: "Refused to download from \(origin): a download URL may not carry a user name or password."
            )
        }
        guard sourcing == .responseInHand || returnedDownloadURLs.contains(candidate) else {
            Self.logAnalyzerLogger.error("Refused a download from \(origin.host): no response returned that URL")
            throw ASCError.invalidConfiguration(
                reason: "Refused to download from \(origin)\(url.path): no App Store Connect response that this "
                    + "client decoded returned that URL. A download URL must be passed exactly as a response "
                    + "returned it."
            )
        }
        return url
    }

    /// Downloads a CI artifact and parses it as a text log.
    ///
    /// A zipped `LOG_BUNDLE` is expanded in-process and every text file inside it
    /// (the `xcodebuild` output *and* the stdout/stderr of custom CI scripts such as
    /// `ci_post_xcodebuild.sh`) is parsed and merged. Genuinely binary artifacts
    /// (`xcresult` bundles, products) still throw ``ASCError/uploadFailed(asset:reason:)``.
    ///
    /// The URL must pass the same rules as ``downloadArtifact(from:)``, and a body over
    /// 256 MiB is refused with ``ASCError/apiError(statusCode:body:)`` rather than parsed.
    /// The limit bounds what is parsed, not the memory used while the body arrives.
    ///
    /// - Parameters:
    ///   - urlString: The artifact `downloadUrl`.
    ///   - parser: The parser to use. Defaults to `CILogParser()`.
    /// - Returns: The structured analysis.
    public func analyzeArtifactLog(
        from urlString: String,
        parser: CILogParser = CILogParser()
    ) async throws -> CILogAnalysis {
        try await analyzeLog(from: urlString, parser: parser, sourcing: .caller)
    }

    /// Downloads and parses a text log or log bundle; see ``analyzeArtifactLog(from:parser:)``.
    func analyzeLog(
        from urlString: String,
        parser: CILogParser,
        sourcing: DownloadURLSourcing
    ) async throws -> CILogAnalysis {
        let data = try await download(from: urlString, maxBytes: parsedDownloadLimit, sourcing: sourcing)
        let name = URL(string: urlString)?.lastPathComponent ?? "artifact"

        if ZipArchive.looksLikeZip(data) {
            let bundle = Self.analyzeLogBundle(data, parser: parser)
            guard let analysis = bundle.analysis else {
                throw ASCError.uploadFailed(
                    asset: name,
                    reason: "Log bundle held no readable text logs"
                        + (bundle.skipped.isEmpty ? "." : ": \(bundle.skipped.joined(separator: "; "))")
                )
            }
            return analysis
        }

        guard let text = String(data: data, encoding: .utf8) else {
            throw ASCError.uploadFailed(
                asset: name,
                reason: "Artifact is not UTF-8 text or a ZIP (\(data.count) bytes); expand it out-of-band before analyzing."
            )
        }
        return parser.parse(text)
    }

    /// Expands a `LOG_BUNDLE` ZIP in memory and parses every text file inside it,
    /// merging the findings. Returns `nil` analysis when the archive yielded no
    /// readable text, along with notes about what was skipped.
    static func analyzeLogBundle(
        _ data: Data,
        parser: CILogParser
    ) -> (analysis: CILogAnalysis?, skipped: [String]) {
        let extraction: (entries: [ZipEntry], skipped: [String])
        do {
            extraction = try ZipArchive.entries(in: data, where: Self.isLikelyTextLogEntry)
        } catch {
            return (nil, ["log bundle could not be expanded: \(error)"])
        }

        var findings: [CILogFinding] = []
        var linesScanned = 0
        var skipped = extraction.skipped

        for entry in extraction.entries.sorted(by: { $0.path < $1.path }) {
            guard let text = String(data: entry.data, encoding: .utf8) else {
                skipped.append("\(entry.path): not UTF-8 text")
                continue
            }
            let parsed = parser.parse(text)
            findings.append(contentsOf: parsed.findings)
            linesScanned += parsed.linesScanned
        }

        guard linesScanned > 0 || !findings.isEmpty else { return (nil, skipped) }
        return (CILogAnalysis(findings: findings, linesScanned: linesScanned), skipped)
    }

    /// Denylist heuristic for ZIP entries worth parsing as text. Errs toward recall
    /// (mirrors ``CILogParser``): anything not obviously binary is worth a scan, and
    /// per-line classification keeps the noise bounded.
    static func isLikelyTextLogEntry(_ path: String) -> Bool {
        let lower = path.lowercased()
        let binarySuffixes = [
            ".png", ".jpg", ".jpeg", ".gif", ".pdf", ".zip", ".gz", ".tar", ".xcresult",
            ".plist", ".a", ".o", ".dylib", ".framework", ".ipa", ".app", ".dsym", ".car",
            ".nib", ".bin", ".db", ".sqlite", ".mobileprovision", ".p12", ".cer", ".xcarchive",
        ]
        if binarySuffixes.contains(where: lower.hasSuffix) { return false }
        return true
    }
}

// MARK: - Enriched failure report

/// A ``CIFailureReport`` augmented with parsed findings from each failed action's
/// text log artifacts.
public struct CIFailureReportWithLogs: Codable, Sendable {
    /// The underlying structured failure report.
    public let report: CIFailureReport
    /// Parsed log findings, keyed by build action id.
    public let logFindingsByAction: [String: CILogAnalysis]
    /// Human-readable notes about artifacts that could not be analyzed (binary, expired URL, …).
    public let skippedArtifacts: [String]

    /// Creates a `CIFailureReportWithLogs`.
    public init(
        report: CIFailureReport,
        logFindingsByAction: [String: CILogAnalysis],
        skippedArtifacts: [String]
    ) {
        self.report = report
        self.logFindingsByAction = logFindingsByAction
        self.skippedArtifacts = skippedArtifacts
    }
}

extension AppStoreConnectClient {
    private static let logAnalyzerLogger = Logger.forType(subsystem: "AppStoreConnectKit", AppStoreConnectClient.self)

    /// Builds a ``CIFailureReport`` and additionally downloads + parses every failed
    /// action's text-log artifacts, attaching the structured findings.
    ///
    /// Artifacts that are not UTF-8 text, or whose signed URL has expired, are skipped
    /// and noted in ``CIFailureReportWithLogs/skippedArtifacts`` rather than failing the call.
    ///
    /// The logs are downloaded from the URLs of the report this call just built, so a report
    /// with more artifacts than the client keeps returned URLs for still downloads every one
    /// of its own logs.
    ///
    /// - Parameters:
    ///   - buildRunID: The build run id.
    ///   - workflowName: Optional workflow name embedded in the report for context.
    ///   - parser: The log parser to use. Defaults to `CILogParser()`.
    public func ciFailureReportWithLogs(
        buildRunID: String,
        workflowName: String? = nil,
        parser: CILogParser = CILogParser()
    ) async throws -> CIFailureReportWithLogs {
        let report = try await ciFailureReport(buildRunID: buildRunID, workflowName: workflowName)

        // Artifact downloads go to Apple's signed asset host, not the rate-limited API,
        // so every artifact of every failed action is fetched concurrently. The flat job
        // list keeps action and artifact order, so findings and notes come out in the
        // same order the sequential loop produced.
        let jobs = report.failedActions.enumerated().flatMap { index, action in
            action.artifacts.compactMap { artifact -> ArtifactJob? in
                guard let url = artifact.downloadUrl, !url.isEmpty else { return nil }
                return ArtifactJob(actionIndex: index, label: action.name ?? action.id, artifact: artifact, url: url)
            }
        }
        let outcomes = try await jobs.concurrentMap(maxConcurrency: Self.artifactDownloadLimit) { job in
            await self.analyzeArtifact(job, parser: parser)
        }

        var findingsByAction: [String: CILogAnalysis] = [:]
        var skipped: [String] = []

        for (index, action) in report.failedActions.enumerated() {
            var merged: [CILogFinding] = []
            var linesScanned = 0
            for (job, outcome) in zip(jobs, outcomes) where job.actionIndex == index {
                if let analysis = outcome.analysis {
                    merged.append(contentsOf: analysis.findings)
                    linesScanned += analysis.linesScanned
                }
                skipped.append(contentsOf: outcome.skipped)
            }
            if !merged.isEmpty || linesScanned > 0 {
                findingsByAction[action.id] = CILogAnalysis(findings: merged, linesScanned: linesScanned)
            }
        }

        return CIFailureReportWithLogs(
            report: report,
            logFindingsByAction: findingsByAction,
            skippedArtifacts: skipped
        )
    }

    /// Artifacts downloaded at once. Lower than ``ascFanOutLimit`` because each one is
    /// held in memory whole while it is inflated and parsed.
    static let artifactDownloadLimit = 3

    /// One artifact to fetch for ``ciFailureReportWithLogs(buildRunID:workflowName:parser:)``.
    struct ArtifactJob: Sendable {
        let actionIndex: Int
        let label: String
        let artifact: CIFailureReport.FailedAction.Artifact
        let url: String
    }

    /// What one artifact contributed: parsed findings, and notes on what was skipped.
    struct ArtifactOutcome: Sendable {
        var analysis: CILogAnalysis?
        var skipped: [String] = []
    }

    /// Downloads and parses one artifact. Never throws: a failure becomes a skip note so
    /// one expired URL does not sink the whole report.
    func analyzeArtifact(_ job: ArtifactJob, parser: CILogParser) async -> ArtifactOutcome {
        let artifactName = job.artifact.fileName ?? "artifact"
        if Self.looksLikeTextLog(job.artifact) {
            do {
                return ArtifactOutcome(
                    analysis: try await analyzeLog(from: job.url, parser: parser, sourcing: .responseInHand)
                )
            } catch {
                return ArtifactOutcome(skipped: ["\(job.label): \(artifactName) — \(error.localizedDescription)"])
            }
        }
        if Self.looksLikeLogBundle(job.artifact) {
            do {
                let data = try await download(from: job.url, maxBytes: parsedDownloadLimit, sourcing: .responseInHand)
                let bundle = Self.analyzeLogBundle(data, parser: parser)
                return ArtifactOutcome(
                    analysis: bundle.analysis,
                    skipped: bundle.skipped.map { "\(job.label): \(artifactName) → \($0)" }
                )
            } catch {
                return ArtifactOutcome(skipped: ["\(job.label): \(artifactName) — \(error.localizedDescription)"])
            }
        }
        return ArtifactOutcome(
            skipped: ["\(job.label): \(artifactName) (\(job.artifact.fileType ?? "unknown type"))"]
        )
    }

    /// Heuristic: is this artifact plausibly a plain-text log we can parse in-process?
    static func looksLikeTextLog(_ artifact: CIFailureReport.FailedAction.Artifact) -> Bool {
        let type = (artifact.fileType ?? "").uppercased()
        let name = (artifact.fileName ?? "").lowercased()
        if type.contains("XCRESULT") || name.hasSuffix(".xcresult") { return false }
        if name.hasSuffix(".zip") || name.hasSuffix(".gz") || name.hasSuffix(".ipa") { return false }
        if type.contains("LOG") && !type.contains("BUNDLE") { return !name.hasSuffix(".zip") }
        if name.hasSuffix(".log") || name.hasSuffix(".txt") { return true }
        // LOG_BUNDLE is usually zipped; treat unknown types conservatively as non-text.
        return false
    }

    /// Heuristic: is this artifact a zipped `LOG_BUNDLE` we should expand and parse
    /// file-by-file (this is where custom CI-script output lives)?
    static func looksLikeLogBundle(_ artifact: CIFailureReport.FailedAction.Artifact) -> Bool {
        let type = (artifact.fileType ?? "").uppercased()
        let name = (artifact.fileName ?? "").lowercased()
        if type.contains("XCRESULT") || name.hasSuffix(".xcresult") { return false }
        if type.contains("LOG_BUNDLE") || type.contains("LOGBUNDLE") { return true }
        if type.contains("LOG") && (name.hasSuffix(".zip") || name.hasSuffix(".gz")) { return true }
        return false
    }
}
