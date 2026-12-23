#!/usr/bin/env python3
"""Build the libraries alongside Google Play from a versioned repository snapshot, and run the
error bridge a consumer writes, with warnings as errors."""

import json
from pathlib import Path
import shutil
import subprocess
import tempfile


def run(*args, cwd):
    subprocess.run(args, cwd=cwd, check=True)


# The pattern the README recommends. A change that breaks this breaks every consumer.
BRIDGE = """
import AppStoreConnectKit
import Foundation

enum ConsumerError: Error {
    case credentials(String)
    case rateLimited(String)
    case configuration(String)
    case api(String)
}

func bridging<T>(_ body: () async throws -> T) async throws -> T {
    do {
        return try await body()
    } catch let error as any AppStoreConnectError {
        let message = error.localizedDescription
        switch error.ascError {
        case .apiError(401, _): throw ConsumerError.credentials(message)
        case .apiError(429, _): throw ConsumerError.rateLimited(message)
        case .invalidConfiguration: throw ConsumerError.configuration(message)
        case .apiError, .jwtGenerationFailed, .uploadFailed, .decodingFailed, nil: throw ConsumerError.api(message)
        @unknown default: throw ConsumerError.api(message)
        }
    }
}

func phaseName(_ phase: ASCReleasePhase) -> String {
    switch phase {
    case .readMetadata: "input"
    default: phase.rawValue
    }
}

struct OwnError: Error {}

func checkBridge() async throws {
    let limited = ASCReleaseError(
        phase: .submit, completed: ["step"], underlying: ASCError.apiError(statusCode: 429, body: "slow down"))
    do {
        try await bridging { throw limited }
    } catch ConsumerError.rateLimited(let message) {
        precondition(message == limited.localizedDescription && message.contains("step"))
    }
    do {
        try await bridging { throw ASCReleaseError(phase: .submit, completed: [], underlying: URLError(.timedOut)) }
    } catch ConsumerError.api {}
    do {
        try await bridging { throw ASCError.invalidConfiguration(reason: "x") }
    } catch ConsumerError.configuration {}
    do {
        try await bridging { throw OwnError() }
    } catch is OwnError {}
    precondition(phaseName(.readMetadata) == "input" && phaseName(.submit) == "submit")
}
"""

root = Path(__file__).resolve().parent.parent
with tempfile.TemporaryDirectory(prefix="asc-package-consumer-") as temporary:
    workspace = Path(temporary)
    repository = workspace / "app-store-connect-mcp"
    repository.mkdir()
    # Include pending changes when run locally, without altering the real index or tags.
    paths = subprocess.check_output(
        ["git", "ls-files", "--cached", "--others", "--exclude-standard", "-z"], cwd=root
    ).decode().split("\0")
    for name in set(paths):
        source = root / name
        if not name or not source.is_file() or ".build" in Path(name).parts:
            continue
        destination = repository / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, destination)

    run("git", "init", "--quiet", cwd=repository)
    run("git", "add", ".", cwd=repository)
    run(
        "git", "-c", "user.name=Package consumer check",
        "-c", "user.email=package-check@example.invalid", "-c", "commit.gpgsign=false",
        "commit", "--quiet", "-m", "Package consumer fixture", cwd=repository,
    )
    run("git", "tag", "0.0.0", cwd=repository)

    consumer = workspace / "consumer"
    sources = consumer / "Sources" / "Consumer"
    sources.mkdir(parents=True)
    (consumer / "Package.swift").write_text(
        '// swift-tools-version: 6.3\nimport PackageDescription\n'
        'let package = Package(name: "Consumer", platforms: [.macOS(.v26)], '
        f'dependencies: [.package(url: {json.dumps(repository.as_uri())}, exact: "0.0.0"), '
        '.package(url: "https://github.com/ShipItSwifty/google-play-store-mcp.git", exact: "0.3.0")], '
        'targets: [.executableTarget(name: "Consumer", dependencies: ['
        '.product(name: "AppStoreConnectKit", package: "app-store-connect-mcp"), '
        '.product(name: "AppStoreConnectUploadKit", package: "app-store-connect-mcp"), '
        '.product(name: "GoogleAuthKit", package: "google-play-store-mcp"), '
        '.product(name: "GooglePlayKit", package: "google-play-store-mcp")], '
        'swiftSettings: [.treatAllWarnings(as: .error)])])\n'
    )
    (sources / "main.swift").write_text(
        'import AppStoreConnectKit\n'
        'import GoogleAuthKit\nimport GooglePlayKit\n'
        '#if os(macOS)\nimport AppStoreConnectUploadKit\n#endif\n'
        'let credentials = ASCCredentials(keyID: "example", issuerID: "example", privateKeyPEM: "example")\n'
        'let client = AppStoreConnectClient(credentials: credentials, retryPolicy: .disabled)\n'
        '#if os(macOS)\nlet uploader = IPAUploadService(client: client)\n#endif\n'
        'try await checkBridge()\n'
    )
    (sources / "Bridge.swift").write_text(BRIDGE)
    run("swift", "run", "Consumer", cwd=consumer)
    print("Versioned downstream library build and error bridge passed.")
