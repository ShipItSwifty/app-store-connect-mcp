# app-store-connect-mcp — working notes

A Swift package with three products: `AppStoreConnectKit` (the reusable client,
macOS + Linux), `AppStoreConnectUploadKit` (macOS-only IPA upload), and the
`app-store-connect-mcp` executable (an MCP server over the Xcode Cloud read API).
`AppStoreConnectKit` is consumed by ShipItSwifty, so its public API is real API.

## Toolchain

`swift-tools-version: 6.3`, language mode 6, macOS 26+. Both CI legs (the `macos-26`
runner and the `swift:6.3-noble` container) are on 6.3.3, so the manifest's floor and
CI's toolchain are the same version — bumping tools-version past what the Linux
container image provides breaks the build at manifest-parse time, before any
diagnostic you'd recognise.

**The macOS floor is 26 for the whole package, on purpose.** The MCP SDK's graph
(swift-nio `ByteBuffer`, swift-collections `Deque`) uses `Span`; built for an older macOS,
the binary links `@rpath/libswiftCompatibilitySpan.dylib`, which only the build machine's
toolchain provides, so the Homebrew binary would not launch. `scripts/check-macos-binary.sh`
fails CI and the release when the binary links anything outside `/usr/lib` and `/System`.

## Conventions

- **Commit straight to `main`**; no feature branches for routine work.

## Commits, PR titles and releases

- **Every commit subject and PR title is a Conventional Commit**: `type: summary` or
  `type(scope): summary`, with `!` before the colon for a breaking change. This applies to commits
  pushed straight to `main` too. The `Commit Messages` workflow fails anything else; check locally with
  `scripts/check-commit-messages.sh "fix: summary"`.
- **Types.** `feat` (new behavior, minor version), `fix` and `perf` (patch), `deps` (dependency
  updates, patch; Dependabot uses it) and `revert` are released. `docs`, `chore`, `ci`, `build`,
  `test`, `refactor` and `style` release nothing on their own. Before 1.0.0 a breaking change bumps
  the minor version.
- **Release Please does the releasing.** It keeps a release PR open with the next version; merging
  that PR tags it and publishes the binaries. Do not edit version numbers, push tags or open a
  version PR by hand, and do not update version numbers in docs for a release.
- **Tags and versions are bare SemVer**, never with a `v` prefix.
- **No `CHANGELOG.md`.** Notes are on each GitHub release.

## Checks before pushing

```bash
swift build
swift test --enable-code-coverage --no-parallel
MIN_LINE_COVERAGE=88 scripts/coverage-gate.sh
xcrun swift-format lint --recursive --strict --configuration .swift-format Sources Tests
python3 scripts/check-plugin.py
```

CI runs all five plus the downstream consumer check, the stdio and HTTP smoke tests
(`scripts/smoke-mcp.py`, `scripts/smoke-http.py`), a universal macOS release build
checked by `scripts/check-macos-binary.sh`, and a Linux build, test and static release
build. The coverage floor is a ratchet: raise it as coverage climbs, don't lower it
without a reason.

## Errors and other public types that grow

ShipItSwifty and other consumers must keep working when a release adds a case or a type.

- **Every error type a library throws conforms to `AppStoreConnectError`**, internal ones that can
  escape included. `AppStoreConnectErrorTests` reads the sources and fails on one that does not.
  Catch the protocol, not a list of types, wherever errors are reported (`Entry.swift`).
- **A set of values that may grow is a string-backed struct with static members**
  (`ASCReleasePhase`), with a stable `rawValue` and a separate `description` for people. A public
  error enum is `@nonexhaustive(warn)`, so a consumer's `switch` is told to add `@unknown default`.
- **`ASCError.apiError` is only for an answer received over HTTP**, with its real status. When the
  store's state or a missing record is what stands in the way, throw `invalidConfiguration`.
- **An error thrown by a caller's closure leaves unchanged**, never wrapped.
- `scripts/check-package-consumer.py` compiles and runs the bridge a consumer writes, with
  warnings as errors. Change it only on purpose: consumers have that code.

## Things that will bite you

- **App Store Connect is camelCase on the wire, in both directions.** The client
  deliberately uses a plain `JSONDecoder`/`JSONEncoder` with *no* key strategy. A
  `.convertToSnakeCase` encoder silently broke every write for several releases —
  Apple answers a malformed body by ignoring the attribute, not by erroring.
  `RequestEncodingTests` asserts outgoing bodies; keep it that way when adding writes.
- **`GET /v1/reviewSubmissions` rejects `sort`** with a 400 (`PARAMETER_ERROR.ILLEGAL`).
  Fetch a page and order client-side. `/v1/builds` *does* support `sort`.
- **List endpoints are paged.** Use `getAll(_:query:limit:)`, not `get`, for anything
  that returns a collection, or you silently truncate at one page.
- **The `ci*` endpoints need a Team key** with Developer / App Manager / Admin access;
  finance/sales-only keys get 403 on them while metadata calls still succeed.
- **jwt-kit is `.upToNextMajor(from: "5.7.1")`; swift-crypto is `from: "5.1.1"`.** Both
  float within their major (`Package.resolved` has the versions CI builds). swift-crypto
  was held below 5.0.0 until jwt-kit and apple/swift-certificates accepted 5.x; if a
  bump fails to resolve, check those two before touching the pin.
- **MCP Swift SDK 1.x** supplies both stateless and legacy protocol support.
  Keep the wire tests and experimental capability decoding tests passing on upgrades.
- **`betaGroups.publicLink` is a URL string, not a Bool.** It was modelled as `Bool`
  and threw `typeMismatch` for every group with a public link enabled. Apple's
  attribute types are worth checking against the docs JSON
  (`developer.apple.com/tutorials/data/documentation/appstoreconnectapi/<resource>/attributes-data.dictionary.json`)
  rather than guessed from the name.
- **`/v1/apps/{id}/builds` rejects `sort`; `/v1/builds?filter[app]=` accepts it.** The
  nested collection has no defined order, so `builds(appID:)` goes through the flat one.
- **`/v1/certificates` and `/v1/profiles` reject `sort=expirationDate`** with a 400 (the
  documented certificate sorts are `displayName`, `certificateType`, `serialNumber`, `id`).
  `certificates(limit:)` sends no sort and orders by expiry client-side.
  Apple's OpenAPI spec (`app-store-connect-openapi-specification.zip` on
  developer.apple.com) lists every endpoint's allowed `sort`/`filter` values; check a new
  query against it rather than guessing.
- **Unset to-one relationships answer `200` with `"data": null`**, not a 404 (a version
  with no phased release, no review detail, a crash submission with no log). Read them
  with `getToOne`/`optionalResource`, which return `nil`; `ASCResponse` keeps `data`
  required for resources read by id.
- **Some endpoints refuse `Accept: application/json` with a 406.** `perfPowerMetrics`
  wants `application/vnd.apple.xcode-metrics+json`, `diagnosticSignatures/{id}/logs`
  wants `application/vnd.apple.diagnostic-logs+json`, and `salesReports`/`financeReports`
  answer `application/a-gzip`. `AppStoreConnectClient.acceptedMediaType(forPath:)` picks
  the header from the path, so `asc_api_get` and pagination get it too.
- **Report endpoints need their own key roles**, like the `ci*` ones: analytics needs
  Admin, Finance, or Sales and Reports (creating a request needs Admin); sales reports a
  Team key with Finance or Sales and Reports; finance reports a Team key with Finance.
  `AccessRequirement` holds the wording appended to their 403s.
- **`GET /v1/builds/{id}/diagnosticSignatures` answers 404 for a build Apple holds no
  diagnostics for.** The tool reports that as `available: false`, names the build it
  picked, and prefers the build live on the App Store over the newest upload.
- **Retries are on by default** (`TransientRetryPolicy`: 429 + 5xx, `Retry-After`
  honoured, `GET`-only for 5xx). Test helpers pass `.disabled` — a retry would eat the
  next queued mock response and add real backoff sleeps to the suite.
- **`diagnosticSignatures/{id}/logs` and `perfPowerMetrics` are not JSON:API.** They
  answer with `{"version":…,"productData":[…]}`, not `{"data":…}`, and both are far
  too large to hand an agent verbatim — each has a normalized summary beside it.
- **Gzip needs its trailer checked.** A corrupt member inflates to a *partial* buffer
  rather than failing, so `Gzip` verifies CRC32 and length; without that a truncated
  sales report would read as a short one.
- **Apple `.p8` keys don't parse through swift-asn1 1.x.** `JWTGenerator` falls back
  to scanning the DER for the private scalar; don't "simplify" that away.
- **`unzip`'s `*` matches `/`.** `Payload/*.app/Info.plist` also selects nested watch apps and App
  Clips, whose plists then run together; `IPAUploadService` excludes `Payload/*/*/Info.plist`.
  `IPAUploadFlowTests` reads real archives through the real tools: keep archive tests unmocked.
- **App Store Connect lists a build under its own spelling of the version**: no leading zeros, and
  `X.Y` or `X.Y.0`, whichever was uploaded first. Compare with `VersionNumber`, not with
  `filter[version]` or string equality.
- **Nothing that can fail belongs after `altool` succeeds** unless it throws
  `ASCUploadedBuildError`. A plain failure there makes a caller upload the same build twice.
- **`filter[bundleId]` is not documented as exact.** Resolve an app with `appID(bundleID:)` or
  `apps(bundleID:)`, which compare the result; never take the first app of a raw response.
- **Every request goes through `session.cancellationSafeData(for:)`.** On Linux, cancelling
  `data(for:)` blocks on the work queue under the task's status lock and deadlocks a request
  cancelled as it completes; an `onCancel` never calls `task.cancel()` directly. A caller's
  session there needs a serial delegate queue: a concurrent one lets Foundation complete a
  task twice and trap, which the helper cannot prevent (the `session` docs say so).
- **The token goes only to the API origin; downloads start only at URLs a response returned.**
  `buildRequest(url:…)` refuses a URL off the base URL's scheme, host and port (a foreign
  `links.next` throws; Apple's own origin behind a proxy `serverURL` is re-anchored), and each
  request's `RedirectGuard` stops a redirect off that origin: swift-corelibs-foundation copies
  `Authorization` onto a redirect to any host. On Linux the guard sits in a per-request
  `CancellableRedirectGate`, because corelibs traps if a redirect is answered after `cancel()`.
  Downloads go through `download(from:maxBytes:)`: `https` only, starting at a URL `decode`
  recorded exactly from a `DownloadURLSource` (artifact `downloadUrl`, segment `url`; newest
  1,000 kept for the life of the client), redirected only to an `https` host name. A test that
  downloads returns its URL from a mocked list response first (`artifactsNaming`).

## Layout

- `Sources/AppStoreConnectKit/` — client, auth, rate limiting, CI read API, services.
  `Models/WireResources.swift` holds the decoding shapes shared by more than one
  service; per-service request bodies stay private to that file.
- `Sources/AppStoreConnectMCPServer/Tools/` — `ToolSpec` (schema + handler in one
  value) and `CITools.specs`, the single list the server advertises and dispatches.
  `CITools.specs(writesEnabled:)` concatenates `ciSpecs`, `AppStoreTools`,
  `DiagnosticsTools`, `ReviewTools`, `ReportingTools` and — only when
  `ASC_ENABLE_WRITES` is set — `WriteTools`. Several files, still one catalog and no
  separate `switch` to update. Adding a tool means adding one spec.
- **`outputSchema` is a contract.** A tool with one (`ToolSpec.outputSchema`, schemas in
  `Tools/OutputSchemas.swift`) gets its JSON copied into `structuredContent`, and hosts
  that validate will reject a result that doesn't match. Change the model, change the
  schema: `StructuredOutputTests`' `schemaViolations` runs over the mocked report tests.
  Only non-optional stored properties may be `required` (nil optionals are omitted).
- `Sources/AppStoreConnectMCPServer/Resources/ServerResources.swift` — MCP resources.
  Each `ResourceSpec` names a URI (template) and the read-only tool that serves it; URI
  placeholders are that tool's argument names. `ServerResourcesTests` fails if a
  resource points at a missing or write tool, or leaves a required argument unbound.
- `Sources/AppStoreConnectMCPServer/Prompts/ServerPrompts.swift` — `ServerInstructions`
  (the `initialize` instructions) and `ServerPrompts` (MCP prompts, one `PromptSpec`
  each). `ServerPromptsTests` fails if either names a tool the catalog doesn't
  advertise, or a prompt names a write tool — rename a tool and they must follow.
- `plugins/app-store-connect/skills/app-store-connect/SKILL.md` — the Claude Code skill; same playbooks as the
  prompts, in more depth. Keep the two in step when a workflow changes.
- **Tool arguments are read strictly** (`ToolArguments`). A value present with the wrong
  JSON type throws, naming the argument, instead of reading as absent: a dropped filter
  runs the tool unfiltered, as `asc_api_get` once did with an object `query`. Only a
  numeric string for an integer, an integral number for a string, and `"true"`/`"false"`
  for a boolean are coerced; `null` and `""` mean "not provided". A new argument shape
  is a new `ToolArgument.Kind` with its own schema, like `queryParameters`.
- **Tool output is compact JSON** (`CITools.json`: sorted keys, no pretty-printing), and
  `asc_api_get` passes Apple's body through verbatim. Tests assert on `"key":value`
  with no spaces.
- **One `AppStoreConnectClient` per server process** (`CITools.defaultClient`), so the
  JWT, the `RateLimiter` position, and the bundle-id → app cache (`appID(bundleID:)`)
  persist across tool calls. Tests inject their own client through
  `CITools.dispatch(…makeClient:)` and never touch the shared one — and a fresh mock
  client per test is what keeps the bundle-id cache from leaking between tests.
- **Writes are opt-in and must stay that way.** A default deployment advertises a
  catalog whose every tool is `readOnlyHint: true`, which is what lets a host
  auto-approve a whole investigation. Anything that mutates belongs in `WriteTools`
  with `isReadOnly: false`; dispatch answers a disabled write tool by naming the
  environment variable rather than "unknown tool". A name the server has never served is
  a JSON-RPC `-32602`, not a tool result (`CITools.isKnown`).
- `Entry.swift` — `AppStoreConnectMCP.makeServer(environment:monitor:http:makeClient:)`
  registers everything; pass `environment` in tests instead of touching the process's.
  `main` turns a startup error into one stderr line and exit 1. `ASC_CONFIRM_WRITES` takes
  the write switch's spellings and refuses anything else (`WriteTools.confirmationRequired`):
  a typo must not silently turn the guard off.
- `HTTPHost.swift` / `HTTPAccess.swift` — the read-only loopback host (`ASC_HTTP_PORT`):
  stateless 2026-07-28 only, OAuth bearer tokens checked by RFC 7662 introspection, a
  30-second request deadline, 64 connections, 4 MiB bodies. Introspection goes through
  `URLSession.dataRefusingRedirects(for:)` (`package` access in the Kit) for the same
  Linux cancellation reasons as every client request; tests stub it (`HTTPAccess(_:introspect:)`).
- `StatusMonitor.swift` — `ASC_WATCH_URIS`: reads only resources a client subscribed to
  (each read costs rate-limit budget), once on the first subscription so a change before the
  next poll is reported. A read that outlives its subscription is discarded (`generations`).
  The SDK reports no end of a `subscriptions/listen` stream, so those URIs stay polled for
  the life of the process.
- `WriteConfirmation.swift` (elicitation round trip, single-use, bound to the exact
  arguments), `AppCompletions.swift` (app/bundle id completions), `ReportView.swift` (the
  MCP Apps view; the SDK has no View-Host bridge, the HTML speaks `ui/*` itself) and
  `LocalSummary.swift` (Foundation Models, opt-in). MCP client sampling is deprecated
  (SEP-2577) and was removed before 0.5.0; don't add tools that depend on it.
