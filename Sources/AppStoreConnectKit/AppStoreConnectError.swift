import Foundation

/// An error defined by this package.
///
/// Every error type the package throws conforms, including types added in later releases, so a
/// consumer that catches this protocol does not have to list them. Catch it at the boundary, then
/// switch over ``ascError`` for the cases that need a different reaction:
///
/// ```swift
/// do {
///     try await body()
/// } catch let error as any AppStoreConnectError {
///     // Keep the caught error's own message: it can say more than `ascError` does.
///     let message = error.localizedDescription
///     switch error.ascError {
///     case .apiError(401, _): throw MyError.credentials(message)
///     case .apiError(429, _): throw MyError.rateLimited(message)
///     case .invalidConfiguration: throw MyError.configuration(message)
///     case .apiError, .jwtGenerationFailed, .uploadFailed, .decodingFailed, nil: throw MyError.api(message)
///     @unknown default: throw MyError.api(message)
///     }
/// }
/// ```
///
/// Errors this package does not define pass through as they are and do not conform: a transport
/// `URLError`, a file system error, `CancellationError`, a shell error during an upload, and
/// whatever a closure you passed in threw.
public protocol AppStoreConnectError: LocalizedError, Sendable {
    /// The ``ASCError`` behind this error, looking through any error wrapped around it.
    ///
    /// `nil` when there is none, for example when a release step failed on a transport error.
    var ascError: ASCError? { get }
}

extension ASCError: AppStoreConnectError {
    /// The error itself.
    public var ascError: ASCError? { self }
}

extension ASCReleaseError: AppStoreConnectError {
    /// The ``ASCError`` that ``underlying`` is or wraps.
    public var ascError: ASCError? {
        (underlying as? any AppStoreConnectError)?.ascError
    }
}

extension ASCUploadedBuildError: AppStoreConnectError {
    /// The ``ASCError`` that ``underlying`` is or wraps: what stopped the lookup, not the upload.
    public var ascError: ASCError? {
        (underlying as? any AppStoreConnectError)?.ascError
    }
}

extension JWTGeneratorError: AppStoreConnectError {
    /// ``ASCError/jwtGenerationFailed(underlying:)`` carrying this error.
    public var ascError: ASCError? { .jwtGenerationFailed(underlying: self) }

    /// What is wrong with the private key.
    public var errorDescription: String? {
        switch self {
        case .invalidKeyEncoding:
            return "The private key is not readable PEM text holding a P-256 key."
        case .missingPEMHeader:
            return "The private key does not begin with a PEM header (-----BEGIN)."
        }
    }
}

extension Gzip.GzipError: AppStoreConnectError {
    var ascError: ASCError? { nil }
    var errorDescription: String? { description }
}

extension ZipArchive.ZipError: AppStoreConnectError {
    var ascError: ASCError? { nil }
    var errorDescription: String? { description }
}
