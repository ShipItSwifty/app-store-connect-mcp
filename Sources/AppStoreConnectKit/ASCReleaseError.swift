import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The part of a metadata push or review submission that was running when it failed.
///
/// The raw value completes the sentence "Failed to …".
public enum ASCReleasePhase: String, Sendable {
    case readMetadata = "read the local metadata"
    case lookUpApp = "look up the app"
    case resolveVersion = "resolve the App Store version"
    case resolveAppInfo = "resolve the app info"
    case uploadAppInfoLocalization = "upload the name and subtitle"
    case uploadVersionLocalization = "upload the version localization"
    case checkDraftSubmission = "check the draft review submission"
    case setReleaseType = "set the release type"
    case createPhasedRelease = "create the phased release"
    case createSubmission = "create the review submission"
    case addSubmissionItem = "add the version to the review submission"
    case submit = "submit the review submission"
}

/// A metadata push or review submission that stopped part way.
///
/// Nothing is rolled back. To tell failures apart, inspect ``underlying``: a rejected credential
/// or a rate limit stays an ``ASCError/apiError(statusCode:body:)`` with status `401` or `429`.
///
/// ```swift
/// do {
///     _ = try await service.submitForReview(
///         bundleID: "com.example.app", appStoreVersionID: id, automaticRelease: true, phasedRelease: false)
/// } catch let error as ASCReleaseError {
///     if case ASCError.apiError(429, _) = error.underlying { /* wait, then retry */ }
/// }
/// ```
public struct ASCReleaseError: Error, Sendable {
    /// What was running when the operation failed.
    public let phase: ASCReleasePhase
    /// What had already been changed in App Store Connect, in order.
    public let completed: [String]
    /// The failure itself: usually an ``ASCError``, but also a transport error or whatever the
    /// version-string closure threw.
    public let underlying: any Error

    /// Creates an `ASCReleaseError`.
    public init(phase: ASCReleasePhase, completed: [String], underlying: any Error) {
        self.phase = phase
        self.completed = completed
        self.underlying = underlying
    }
}

extension ASCReleaseError: LocalizedError {
    /// The phase, what had been completed, and the underlying failure.
    public var errorDescription: String? {
        let done =
            completed.isEmpty
            ? "Nothing had been changed in App Store Connect."
            : "Already completed: \(completed.joined(separator: "; "))."
        return "Failed to \(phase.rawValue). \(done) Cause: \(underlying.localizedDescription)"
    }
}

/// Where a multi-step release operation has got to.
struct ReleaseProgress {
    var phase: ASCReleasePhase
    /// What has been changed in App Store Connect so far.
    var completed: [String] = []
}

/// Runs `body`, reporting a failure as an ``ASCReleaseError``. Cancellation is passed through as
/// it is.
func reportingProgress<T>(
    startingAt phase: ASCReleasePhase,
    _ body: (inout ReleaseProgress) async throws -> T
) async throws -> T {
    var progress = ReleaseProgress(phase: phase)
    do {
        return try await body(&progress)
    } catch let error as CancellationError {
        throw error
    } catch let error as URLError where error.code == .cancelled {
        throw error
    } catch {
        throw ASCReleaseError(phase: progress.phase, completed: progress.completed, underlying: error)
    }
}
