import Foundation

/// Errors thrown by ``AppStoreConnectClient`` and the services built on top of it.
///
/// Some operations throw another type that wraps this one. Consumers that need their own error
/// taxonomy (for example a CLI mapping cases to exit codes) should catch ``AppStoreConnectError``
/// at their boundary and translate its ``AppStoreConnectError/ascError``.
///
/// - Important: A later release may add cases. End a `switch` over this type with
///   `@unknown default`; the compiler warns when it is missing.
@nonexhaustive(warn)
public enum ASCError: Error, Sendable {
    /// App Store Connect, or the host of a download, sent an HTTP answer that cannot be used:
    /// usually a non-2xx status. `statusCode` is the one received, or `0` when the response was
    /// not an HTTP response.
    case apiError(statusCode: Int, body: String)

    /// JWT generation failed (bad key, missing fields, unsupported encoding).
    case jwtGenerationFailed(underlying: any Error)

    /// An asset upload to App Store Connect failed after any retries.
    case uploadFailed(asset: String, reason: String)

    /// The operation cannot run with what it was given: a request could not be built, credentials
    /// are missing or invalid, no app matches the bundle id, or no version or app info is in a
    /// state that allows it.
    case invalidConfiguration(reason: String)

    /// A 2xx response body did not match the model this package expects. Carries the
    /// request path and the target type so the mismatch is attributable — App Store
    /// Connect adds and removes attributes without notice.
    case decodingFailed(path: String, type: String, underlying: any Error)
}

extension ASCError {
    /// A human-readable description of the error.
    public var errorDescription: String? {
        switch self {
        case .apiError(let statusCode, let body):
            let detail = Self.ascErrorDetail(from: body) ?? body
            return "App Store Connect API error (\(statusCode)): \(detail)"
        case .jwtGenerationFailed(let underlying):
            return "JWT generation failed: \(underlying.localizedDescription)"
        case .uploadFailed(let asset, let reason):
            return "Upload failed for \(asset): \(reason)"
        case .invalidConfiguration(let reason):
            return "Invalid configuration: \(reason)"
        case .decodingFailed(let path, let type, let underlying):
            return "Could not decode \(type) from \(path): \(underlying)"
        }
    }
}

extension ASCError {
    /// Returns this error with `hint` added to what a reader is told about it.
    ///
    /// Use it to say *why* App Store Connect refused a request when the answer is
    /// known, for example which key role an endpoint needs after a `403`.
    ///
    /// For ``apiError(statusCode:body:)`` the hint is appended to the first entry's
    /// `detail` when the body is a JSON:API error document, so the body stays one and
    /// its `code` and `status` fields are untouched; any other body gets the hint
    /// appended as text. The status code is kept. Every other case is returned
    /// unchanged.
    ///
    /// - Parameter hint: One or more sentences to append.
    /// - Returns: The error carrying the hint.
    public func addingHint(_ hint: String) -> ASCError {
        guard case .apiError(let statusCode, let body) = self else { return self }
        if let data = body.data(using: .utf8),
            var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            var errors = root["errors"] as? [[String: Any]],
            var first = errors.first
        {
            let detail = ((first["detail"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            first["detail"] = Self.appending(hint, to: detail)
            errors[0] = first
            root["errors"] = errors
            if let encoded = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]) {
                return .apiError(statusCode: statusCode, body: String(decoding: encoded, as: UTF8.self))
            }
        }
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return .apiError(statusCode: statusCode, body: Self.appending(hint, to: text))
    }

    /// Joins two sentences, ending the first with a full stop when it has none.
    private static func appending(_ hint: String, to text: String) -> String {
        guard !text.isEmpty else { return hint }
        let terminated = [".", "!", "?"].contains(where: text.hasSuffix) ? text : text + "."
        return "\(terminated) \(hint)"
    }

    /// Pulls the first entry's `detail` (and `title`, when it adds information) out of a
    /// JSON:API error body, so a thrown `apiError` names the actual failure — e.g.
    /// "The specified pre-release build could not be added." — instead of only a status
    /// code plus an opaque blob. Returns `nil` when the body is not a JSON:API error
    /// document, leaving callers to fall back to the raw body.
    static func ascErrorDetail(from body: String) -> String? {
        guard let data = body.data(using: .utf8),
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let errors = root["errors"] as? [[String: Any]],
            let first = errors.first
        else { return nil }

        let detail = (first["detail"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (first["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let extra = errors.count > 1 ? " (+\(errors.count - 1) more)" : ""

        switch (title, detail) {
        case (let title?, let detail?) where !title.isEmpty && !detail.isEmpty && title != detail:
            return "\(title): \(detail)\(extra)"
        case (_, let detail?) where !detail.isEmpty:
            return detail + extra
        case (let title?, _) where !title.isEmpty:
            return title + extra
        default:
            return nil
        }
    }
}
