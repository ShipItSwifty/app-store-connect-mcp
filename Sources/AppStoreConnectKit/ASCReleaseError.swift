import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The part of a metadata push or review submission that was running when it failed.
///
/// ``rawValue`` is a stable identifier such as `"read_metadata"`, fit for logs, metrics and JSON.
/// ``description`` is wording for people and may change. A later release may add phases, so give a
/// `switch` over this type a `default`.
public struct ASCReleasePhase: RawRepresentable, Hashable, Codable, Sendable {
    /// The stable identifier.
    public let rawValue: String

    /// Creates a phase from its identifier.
    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// `"read_metadata"`: read the local metadata.
    public static let readMetadata = ASCReleasePhase(rawValue: "read_metadata")
    /// `"look_up_app"`: look up the app.
    public static let lookUpApp = ASCReleasePhase(rawValue: "look_up_app")
    /// `"resolve_version"`: resolve the App Store version.
    public static let resolveVersion = ASCReleasePhase(rawValue: "resolve_version")
    /// `"resolve_app_info"`: resolve the app info.
    public static let resolveAppInfo = ASCReleasePhase(rawValue: "resolve_app_info")
    /// `"upload_app_info_localization"`: upload the name and subtitle.
    public static let uploadAppInfoLocalization = ASCReleasePhase(rawValue: "upload_app_info_localization")
    /// `"upload_version_localization"`: upload the version localization.
    public static let uploadVersionLocalization = ASCReleasePhase(rawValue: "upload_version_localization")
    /// `"check_draft_submission"`: check the draft review submission.
    public static let checkDraftSubmission = ASCReleasePhase(rawValue: "check_draft_submission")
    /// `"attach_build"`: attach the uploaded build to the version.
    public static let attachBuild = ASCReleasePhase(rawValue: "attach_build")
    /// `"set_release_type"`: set the release type.
    public static let setReleaseType = ASCReleasePhase(rawValue: "set_release_type")
    /// `"create_phased_release"`: create the phased release.
    public static let createPhasedRelease = ASCReleasePhase(rawValue: "create_phased_release")
    /// `"create_submission"`: create the review submission.
    public static let createSubmission = ASCReleasePhase(rawValue: "create_submission")
    /// `"add_submission_item"`: add the version to the review submission.
    public static let addSubmissionItem = ASCReleasePhase(rawValue: "add_submission_item")
    /// `"submit"`: submit the review submission.
    public static let submit = ASCReleasePhase(rawValue: "submit")
}

extension ASCReleasePhase: CustomStringConvertible {
    /// Completes the sentence "Failed to …", for example `"read the local metadata"`.
    public var description: String {
        switch self {
        case .readMetadata: return "read the local metadata"
        case .lookUpApp: return "look up the app"
        case .resolveVersion: return "resolve the App Store version"
        case .resolveAppInfo: return "resolve the app info"
        case .uploadAppInfoLocalization: return "upload the name and subtitle"
        case .uploadVersionLocalization: return "upload the version localization"
        case .checkDraftSubmission: return "check the draft review submission"
        case .attachBuild: return "attach the build"
        case .setReleaseType: return "set the release type"
        case .createPhasedRelease: return "create the phased release"
        case .createSubmission: return "create the review submission"
        case .addSubmissionItem: return "add the version to the review submission"
        case .submit: return "submit the review submission"
        default: return rawValue.replacingOccurrences(of: "_", with: " ")
        }
    }
}

/// A metadata push or review submission that stopped part way.
///
/// Nothing is rolled back. To tell failures apart, inspect ``ascError``: a rejected credential or a
/// rate limit stays an ``ASCError/apiError(statusCode:body:)`` with status `401` or `429`. Catch
/// ``AppStoreConnectError`` instead to handle this and every other error of the package together.
///
/// ```swift
/// do {
///     _ = try await service.submitForReview(
///         bundleID: "com.example.app", appStoreVersionID: id, automaticRelease: true, phasedRelease: false,
///         build: .attach(buildID: buildID))
/// } catch let error as ASCReleaseError {
///     if case .apiError(429, _) = error.ascError { /* wait, then retry */ }
/// }
/// ```
public struct ASCReleaseError: Error, Sendable {
    /// What was running when the operation failed.
    public let phase: ASCReleasePhase
    /// What had already been changed in App Store Connect, in order.
    public let completed: [String]
    /// The failure itself: usually an ``ASCError``, but also a transport error.
    public let underlying: any Error

    /// Creates an `ASCReleaseError`.
    public init(phase: ASCReleasePhase, completed: [String], underlying: any Error) {
        self.phase = phase
        self.completed = completed
        self.underlying = underlying
    }
}

extension ASCReleaseError {
    /// The phase, what had been completed, and the underlying failure.
    public var errorDescription: String? {
        let done =
            completed.isEmpty
            ? "Nothing had been changed in App Store Connect."
            : "Already completed: \(completed.joined(separator: "; "))."
        return "Failed to \(phase.description). \(done) Cause: \(underlying.localizedDescription)"
    }
}

/// Where a multi-step release operation has got to.
struct ReleaseProgress {
    var phase: ASCReleasePhase
    /// What has been changed in App Store Connect so far.
    var completed: [String] = []
}

/// Carries an error thrown by the caller's own closure out of ``reportingProgress(startingAt:_:)``,
/// which rethrows ``underlying`` unchanged.
struct CallerError: Error {
    let underlying: any Error
}

/// Runs `body`, reporting a failure as an ``ASCReleaseError``. Cancellation and errors from the
/// caller's own closure are passed through as they are.
func reportingProgress<T>(
    startingAt phase: ASCReleasePhase,
    _ body: (inout ReleaseProgress) async throws -> T
) async throws -> T {
    var progress = ReleaseProgress(phase: phase)
    do {
        return try await body(&progress)
    } catch let error as CallerError {
        throw error.underlying
    } catch let error as CancellationError {
        throw error
    } catch let error as URLError where error.code == .cancelled {
        throw error
    } catch {
        throw ASCReleaseError(phase: progress.phase, completed: progress.completed, underlying: error)
    }
}
