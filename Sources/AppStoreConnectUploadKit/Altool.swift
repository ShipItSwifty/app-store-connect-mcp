#if os(macOS)
import Foundation
import SwiftyShell

/// A minimal typed wrapper for `xcrun altool` upload commands.
struct Altool: Sendable {
    private let shell: ShellContext
    private let arguments: [String]
    private let environment: [String: String]

    init(context: ShellContext) {
        self.shell = context
        self.arguments = []
        self.environment = [:]
    }

    private init(shell: ShellContext, arguments: [String], environment: [String: String]) {
        self.shell = shell
        self.arguments = arguments
        self.environment = environment
    }

    /// Configures `altool --upload-app` with App Store Connect API key authentication.
    ///
    /// `altool` looks for `AuthKey_<apiKey>.p8` in `privateKeysDirectory` before its default places.
    func uploadApp(
        ipaPath: String, platform: String, apiKey: String, apiIssuer: String, privateKeysDirectory: String
    ) -> Altool {
        Altool(
            shell: shell,
            arguments: [
                "altool",
                "--upload-app",
                "-f", ipaPath,
                "-t", platform,
                "--apiKey", apiKey,
                "--apiIssuer", apiIssuer,
                "--output-format", "json",
            ],
            environment: ["API_PRIVATE_KEYS_DIR": privateKeysDirectory]
        )
    }

    /// Runs the configured `xcrun altool` command.
    @discardableResult
    func run() async throws -> ShellOutput {
        try await Command("xcrun").args(arguments).env(environment).run(in: shell)
    }
}
#endif
