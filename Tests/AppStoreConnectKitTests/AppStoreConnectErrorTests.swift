import Foundation
import Testing

@testable import AppStoreConnectKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@Suite("AppStoreConnectError")
struct AppStoreConnectErrorTests {
    private static let conforming: [any AppStoreConnectError] = [
        ASCError.apiError(statusCode: 500, body: "x"),
        ASCReleaseError(phase: .submit, completed: [], underlying: URLError(.timedOut)),
        ASCUploadedBuildError(appID: "app-1", version: "2.1", buildNumber: "42"),
        JWTGeneratorError.missingPEMHeader,
        Gzip.GzipError.truncated,
        ZipArchive.ZipError.truncated,
    ]

    /// Reads the library sources, so a new error type fails here until it conforms and is listed.
    @Test("Every error type the libraries declare conforms")
    func everyErrorTypeConforms() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let declaration = try Regex(#"\b(?:enum|struct|class|actor|extension) ([\w.]+)[^{\n]*:[^{\n]*\b\w*Error\b"#)
        // Carries a caller's error to `reportingProgress`, which unwraps it; never leaves the library.
        let internalOnly: Set = ["CallerError"]
        var declared: Set<String> = []
        for library in ["AppStoreConnectKit", "AppStoreConnectUploadKit"] {
            let directory = root.appendingPathComponent(library)
            let files = try #require(FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                let source = try String(contentsOf: file, encoding: .utf8)
                for line in source.split(separator: "\n") where !line.drop(while: \.isWhitespace).hasPrefix("//") {
                    guard let name = try declaration.firstMatch(in: String(line))?.output[1].substring else { continue }
                    declared.insert(name.split(separator: ".").last.map(String.init) ?? String(name))
                }
            }
        }

        #expect(declared.subtracting(internalOnly) == Set(Self.conforming.map { "\(type(of: $0))" }))
    }

    @Test("Every error has its own message", arguments: conforming.indices)
    func hasMessage(index: Int) throws {
        let error = Self.conforming[index]
        let description = try #require(error.errorDescription)
        #expect(!description.isEmpty)
        #expect((error as any Error).localizedDescription == description)
    }

    @Test("The ASCError is found through nested causes")
    func unwrapsNestedCauses() {
        let rateLimit = ASCError.apiError(statusCode: 429, body: "slow down")
        let once = ASCReleaseError(phase: .submit, completed: [], underlying: rateLimit)
        let twice = ASCReleaseError(phase: .submit, completed: [], underlying: once)

        for error in [rateLimit, once, twice] as [any AppStoreConnectError] {
            guard case .apiError(429, _) = error.ascError else {
                Issue.record("lost the cause of \(error)")
                continue
            }
        }
        guard case .jwtGenerationFailed(let underlying) = JWTGeneratorError.missingPEMHeader.ascError else {
            Issue.record("expected a JWT failure")
            return
        }
        #expect(underlying as? JWTGeneratorError == .missingPEMHeader)
    }

    @Test("A cause that is not an ASCError is not invented")
    func foreignCause() {
        let error = ASCReleaseError(phase: .submit, completed: [], underlying: URLError(.timedOut))
        #expect(error.ascError == nil)
        #expect(Gzip.GzipError.corrupt.ascError == nil)
    }

    @Test("Phase identifiers are stable and separate from their wording")
    func phaseIdentifiers() throws {
        let phases: [(ASCReleasePhase, String)] = [
            (.readMetadata, "read_metadata"), (.lookUpApp, "look_up_app"), (.resolveVersion, "resolve_version"),
            (.resolveAppInfo, "resolve_app_info"), (.uploadAppInfoLocalization, "upload_app_info_localization"),
            (.uploadVersionLocalization, "upload_version_localization"),
            (.checkDraftSubmission, "check_draft_submission"), (.setReleaseType, "set_release_type"),
            (.createPhasedRelease, "create_phased_release"), (.createSubmission, "create_submission"),
            (.addSubmissionItem, "add_submission_item"), (.submit, "submit"),
        ]
        for (phase, identifier) in phases {
            #expect(phase.rawValue == identifier)
            // The fallback only replaces underscores, so a phase without its own wording shows here.
            #expect(phase == .lookUpApp || phase.description != identifier.replacingOccurrences(of: "_", with: " "))
        }
        #expect(ASCReleasePhase.readMetadata.description == "read the local metadata")
        #expect(ASCReleasePhase(rawValue: "future_step").description == "future step")
        #expect(String(decoding: try JSONEncoder().encode([ASCReleasePhase.submit]), as: UTF8.self) == #"["submit"]"#)
    }

    @Test("An unconfirmed upload says not to upload again, and keeps what stopped the lookup")
    func uploadedBuild() {
        let pending = ASCUploadedBuildError(appID: "app-1", version: "2.1", buildNumber: "42")
        #expect(pending.ascError == nil)
        #expect(pending.localizedDescription.contains("Build 2.1 (42) is uploaded"))
        #expect(pending.localizedDescription.contains("Do not upload it again"))

        let refused = ASCUploadedBuildError(
            appID: "app-1", version: "2.1", buildNumber: "42",
            underlying: ASCError.apiError(statusCode: 401, body: "expired token"))
        guard case .apiError(401, _) = refused.ascError else {
            Issue.record("lost the cause of \(refused)")
            return
        }
        #expect(refused.localizedDescription.contains("expired token"))
    }
}
