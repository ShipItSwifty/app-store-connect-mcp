import Foundation
import Logging

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The scheme, host and port a URL addresses: what an API credential is scoped to.
///
/// A missing port is read as the scheme's default, so `https://api.example.test` and
/// `https://api.example.test:443` are the same origin. Hosts compare case-insensitively.
struct URLOrigin: Hashable, Sendable, CustomStringConvertible {
    /// The lowercased scheme.
    let scheme: String
    /// The lowercased host.
    let host: String
    /// The explicit port, or the scheme's default.
    let port: Int

    /// Reads the origin of `url`, or `nil` when it has no scheme or host, or uses a scheme
    /// other than `http`/`https` without an explicit port.
    init?(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(),
            let host = url.host?.lowercased(),
            !host.isEmpty,
            let port = url.port ?? Self.defaultPort(forScheme: scheme)
        else { return nil }
        self.scheme = scheme
        self.host = host
        self.port = port
    }

    var description: String {
        port == Self.defaultPort(forScheme: scheme) ? "\(scheme)://\(host)" : "\(scheme)://\(host):\(port)"
    }

    private static func defaultPort(forScheme scheme: String) -> Int? {
        switch scheme {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }
}

/// Where a redirect may lead for one kind of request.
enum RedirectRule: Sendable {
    /// Only within this origin. Requests that carry the API credential use it, so the
    /// credential never follows a redirect to another host.
    case sameOrigin(URLOrigin)
    /// Only to an `https` URL. Credential-free downloads use it: a signed download URL may
    /// redirect to another host, but never to plain `http`.
    case httpsOnly

    /// Whether a redirect to `url` may be followed.
    func allows(_ url: URL?) -> Bool {
        guard let url, let target = URLOrigin(url) else { return false }
        switch self {
        case .sameOrigin(let origin):
            return target == origin
        case .httpsOnly:
            return target.scheme == "https"
        }
    }
}

/// A task delegate that follows a redirect only when its ``RedirectRule`` allows it.
///
/// A refused redirect is not followed: the request completes with the `3xx` response
/// itself. This matters on Linux, where swift-corelibs-foundation copies every header of
/// the original request, `Authorization` included, onto a redirect to any host. Apple's
/// Foundation drops `Authorization` on a redirect, but would still follow it to another
/// host; the same delegate keeps both platforms on one rule.
final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    private static let logger = Logger.forType(subsystem: "AppStoreConnectKit", RedirectGuard.self)

    /// The rule this delegate applies.
    let rule: RedirectRule

    /// Creates a delegate that applies `rule` to every redirect of the task it is set on.
    init(_ rule: RedirectRule) {
        self.rule = rule
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        if rule.allows(request.url) {
            completionHandler(request)
            return
        }
        let target = request.url.flatMap(URLOrigin.init)?.description ?? "an unusable URL"
        Self.logger.info("Not following a \(response.statusCode) redirect to \(target)")
        completionHandler(nil)
    }
}
