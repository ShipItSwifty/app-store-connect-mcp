import Foundation

/// A build that was uploaded, but could not be found in App Store Connect afterwards.
///
/// The upload itself succeeded. **Do not upload the same build again:** App Store Connect refuses a
/// build number it already has. Look the build up later instead, by ``version`` and ``buildNumber``.
///
/// ``ascError`` says what stopped the lookup, not that the upload was refused, so a consumer that
/// retries on `429` must handle this type first.
public struct ASCUploadedBuildError: Error, Sendable {
    /// The App Store Connect id of the app the build belongs to.
    public let appID: String
    /// The build's `CFBundleShortVersionString`.
    public let version: String
    /// The build's `CFBundleVersion`.
    public let buildNumber: String
    /// Why the last lookup failed, or `nil` when lookups worked and the build was not listed yet.
    public let underlying: (any Error)?

    /// Creates an `ASCUploadedBuildError`.
    public init(appID: String, version: String, buildNumber: String, underlying: (any Error)? = nil) {
        self.appID = appID
        self.version = version
        self.buildNumber = buildNumber
        self.underlying = underlying
    }
}

extension ASCUploadedBuildError {
    /// That the build is uploaded and must not be uploaded again, and why it was not confirmed.
    public var errorDescription: String? {
        let cause = underlying.map { "Looking it up failed: \($0.localizedDescription)" } ?? "It is not listed there yet."
        return """
            Build \(version) (\(buildNumber)) is uploaded to App Store Connect, but could not be confirmed. Do not \
            upload it again; check App Store Connect for it. \(cause)
            """
    }
}
