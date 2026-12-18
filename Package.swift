// swift-tools-version: 6.3
// app-store-connect-mcp — a reusable App Store Connect / Xcode Cloud client and an MCP server.

import PackageDescription

let package = Package(
    name: "app-store-connect-mcp",
    platforms: [.macOS(.v26)],
    products: [
        // Cross-platform App Store Connect API client, auth, DTOs, and the Xcode Cloud read API.
        .library(name: "AppStoreConnectKit", targets: ["AppStoreConnectKit"]),
        // macOS-only: IPA upload orchestration (shells out to `xcrun altool`).
        .library(name: "AppStoreConnectUploadKit", targets: ["AppStoreConnectUploadKit"]),
        // MCP server exposing the Xcode Cloud read API to an AI agent.
        .executable(name: "app-store-connect-mcp", targets: ["AppStoreConnectMCPServer"]),
    ],
    dependencies: [
        // JWTKit and swift-certificates both accept Crypto 5.x; keep this major in step with them.
        .package(url: "https://github.com/apple/swift-crypto", from: "5.1.1"),
        .package(url: "https://github.com/vapor/jwt-kit", .upToNextMajor(from: "5.7.1")),
        .package(url: "https://github.com/apple/swift-log", from: "1.15.1"),
        .package(url: "https://github.com/maniramezan/SwiftyShell.git", from: "0.7.0"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
        // Documentation only; contributes no code to any product.
        .package(url: "https://github.com/apple/swift-docc-plugin", from: "1.5.0"),
    ],
    targets: [
        // Linux has no `Compression` framework; ZipArchive falls back to zlib there.
        .systemLibrary(name: "CZlib"),
        .target(
            name: "AppStoreConnectKit",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "JWTKit", package: "jwt-kit"),
                .product(name: "Logging", package: "swift-log"),
                .target(name: "CZlib", condition: .when(platforms: [.linux])),
            ]
        ),
        .target(
            name: "AppStoreConnectUploadKit",
            dependencies: [
                "AppStoreConnectKit",
                .product(name: "SwiftyShell", package: "SwiftyShell"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        .executableTarget(
            name: "AppStoreConnectMCPServer",
            dependencies: [
                "AppStoreConnectKit",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Logging", package: "swift-log"),
            ],
            plugins: ["EmbedSkills"]
        ),
        .executableTarget(name: "SkillGenerator", path: "BuildTools/SkillGenerator"),
        .plugin(name: "EmbedSkills", capability: .buildTool(), dependencies: ["SkillGenerator"], path: "BuildTools/EmbedSkills"),
        .testTarget(
            name: "AppStoreConnectKitTests",
            dependencies: [
                "AppStoreConnectKit",
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        .testTarget(
            name: "AppStoreConnectUploadKitTests",
            dependencies: [
                "AppStoreConnectUploadKit",
                "AppStoreConnectKit",
                .product(name: "SwiftyShell", package: "SwiftyShell"),
            ]
        ),
        .testTarget(
            name: "AppStoreConnectMCPServerTests",
            dependencies: [
                "AppStoreConnectMCPServer",
                "AppStoreConnectKit",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
