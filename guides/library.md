# Swift libraries

## Install (library)

**Requires Swift 6.3+** (macOS 26+ / Linux).

```swift
.package(url: "https://github.com/ShipItSwifty/app-store-connect-mcp.git", .upToNextMinor(from: "0.7.0")),
```

```swift
.target(name: "MyTarget", dependencies: [
    .product(name: "AppStoreConnectKit", package: "app-store-connect-mcp"),
])
```

```swift
import AppStoreConnectKit

let client = AppStoreConnectClient(
    credentials: ASCCredentials(keyID: "…", issuerID: "…", privateKeyPEM: pem)
)
let report = try await client.ciFailureReport(buildRunID: "…")
```

### Library API

`AppStoreConnectClient` is an actor that owns JWT minting, rate-limit backoff, and
the REST plumbing. On top of the generic `get` / `post` / `patch` it offers:

| Area | Entry points |
|---|---|
| **Apps & discovery** | `apps(bundleID:name:limit:)`, `app(id:)` |
| **App Store versions** | `appStoreVersions(appID:platform:limit:)`, `appStoreVersionLocalizations(versionID:limit:)` |
| **Builds & TestFlight** | `builds(appID:version:preReleaseVersion:processingState:limit:)`, `buildBetaDetail(buildID:)`, `betaBuildLocalizations(buildID:)`, `betaGroups(appID:)`, `betaTesters(betaGroupID:)`, `betaFeedback(appID:kind:…)` |
| **Customer reviews** | `customerReviews(appID:rating:territory:limit:)` |
| **Review readiness** | `phasedRelease(versionID:)`, `appStoreReviewDetail(versionID:)`, `betaAppReviewDetail(appID:)`, `appInfos(appID:)` |
| **Signing assets** | `certificates(limit:)`, `profiles(state:limit:)`, `signingAssets(withinDays:limit:)` |
| **Reporting** | `analyticsReportRequests(appID:)`, `analyticsReports(requestID:…)`, `analyticsReportInstances(reportID:…)`, `analyticsReportSegments(instanceID:)`, `latestAnalyticsReport(appID:…)`, `salesReport(vendorNumber:reportDate:…)` |
| **Production diagnostics** | `diagnosticSignatures(buildID:diagnosticType:limit:)`, `diagnosticLogs(signatureID:limit:)`, `diagnosticLogSummary(signatureID:…)`, `betaCrashLog(feedbackID:)`, `perfPowerMetrics(appID:…)`, `perfPowerMetricsSummary(appID:…)` |
| **Xcode Cloud (read)** | `ciProducts`, `ciWorkflows`, `ciWorkflow(id:)`, `ciBuildRuns(workflowID:limit:failedOnly:)`, `ciBuildRun(id:)`, `ciBuildActions`, `ciIssues`, `ciTestResults`, `ciArtifacts`, `ciTestPlans(workflowID:)` |
| **Aggregated diagnostics** | `ciFailureReport(buildRunID:workflowName:)`, `ciFailureReportWithLogs(…)`, `ciLatestFailureReport(workflowID:productID:appID:)` |
| **Artifacts & logs** | `downloadArtifact(from:)`, `analyzeArtifactLog(from:parser:)`, `CILogParser` |
| **Release management** | `AppStoreReleaseService` — see below |
| **Review diagnostics** | `AppStoreSubmissionService.status(bundleID:)` |
| **Xcode Cloud (write)** | `startCIBuildRun(workflowID:gitReferenceID:clean:)`, `rerunCIBuildRun(buildRunID:clean:)` |
| **IPA upload** (macOS) | `IPAUploadService.uploadIPA(at:bundleID:credentials:shell:)` |
| **Anything else** | `getRaw(_:query:)` — Apple's JSON verbatim, for resources with no typed model |

#### `AppStoreReleaseService`

Write operations against an app's App Store listing. They pick the iOS version and app info by
state, not by position: `PREPARE_FOR_SUBMISSION`, `READY_FOR_REVIEW`, `DEVELOPER_REJECTED`,
`REJECTED`, `METADATA_REJECTED` or `INVALID_BINARY` (a metadata push also accepts
`WAITING_FOR_REVIEW`, `WAITING_FOR_EXPORT_COMPLIANCE` and `ACCEPTED` when none of those exists).
Updates to a single field (release notes, description, name, …) use the same states.

A metadata push reads every file first and fails, before any request, on an unreadable file or
when there is nothing to push. A missing or empty file leaves its field untouched.

A push or submission that fails throws `ASCReleaseError`, with the `phase` (a stable identifier such
as `upload_version_localization`), what had already been `completed`, and the `underlying` error.
Nothing is rolled back. An error thrown by `resolveVersionString` is rethrown unchanged.

```swift
let service = AppStoreReleaseService(client: client)

// Pull every locale's metadata into <dir>/<locale>/{name,subtitle,description,keywords,release_notes,promotional_text}.txt
try await service.pullMetadata(bundleID: "com.example.app", directory: "./metadata")

// Push those files back up (upserts appInfoLocalizations + appStoreVersionLocalizations).
try await service.pushMetadata(bundleID: "com.example.app", directory: "./metadata") {
    "1.4.0"  // called only if a new App Store version must be created
}

// To submit exactly what was pushed, pass `appStoreVersionID:` instead of the closure.
// Attach the build, set the release type, optionally add a phased release, and create a review submission.
let result = try await service.submitForReview(
    bundleID: "com.example.app",
    automaticRelease: true,
    phasedRelease: false,
    build: .attach(buildID: buildID),  // or .alreadyAttached
    resolveVersionString: { "1.4.0" }
)
```

#### Errors

Every error the package defines conforms to `AppStoreConnectError`. Catch that at your boundary
instead of a list of types, so one added in a later release is handled too. `ascError` is the
`ASCError` behind it, through any wrapper, or `nil`:

```swift
do {
    try await body()
} catch let error as any AppStoreConnectError {
    // Keep the caught error's own message: it can name the failed phase and what was completed.
    let message = error.localizedDescription
    switch error.ascError {
    case .apiError(401, _): throw MyError.credentials(message)
    case .apiError(429, _): throw MyError.rateLimited(message)
    case .invalidConfiguration: throw MyError.configuration(message)
    case .apiError, .jwtGenerationFailed, .uploadFailed, .decodingFailed, nil: throw MyError.api(message)
    @unknown default: throw MyError.api(message)
    }
}
```

`ASCError` may gain cases, so keep the `@unknown default`; the compiler warns without it.
`ASCReleasePhase` is a struct with static members and may gain values. `apiError` always reports an
answer that was received; a bundle id no app matches, or a store state that blocks the operation (no
editable version or app info), is `invalidConfiguration`. Errors the package does not define reach you
as they are: `URLError`, file system errors, `CancellationError`, shell errors during an upload, and
whatever your own closure threw.

#### `IPAUploadService` (macOS only)

`/v1/builds` has no `CREATE`, so uploads go through `xcrun altool --upload-app`.
`altool` reads the signing key from a file, so **this service writes your `.p8` to a private
temporary directory** (0700 dir, 0600 file), points `altool` at it with `API_PRIVATE_KEYS_DIR`,
and deletes it as soon as `altool` exits. It does not read or write
`~/.appstoreconnect/private_keys`. A process killed while `altool` runs leaves the copy until a
later upload by the same user, with the same `TMPDIR` and at least a minute on, removes it.
Version 0.7.0 and earlier staged the key in `~/.appstoreconnect/private_keys`: if one of their
uploads was interrupted, delete `AuthKey_<KEY_ID>.p8` there unless you put it there yourself.

The app lookup and the read of the IPA's version and
build number come first, so a problem with either uploads nothing. After `altool` exits, the service
polls `/v1/builds` until the build from this upload appears.

If it does not appear, or the lookup fails, the error is `ASCUploadedBuildError`: **the build is
uploaded, so do not upload it again**. Its `ascError` is what stopped the lookup, so catch this type
before a handler that retries on a rate limit.

#### Transient retries

`429` and the occasional bare `5xx` from Apple's edge are retried with exponential
backoff, honouring `Retry-After` (`TransientRetryPolicy`, 3 attempts by default). Only
`GET` is replayed on a `5xx` — a `POST`/`PATCH` may already have been applied
server-side — while a `429`, which Apple refuses before doing any work, is retried on
any method. Pass `retryPolicy: .disabled` to the client initializer to opt out.

#### Pagination

List endpoints return one page at a time. The typed `ci*` helpers use
`getAll(_:query:limit:)`, which follows `links.next` until either the collection is
exhausted or `limit` resources have been collected (page size is capped at Apple's
maximum of 200). If the returned envelope's `links.next` is non-nil, `limit` cut the
walk short and more resources exist.

