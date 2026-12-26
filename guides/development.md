# Development and releases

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
release build of the universal macOS binary, and a Linux build, test and static release
build (`swift:6.3-noble`). The release build mirrors `release.yml`, so a release-only
failure shows up on a pull request instead of after a tag, and
`scripts/check-macos-binary.sh` fails it if the binary links anything outside `/usr/lib`
and `/System`. A Swift back-deployment library such as `libswiftCompatibilitySpan.dylib`
is found only through the build machine's toolchain; it is why the package requires
macOS 26. Run the tests with `--no-parallel`: the MCP tool tests share one
mock response queue.

Build the documentation locally:

```bash
scripts/build-docs.sh ./docs
python3 scripts/check-package-consumer.py
```

The documentation build analyzes both library catalogs, treats warnings as errors,
and merges them into one static site. Pull requests validate docs without deploying.
The consumer check builds both libraries from a temporary semantic-versioned snapshot,
including pending local changes, without changing this repository's index or tags.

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

Commits and PR titles follow [Conventional Commits](https://www.conventionalcommits.org); the types
are listed in `CLAUDE.md`.

After `Build & Test` passes on `main`, `release-please.yml` opens or updates a release PR when there
is something to release. Merge that PR to release: Release Please sets the version in `plugin.json`
and `Entry.swift`, tags it without a `v` prefix and writes the release notes, then `release.yml`
builds, smoke-tests and attaches the macOS universal and Linux binaries with their checksums.

The `Conventional Commits` check is required on `main`. GitHub runs no checks on a PR opened with
`GITHUB_TOKEN`, so set the `RELEASE_PLEASE_APP_CLIENT_ID` variable and the
`RELEASE_PLEASE_APP_PRIVATE_KEY` secret to a GitHub App installed on this repository, with write
access to contents, pull requests and issues. Without them the release PR needs an admin merge.

To rebuild the binaries of an existing tag, run the `Release` workflow by hand with that tag. Never
move a published tag: release a new version instead.
