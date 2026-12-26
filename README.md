# app-store-connect-mcp

A reusable Swift client for the **App Store Connect API** — including the **Xcode Cloud**
(`ci*`) resource family — plus an **MCP server** that lets an AI agent investigate *what
broke*: a red Xcode Cloud build, a rejected or stuck submission, a TestFlight build testers
can't see, a hang regression in production.

Three products:

| Product | Platforms | Use it for |
|---|---|---|
| `AppStoreConnectKit` (library) | macOS, Linux | JWT auth, rate limiting, the generic REST client, App Store + TestFlight DTOs, and the typed Xcode Cloud read API (`ciProducts` → `ciWorkflows` → `ciBuildRuns` → `ciBuildActions` → `ciIssues` / `ciTestResults` / `ciArtifacts`). |
| `AppStoreConnectUploadKit` (library) | macOS only | `IPAUploadService` — orchestrates `xcrun altool --upload-app` and resolves the resulting build id. |
| `app-store-connect-mcp` (executable) | macOS, Linux | An MCP (Model Context Protocol) server exposing the App Store Connect read API as tools, plus investigation prompts. |

> `AppStoreConnectKit` is consumed by [ShipItSwifty](https://github.com/maniramezan/ShipItSwifty)
> as its App Store Connect layer.

📖 **[API documentation](https://shipitswifty.github.io/app-store-connect-mcp/)** (DocC, published from `main`).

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
| **Apps & discovery** | `apps(bundleID:name:limit:)`, `app(id:)`, `appID(bundleID:)` (cached per client) |
| **App Store versions** | `appStoreVersions(appID:platform:limit:)`, `appStoreVersionLocalizations(versionID:limit:)` |
| **Builds & TestFlight** | `builds(appID:version:preReleaseVersion:processingState:limit:)`, `buildBetaDetail(buildID:)`, `buildBetaDetailIfPresent(buildID:)`, `betaBuildLocalizations(buildID:)`, `betaGroups(appID:)`, `betaTesters(betaGroupID:)`, `betaFeedback(appID:kind:…)` |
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

// Pull every locale's metadata into <dir>/<locale>/{name,subtitle,description,keywords,release_notes}.txt
try await service.pullMetadata(bundleID: "com.example.app", directory: "./metadata")

// Push those files back up (upserts appInfoLocalizations + appStoreVersionLocalizations).
try await service.pushMetadata(bundleID: "com.example.app", directory: "./metadata") {
    "1.4.0"  // called only if a new App Store version must be created
}

// To submit exactly what was pushed, pass `appStoreVersionID:` instead of the closure.
// Attach the build, set the release type, optionally add a phased release, and submit the version for review.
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

## MCP server

### Quick start

```bash
brew install ShipItSwifty/tap/app-store-connect-mcp
export ASC_KEY_ID=… ASC_ISSUER_ID=… ASC_PRIVATE_KEY_PATH=/absolute/path/AuthKey_XXXX.p8
scripts/install-mcp.sh        # from a checkout of this repo; registers every client it finds
```

Then ask your agent things like:

- *"Why did the last Xcode Cloud build of com.example.app fail?"*
- *"Version 2.3 was rejected — what do I need to fix?"*
- *"External testers can't see build 418. Why?"*
- *"Are hangs worse in the latest release?"*
- *"Give me a release health check for com.example.app."*

### What a host gets

| MCP feature | What this server provides |
|---|---|
| **Tools** | 38 read-only `asc_*` tools (below), all advertised with `readOnlyHint: true`, plus 10 write tools only when writes are enabled, and `asc_summarize_on_device` when `ASC_ENABLE_LOCAL_MODEL` is set. |
| **Resources** | App, build, submission and TestFlight state as `asc://` URIs ([below](#resources)), with up to four of them watchable through `ASC_WATCH_URIS`. |
| **Prompts** | Five investigation playbooks (below) — in Claude Code they appear as `/mcp__app-store-connect__<name>`. |
| **Completions** | App ids and bundle ids for prompt arguments and resource templates, from the key's app list. |
| **Tasks** | The slow CI-log and analytics tools can run as background tasks for a client that asks, and report progress either way. |
| **Skills** | The plugin's skills, served by the server itself so a host can discover them without the plugin. |
| **MCP Apps view** | A compact report view for the CI failure, submission and TestFlight tools, for hosts that render views. Every result also carries the same data as text. |
| **Instructions** | A short guide sent by `server/discover` (MCP 2) or `initialize` (legacy): where to start, which tool collapses a multi-call walk into one, and the rate-limit budget. |

### Claude plugin

`plugins/app-store-connect` is a Claude Code plugin that registers this server and adds
skills for CI triage, review readiness, and release preparation. Install the server first
(`brew install ShipItSwifty/tap/app-store-connect-mcp`), then in Claude Code:

```text
/plugin marketplace add ShipItSwifty/app-store-connect-mcp
/plugin install shipitswifty-app-store-connect@shipitswifty-app-store-connect
```

To upgrade an install of `app-store-connect@shipitswifty-app-store-connect`, run
`/plugin marketplace update shipitswifty-app-store-connect`; Claude Code moves the install and
its settings to the new name. If the plugin then prompts for its configuration, enter the key
details again.

Enter your Team API key ID, issuer ID, and `.p8` file when prompted. Writes are disabled by
default. The server supports stateless MCP `2026-07-28` requests and legacy initialization.
The local plugin targets Claude Code; Claude chat needs a separately hosted connector. See
[plugin setup, protocol details, and directory submission](guides/claude-directory.md).

### Install

**Homebrew** (macOS 26 or later, and Linux) — from the [ShipItSwifty tap](https://github.com/ShipItSwifty/homebrew-tap):

```bash
brew install ShipItSwifty/tap/app-store-connect-mcp
```

`brew upgrade app-store-connect-mcp` tracks new releases. This puts
`app-store-connect-mcp` on your `PATH`; use `which app-store-connect-mcp` for the
absolute path a client's `command` field needs.

Otherwise build from source — see [Run it](#run-it).

### Credentials

Set these environment variables (same names as `altool` / Fastlane):

| Variable | Required | Meaning |
|---|---|---|
| `ASC_KEY_ID` | yes | The API key id |
| `ASC_ISSUER_ID` | yes | Your team's issuer id |
| `ASC_PRIVATE_KEY_PATH` | one of these two | Absolute path to the `.p8` file |
| `ASC_PRIVATE_KEY` | one of these two | The raw `.p8` PEM contents |
| `ASC_VENDOR_NUMBER` | no | Default vendor number for `asc_sales_report` |
| `ASC_ENABLE_WRITES` | no | `1` / `true` / `yes` advertises the [write tools](#writes-opt-in); anything else keeps the server read-only |
| `ASC_CONFIRM_WRITES` | no | With writes enabled, `1` / `true` / `yes` requires the client to confirm each write through form elicitation; `0` / `false` / `no` or empty leave it off, and any other value stops startup. Approval expires after five minutes. Clients without form elicitation cannot write. |
| `ASC_WATCH_URIS` | no | Comma-separated list of up to four concrete builds, submission-status or TestFlight resource URIs (stdio only). Each is read when a client subscribes to it and every five minutes while it stays subscribed, and subscribers are told when it changes. Unset by default. |
| `ASC_ENABLE_LOCAL_MODEL` | no | Set to `1` to offer `asc_summarize_on_device` when Apple Intelligence is available. Uses a fresh session for each excerpt, and the excerpt never leaves the Mac. |

The local HTTP host has its own variables; see [Optional local HTTP transport](#optional-local-http-transport).

Credentials are read on the first tool call, not at startup, so the server starts (and
lists its tools) without them; a call made with them missing returns an error naming the
variables.

#### Key role and JWT audience

- **The API key needs a role that can read Xcode Cloud.** Use a **Team key** with
  **Developer**, **App Manager**, or **Admin** access. A key scoped only to
  Finance / Sales / Customer Support / Marketing gets `403 FORBIDDEN` on the `ci*`
  endpoints (`/v1/ciProducts`, …) even though App Store metadata calls succeed.
- **The report tools need roles of their own.** Analytics reports need **Admin**,
  **Finance**, or **Sales and Reports** (creating a report request needs Admin); sales
  reports need a Team key with **Finance** or **Sales and Reports**; finance reports
  need a Team key with **Finance**. A Developer or App Manager key gets `403` on them,
  and the error names the role.
- **The signed JWT must carry `aud: "appstoreconnect-v1"`.** `AppStoreConnectKit`
  sets this for you (`JWTGenerator`), along with ES256 signing and a ≤20-minute
  lifetime — the values Apple requires. If you mint tokens yourself for the raw
  `get` client, a missing or wrong `aud` is the usual cause of a `401` with an
  `NOT_AUTHORIZED` / `no valid 'aud'` detail.

### Tools

**Xcode Cloud**

| Tool | Arguments | Returns |
|---|---|---|
| `asc_ci_list_products` | `app_id?` | Xcode Cloud products |
| `asc_ci_list_workflows` | `product_id` | workflows for a product |
| `asc_ci_list_build_runs` | `workflow_id`, `limit?`, `failed_only?` | recent build runs, newest first; `failed_only` over-fetches and returns only `FAILED`/`ERRORED`/`INVALID` runs |
| `asc_ci_list_test_plans` | `workflow_id` | the test plans the workflow runs, flattened from its `TEST` actions (scheme, selection kind, test-plan names) |
| `asc_ci_get_build_run` | `build_run_id` | the run + its actions with issue counts, plus `durationSeconds` for the run and each action |
| `asc_ci_get_issues` | `build_action_id` | errors / warnings / analyzer findings (file + line) |
| `asc_ci_get_test_results` | `build_action_id` | test results |
| `asc_ci_get_artifacts` | `build_action_id` | log bundle / xcresult / product download URLs |
| `asc_ci_failure_report` | `build_run_id`, `workflow_name?` | **one aggregated payload**: every failed action's issues, failed tests, and artifacts, with run + action `durationSeconds` (a value near Xcode Cloud's 120-minute ceiling means a timeout) |
| `asc_ci_failure_report_with_logs` | `build_run_id`, `workflow_name?` | `asc_ci_failure_report` plus each failed action's **text logs downloaded and parsed** into structured findings (compiler / linker / code-signing errors, test failures, with file + line). Zipped `LOG_BUNDLE` artifacts are expanded in-process so custom CI-script output (`ci_post_xcodebuild.sh`, …) is parsed too; genuinely binary artifacts (`xcresult`) are listed under `skippedArtifacts` |
| `asc_ci_latest_failure` | `app_id?` / `product_id?` / `workflow_id?` (one required) | **triage shortcut**: resolves the scope, finds the most recent failed build run, and returns its `asc_ci_failure_report` payload plus the chosen `workflow` + `build_run_id`. Collapses the products → workflows → build runs → run → issues walk into one call; returns `{"found": false}` when nothing has failed |
| `asc_ci_analyze_log` | `text?` **or** `download_url?` | parse raw CI log text (or a downloaded text artifact / zipped log bundle) into structured findings by kind |
| `asc_submission_status` | `bundle_id` | diagnose where the latest App Store version stands in review: version state (`REJECTED`, `METADATA_REJECTED`, `INVALID_BINARY`, `WAITING_FOR_REVIEW`, …), review-submission state, per-item outcomes, whether the developer must act, and a plain-language next step |

**App Store & TestFlight**

| Tool | Arguments | Returns |
|---|---|---|
| `asc_list_apps` | `bundle_id?`, `name?`, `limit?` | the apps this key can see, with app id, bundle id, name, SKU, primary locale — **the discovery entry point**: every other app tool needs an id |
| `asc_list_app_store_versions` | `app_id?` / `bundle_id?`, `platform?`, `limit?` | App Store versions newest first: version string, platform, review state, release type |
| `asc_get_version_metadata` | `version_id`, `limit?` | per-locale store listing text: description, keywords, what's new, promotional text, URLs |
| `asc_list_builds` | `app_id?` / `bundle_id?`, `version?`, `pre_release_version?`, `processing_state?`, `limit?` | uploaded builds newest first: processing state, upload/expiry dates, minimum OS, `buildAudienceType`, export-compliance answer |
| `asc_testflight_build_status` | `app_id?` / `bundle_id?`, `version?` | why a build is (or isn't) available to testers: the build plus its internal/external beta states and per-locale "What to Test" notes, in one call |
| `asc_list_beta_groups` | `app_id?` / `bundle_id?`, `limit?` | TestFlight groups: internal vs external, public link + cap, feedback enabled, auto-add-builds |
| `asc_list_beta_testers` | `beta_group_id`, `limit?` | testers in a group, with invite type and state |
| `asc_list_beta_feedback` | `app_id?` / `bundle_id?`, `kind?` (`crash` \| `screenshot`), `build_id?`, `device_model?`, `os_version?`, `limit?` | TestFlight tester feedback newest first — crash submissions with device state, or screenshots with the tester's comment and image URLs. A crash item's `id` is what `asc_get_beta_crash_log` takes |
| `asc_list_customer_reviews` | `app_id?` / `bundle_id?`, `rating?`, `territory?`, `limit?` | App Store reviews newest first, filterable by star rating and storefront |
| `asc_list_in_app_purchases` | `app_id?` / `bundle_id?`, `type?`, `state?`, `limit?` | consumables, non-consumables, and non-renewing subscriptions with product id, type, and review state; filter `state` (e.g. `REJECTED`, `DEVELOPER_ACTION_NEEDED`) to find what blocks a submission |
| `asc_list_subscriptions` | `app_id?` / `bundle_id?`, `state?` | auto-renewable subscriptions by group, each group ordered from the highest level of service down; one request plus one per group |
| `asc_list_diagnostic_signatures` | `build_id?` / `app_id?` / `bundle_id?`, `diagnostic_type?` (`HANGS` \| `LAUNCHES` \| `DISK_WRITES`), `limit?` | hang, slow-launch and disk-write signatures real devices reported against a build (crashes come from TestFlight feedback, below), with `weight` and a regression insight. Given only the app, it reads the build live on the App Store, else the newest one approved for external TestFlight testing, else the newest processed build, and names it under `build`; `{"available": false}` when Apple holds no diagnostics for that build |
| `asc_get_diagnostic_logs` | `signature_id`, `limit?`, `max_frames?` | the call stacks behind a signature, **reduced to the frames Apple blames** — symbol, binary, file + line where symbolicated — with each report's app/OS version and device. `totalFrames` says how much was elided |
| `asc_get_beta_crash_log` | `feedback_id` | the symbolicated crash log attached to a TestFlight crash submission; `{"available": false}` with a note when Apple holds no log for it (still attaching, or never attached) |
| `asc_perf_power_metrics` | `app_id?` / `bundle_id?`, `metric_type?`, `platform?`, `device_type?`, `raw?` | launch time, hang rate, memory, disk, battery from real devices: Apple's flagged regressions plus the newest measurement per percentile, with unit and goal band. `raw` returns the unreduced payload |
| `asc_phased_release_status` | `version_id?` / `app_id?` / `bundle_id?` | staged-rollout state, which day of Apple's fixed 7-day schedule it is on, and the share of users that reaches; `{"configured": false}` with a note when the version has no phased release |
| `asc_review_details` | `app_id?` / `bundle_id?`, `version_id?` | what App Review and Beta App Review were told: contact, whether a demo account is required and its username, reviewer notes. Passwords are never returned |
| `asc_list_app_infos` | `app_id?` / `bundle_id?`, `limit?` | the app-level listing records and their state — reviewed separately from a version, so an app can be `METADATA_REJECTED` while the version looks fine — plus computed age ratings |
| `asc_signing_assets` | `within_days?`, `limit?` | certificates and profiles with expiry dates, flagging the expired, the soon-to-expire, and profiles Apple marked `INVALID`. The usual cause of "it signed last week and fails today" |
| `asc_list_analytics_reports` | `app_id?` / `bundle_id?`, `category?`, `limit?` | the analytics report requests configured for an app and the reports under them. An empty list means nobody has created a request yet |
| `asc_get_analytics_report` | `app_id?` / `bundle_id?`, `report_name?`, `category?`, `granularity?`, `processing_date?`, `max_rows?` | one report's data: walks request → report → newest instance → segment, inflates the gzipped CSV, and returns columns, capped rows, and the true row count |
| `asc_sales_report` | `report_date`, `vendor_number?`, `frequency?`, `report_type?`, `report_sub_type?`, `version?`, `max_rows?` | a Sales and Trends report as a bounded table. Vendor number comes from the argument or `$ASC_VENDOR_NUMBER`. **Needs a Finance/Sales-role key**, not the Team key the `ci*` tools want |
| `asc_finance_report` | `report_date` (fiscal `YYYY-MM`), `vendor_number?`, `report_type?` (`FINANCIAL` \| `FINANCE_DETAIL`), `region_code?`, `max_rows?` | a Payments and Financial Reports month as a bounded table; `region_code` defaults to all regions (`ZZ`, or `Z1` for `FINANCE_DETAIL`). Returns `found: false` until the fiscal month closes. Needs a key with access to Payments and Financial Reports |
| `asc_rate_limit_status` | — | this key's hourly rate-limit position before you start a broad scan |
| `asc_api_get` | `path`, `query?` | **escape hatch**: any authenticated `GET` against `/v1/…` or `/v2/…`, returned verbatim — appInfos, prices, in-app purchases, subscriptions, users, devices, certificates, and anything Apple ships next. Read-only by construction; a `links.next` URL can be pasted straight back as `path`. `query` is a JSON object such as `{"limit":5,"fields[apps]":["name","bundleId"]}` (arrays join with commas), a string holding one, or a query string; its keys win over the same keys inline |

Every app-scoped tool accepts **either** `app_id` **or** `bundle_id` (the bundle id
costs one lookup the first time it's seen; the answer is cached for the life of the
server). Every tool above is advertised with MCP's `readOnlyHint`, so
a host can auto-approve them instead of prompting once per lookup during an
investigation.

<a id="writes-opt-in"></a>
**Writes (opt-in)**

The tools above only read. The ones below change something in App Store Connect and
are advertised **only** when `ASC_ENABLE_WRITES=1` is set in the server's environment
— so a default deployment keeps a catalog that is read-only end to end, and an
operator opts in deliberately. Calling one while it is disabled returns a message
naming the variable rather than "unknown tool".

| Tool | Arguments | Does |
|---|---|---|
| `asc_ci_start_build` | `workflow_id`, `git_reference_id?`, `clean?` | starts a real Xcode Cloud build (consumes compute minutes) |
| `asc_ci_rerun_build` | `build_run_id`, `clean?` | re-runs a build run, reusing its workflow **and git reference**, so the retry builds the same commit |
| `asc_update_whats_new` | `bundle_id`, `locale`, `text` | sets the release notes for one locale on the editable version; fails when there is none, e.g. while it is `IN_REVIEW` |
| `asc_update_version_localization` | `bundle_id`, `locale`, `description?`, `keywords?`, `promotional_text?` | updates description/keywords/promotional text for one locale on the editable version — only the fields passed are changed. `description`/`keywords` need an editable version; `promotional_text` alone goes to the live version when there is none |
| `asc_update_app_info_localization` | `bundle_id`, `locale`, `name?`, `subtitle?` | updates the app name/subtitle for one locale at the app-info level — app-wide, not version-scoped; needs an editable app info, so it fails on an app with only a live one, or while in review |
| `asc_submit_for_review` | `bundle_id`, `build_id` or `use_attached_build`, `version_string?`, `automatic_release?`, `phased_release?` | **submits the app to App Review** — irreversible and public. Exactly one of `build_id` (attach that processed build) and `use_attached_build: true` (submit the one already attached) is required. `phased_release` does not release by itself: without `automatic_release` someone releases the approved version by hand. Takes the version not yet submitted or handed back by review, creating one when every other is live or replaced; fails while one is in review |
| `asc_create_analytics_report_request` | `app_id?` / `bundle_id?`, `access_type?` | creates the analytics report request that makes `asc_get_analytics_report` return anything |
| `asc_respond_to_review` | `review_id`, `text` | **posts a public reply** to a customer review, replacing any earlier reply; Apple screens it first, so it starts `PENDING_PUBLISH` |
| `asc_add_build_to_beta_group` | `beta_group_id`, `build_id` | makes a build available to a TestFlight group; external groups still need beta app review |
| `asc_invite_beta_tester` | `email`, `beta_group_id`, `first_name?`, `last_name?` | adds a tester to a group — **sends them a TestFlight invitation email** |

**Structured output.** The aggregating tools — `asc_ci_failure_report`,
`asc_ci_failure_report_with_logs`, `asc_ci_latest_failure`, `asc_submission_status`,
and `asc_rate_limit_status` — advertise an MCP `outputSchema` and return their payload
as `structuredContent` alongside the usual JSON text block, so a host can validate the
result and address fields directly. The other tools return text only: their payloads
are Apple's list envelopes, whose shape follows Apple rather than this package.

**Performance.** One API client is shared for the life of the server process, so the
signed JWT is reused (re-signed only near expiry), bundle-id lookups are cached, and
the rate-limit position carries across calls — `asc_rate_limit_status` answers from
the last response's header when it's under a minute old instead of spending a request.
Tool results are compact JSON (sorted keys, no indentation): the reader is a model,
and whitespace on a nested failure report is tokens the host pays for.

The server does no analysis of its own beyond normalization (`CIFailureReport`, `CILatestFailure`, `CILogParser`, `AppStoreSubmissionService`) — the calling agent reasons over the data. When a response leaves the App Store Connect hourly rate limit within 10 points of its throttle threshold, an extra text block is appended warning that further calls may stall.

Each tool is one `ToolSpec` that carries both its JSON Schema and its handler, so the
advertised catalog and the dispatcher cannot drift apart; adding a tool means adding
one spec to the relevant list (`CITools`, `AppStoreTools`, `DiagnosticsTools`,
`ReviewTools`, `ReportingTools`, or `WriteTools`), which `CITools.specs` concatenates.

### Resources

The same data is addressable as MCP resources, so a host can attach it to a
conversation without the model spending a tool call — in Claude Code, `@`-mention it
(e.g. `@app-store-connect:asc://apps`). Each resource reads through the read-only tool
named beside it and returns that tool's JSON.

| URI | Tool |
|---|---|
| `asc://apps` | `asc_list_apps` |
| `asc://signing-assets` | `asc_signing_assets` |
| `asc://rate-limit` | `asc_rate_limit_status` |
| `asc://apps/{app_id}/ci/latest-failure` | `asc_ci_latest_failure` |
| `asc://apps/{app_id}/versions` | `asc_list_app_store_versions` |
| `asc://apps/{app_id}/builds` | `asc_list_builds` |
| `asc://bundles/{bundle_id}/submission-status` | `asc_submission_status` |
| `asc://bundles/{bundle_id}/testflight` | `asc_testflight_build_status` |
| `asc://ci/build-runs/{build_run_id}/failure-report` | `asc_ci_failure_report` |

The first three are listed by `resources/list`; the rest are templates
(`resources/templates/list`).

**A note on "failed":** `failed_only` and `asc_ci_latest_failure` treat a *run* as
failed when its `completionStatus` is `FAILED`, `ERRORED`, or `INVALID` — a run
someone canceled by hand is not a red build. The failure reports additionally collect
`CANCELED` *actions*, because Xcode Cloud cancels an action's siblings when one
breaks and those still carry the issues that explain it.

### Prompts

Each prompt expands to a step-by-step plan naming the tools to call and how to read
their output. They reference read-only tools only.

| Prompt | Arguments | Walks through |
|---|---|---|
| `triage_ci_failure` | `bundle_id?` / `app_id?` / `build_run_id?` | latest failed Xcode Cloud run → parsed logs → root cause with file:line, timeout and signing checks |
| `diagnose_review` | `bundle_id` | submission status → app-info / review-detail / metadata checks → next step |
| `testflight_availability` | `bundle_id`, `version?` | build processing, export compliance, beta review, group setup — internal vs external |
| `investigate_crashes` | `bundle_id`, `build_id?` | TestFlight crash logs, then hang / launch / disk-write signatures and their stacks |
| `release_health` | `bundle_id` | versions, review, phased rollout, builds, signing expiry, recent reviews → one table |

### Claude Code skill

[`plugins/app-store-connect/skills/app-store-connect/SKILL.md`](plugins/app-store-connect/skills/app-store-connect/SKILL.md) is a richer
version of the same playbooks for Claude Code, including what 401 / 403 mean and when
to stop drilling. `scripts/install-mcp.sh` offers to install it; by hand:

```bash
mkdir -p ~/.claude/skills/app-store-connect
cp plugins/app-store-connect/skills/app-store-connect/SKILL.md ~/.claude/skills/app-store-connect/
```

Or copy it into a project's `.claude/skills/` to share it with the team.

### Run it

```bash
swift build -c release
export ASC_KEY_ID=… ASC_ISSUER_ID=… ASC_PRIVATE_KEY_PATH=/path/AuthKey_XXXX.p8
./.build/release/app-store-connect-mcp
```

### Register with a client

Run `scripts/install-mcp.sh` to detect whichever of Claude Code, Claude Desktop,
Codex CLI, Cursor, and Windsurf you have installed and register the server with
each, one confirmation prompt per client. It merges into each client's existing
config (other servers are untouched) and never runs on its own — not from
`brew install`, not from `swift build`, only when you invoke it:

```bash
scripts/install-mcp.sh
```

Registration is user-wide, available across projects (Claude Code uses `--scope user`).
The installer prefers `--binary`, otherwise it uses the executable on `PATH`, including Homebrew.

Or register by hand — all four clients below point `command` at the binary
Homebrew already put on your `PATH`; run `which app-store-connect-mcp` first and
use that absolute path if a client doesn't inherit your shell's `PATH` (GUI apps
often don't).

#### Claude Code

```bash
claude mcp add --scope user app-store-connect \
  --env ASC_KEY_ID=… \
  --env ASC_ISSUER_ID=… \
  --env ASC_PRIVATE_KEY_PATH=/absolute/path/AuthKey_XXXX.p8 \
  -- $(which app-store-connect-mcp)
```

This writes to `~/.claude.json` (use `--scope project` to write `.mcp.json` in the
repo instead, or `--scope local` for a project-local entry only you see).

#### Claude Desktop

Add to `claude_desktop_config.json` (Settings → Developer → Edit Config):

```json
{
  "mcpServers": {
    "app-store-connect": {
      "command": "/opt/homebrew/bin/app-store-connect-mcp",
      "env": {
        "ASC_KEY_ID": "…",
        "ASC_ISSUER_ID": "…",
        "ASC_PRIVATE_KEY_PATH": "/absolute/path/AuthKey_XXXX.p8"
      }
    }
  }
}
```

#### Codex CLI

Add to `~/.codex/config.toml`:

```toml
[mcp_servers.app-store-connect]
command = "/opt/homebrew/bin/app-store-connect-mcp"

[mcp_servers.app-store-connect.env]
ASC_KEY_ID = "…"
ASC_ISSUER_ID = "…"
ASC_PRIVATE_KEY_PATH = "/absolute/path/AuthKey_XXXX.p8"
```

Or via the CLI: `codex mcp add app-store-connect -- /opt/homebrew/bin/app-store-connect-mcp`.

#### Cursor

Add to `.cursor/mcp.json` (project) or `~/.cursor/mcp.json` (global):

```json
{
  "mcpServers": {
    "app-store-connect": {
      "command": "/opt/homebrew/bin/app-store-connect-mcp",
      "env": {
        "ASC_KEY_ID": "…",
        "ASC_ISSUER_ID": "…",
        "ASC_PRIVATE_KEY_PATH": "/absolute/path/AuthKey_XXXX.p8"
      }
    }
  }
}
```

#### Windsurf

Add to `~/.codeium/windsurf/mcp_config.json` (Windsurf Settings → MCP Servers → View
raw config):

```json
{
  "mcpServers": {
    "app-store-connect": {
      "command": "/opt/homebrew/bin/app-store-connect-mcp",
      "env": {
        "ASC_KEY_ID": "…",
        "ASC_ISSUER_ID": "…",
        "ASC_PRIVATE_KEY_PATH": "/absolute/path/AuthKey_XXXX.p8"
      }
    }
  }
}
```

> `/opt/homebrew/bin` is the default Homebrew prefix on Apple Silicon; Intel Macs and
> Linuxbrew use `/usr/local/bin` and `/home/linuxbrew/.linuxbrew/bin` respectively —
> confirm with `which app-store-connect-mcp`.

### Optional local HTTP transport

Set `ASC_HTTP_PORT` (1024–65535) to replace stdio with a stateless MCP 2026-07-28
listener at `http://127.0.0.1:<port>/mcp`. It serves only that revision, so a client that
still connects with `initialize` (MCP 2025-11-25 and earlier) must use stdio. Use a
dedicated read-only Apple key. Writes, polling and model tools must be disabled, and the
server refuses to start otherwise. Keep this listener on the local machine. It uses
cleartext loopback HTTP and is intended for a single trusted user.

Configure an existing OAuth authorization server with the following environment variables.

- `ASC_OAUTH_ISSUER` is its HTTPS issuer identifier.
- `ASC_OAUTH_INTROSPECTION_URL` is its HTTPS RFC 7662 endpoint.
- `ASC_OAUTH_INTROSPECTION_BASIC` holds the base64-encoded client credentials for HTTP Basic authentication. Treat it as a secret.
- `ASC_OAUTH_SUBJECT` selects the only authorized subject.

Introspection must return an active token with matching issuer and subject,
a future Unix expiration, the exact listener URL as an audience and the
`asc.read` scope. This grants access to **all reads available to the Apple key**,
including raw GET requests. Clients can discover the issuer through
`/.well-known/oauth-protected-resource/mcp`. The server does not issue tokens.

The public server card at `/mcp/server-card` describes the local endpoint,
version and supported protocol. It omits account data, credentials and tool results.

The listener closes a connection that has not sent a complete request within 30 seconds,
holds at most 64 connections, and refuses a request body over 4 MiB. A tool call that
runs longer than 30 seconds is not cut short. `python3 scripts/smoke-http.py <binary>`
checks the card, the metadata, the bearer challenge, and the origin and path checks.

### Troubleshooting

| Symptom | Cause |
|---|---|
| `Missing App Store Connect credentials` | `ASC_KEY_ID` / `ASC_ISSUER_ID` / a key variable aren't set **in the client's config** — GUI apps don't inherit your shell environment. `ASC_PRIVATE_KEY_PATH` must be absolute and readable. |
| `401` / `NOT_AUTHORIZED` | Key id and issuer id don't belong together, the key was revoked, or the `.p8` isn't the one for that key id. |
| `403 FORBIDDEN` on `asc_ci_*` only | The key's role can't read Xcode Cloud. Use a Team key with Developer, App Manager, or Admin. |
| `403` on `asc_sales_report` only | Sales reports need a Team key with Finance or Sales and Reports. |
| `403` on `asc_finance_report` only | Finance reports need a Team key with Finance; Sales and Reports cannot read them. |
| `403` on the analytics tools only | Analytics reports need Admin, Finance, or Sales and Reports. |
| Server doesn't start from a GUI client | `command` isn't an absolute path. Use the output of `which app-store-connect-mcp`. |
| `Argument 'x' must be …` | The host sent an argument with the wrong JSON type (for example `limit: "five"` or `failed_only: 1`). The tool refuses rather than run unfiltered; a numeric string for an integer, a number for an id, and `"true"`/`"false"` for a boolean are accepted. |
| Write tool answers "set ASC_ENABLE_WRITES" | Working as intended — writes are opt-in. |
| Calls slow down and a ⚠️ rate-limit block appears | The key is near Apple's hourly limit; requests pause at 90%. Narrow the investigation or wait. |

Check the binary by hand: `app-store-connect-mcp --version`, or run
`python3 scripts/smoke-mcp.py /absolute/path/app-store-connect-mcp` to exercise both
modern discovery and the legacy handshake, as CI does.

## Development

```bash
swift build
swift test --enable-code-coverage --no-parallel
MIN_LINE_COVERAGE=88 scripts/coverage-gate.sh
xcrun swift-format lint --recursive --strict --configuration .swift-format Sources Tests
python3 scripts/check-plugin.py
```

CI runs all five on macOS, plus the downstream consumer check
(`python3 scripts/check-package-consumer.py`), the stdio and HTTP smoke tests
(`python3 scripts/smoke-mcp.py <binary>`, `python3 scripts/smoke-http.py <binary>`), a
release build of the universal macOS binary checked by `scripts/check-macos-binary.sh`
(it must link only system libraries), and a Linux build, test and static release build
(`swift:6.3-noble`). Run the tests with `--no-parallel`: the MCP tool tests share one
mock response queue.

Build the documentation locally:

```bash
swift package --allow-writing-to-directory ./docs generate-documentation \
    --target AppStoreConnectKit --disable-indexing \
    --transform-for-static-hosting --hosting-base-path app-store-connect-mcp \
    --output-path ./docs
```

### Coverage

CI runs `scripts/coverage-gate.sh` after the macOS test job and **fails the build if
line coverage drops below the floor** (`MIN_LINE_COVERAGE`, currently `88`; actual is
~90%). Run it locally the same way:

```bash
swift test --enable-code-coverage --no-parallel
MIN_LINE_COVERAGE=88 scripts/coverage-gate.sh
```

Raise the floor as coverage climbs; don't lower it without a deliberate reason.

## Releasing

Releases are tag-driven. First set `ASCMCPVersion.current` and the plugin's
`plugin.json` `version` to the release version; then push a bare-SemVer tag (no `v`
prefix) on `main`:

```bash
git tag 0.5.0
git push origin 0.5.0
```

`.github/workflows/release.yml` then builds and smoke-tests the `app-store-connect-mcp`
binaries (macOS universal + Linux), stamps the version, generates notes from the merged
pull requests, and publishes a GitHub Release with the artifacts and checksums. See
[guides/development.md](guides/development.md#releasing) for the full checklist.

## License

MIT — see [LICENSE](LICENSE).

See also the [privacy policy](guides/privacy.md) and [terms of service](guides/terms.md).
