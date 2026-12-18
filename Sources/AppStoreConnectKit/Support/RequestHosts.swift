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

    /// What differs between this origin and `expected`, for a refusal message: the scheme,
    /// host and port that do not match, each with the value that was expected.
    func differences(from expected: URLOrigin) -> String {
        var parts: [String] = []
        if scheme != expected.scheme { parts.append("scheme \(scheme) (expected \(expected.scheme))") }
        if host != expected.host { parts.append("host \(host) (expected \(expected.host))") }
        if port != expected.port { parts.append("port \(port) (expected \(expected.port))") }
        return parts.joined(separator: ", ")
    }

    /// Whether the host is an IP address literal or a local name rather than a qualified
    /// host name: an IPv6 literal; a name whose last label is a number (`127.0.0.1`,
    /// `127.1`, `2130706433`, `0x7f.1`, which resolvers read as IPv4 addresses); a
    /// single-label name such as `localhost`, `ip6-localhost`, `ip6-loopback` or an intranet
    /// short name; `localhost.localdomain`; or a name under `localhost`. A trailing dot is
    /// ignored. This stops address literals and local names; it cannot tell whether a
    /// qualified name resolves to a private address.
    var hostIsAddressOrLocal: Bool {
        if host.contains(":") || host.hasPrefix("[") { return true }
        var labels = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        if labels.last == "" { labels.removeLast() }
        guard let last = labels.last, !last.isEmpty else { return true }
        if labels.count == 1 { return true }
        if last == "localhost" || labels.joined(separator: ".") == "localhost.localdomain" { return true }
        if last.allSatisfy({ $0.isASCII && $0.isNumber }) { return true }
        if last.hasPrefix("0x") && last.dropFirst(2).allSatisfy({ $0.isASCII && $0.isHexDigit }) { return true }
        return false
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
    /// Only to an `https` URL on a qualified host name. Credential-free downloads use it: a
    /// signed download URL may redirect to another host, but never to plain `http`, an IP
    /// address literal, or a local name (see ``URLOrigin/hostIsAddressOrLocal``).
    case httpsHostName
    /// No redirect at all. A request whose answer must come from the URL it was sent to, such
    /// as a token introspection call carrying client credentials, uses it.
    case never

    /// Whether a redirect to `url` may be followed.
    func allows(_ url: URL?) -> Bool {
        guard let url, let target = URLOrigin(url) else { return false }
        switch self {
        case .never:
            return false
        case .sameOrigin(let origin):
            return target == origin
        case .httpsHostName:
            return target.scheme == "https" && !target.hostIsAddressOrLocal
        }
    }
}

/// A set of strings that keeps only the most recently inserted `capacity` members.
///
/// Members compare by their UTF-8 bytes, not by Swift `String` equality, which treats
/// canonically equivalent strings as equal (U+212A KELVIN SIGN equals `K`): only a
/// byte-identical string is a member. Inserting a member again makes it the newest;
/// inserting past the capacity evicts the oldest.
struct RecentStrings: Sendable {
    /// The most members kept.
    let capacity: Int
    private var order: [[UInt8]] = []
    private var members: Set<[UInt8]> = []

    /// Creates an empty set that keeps at most `capacity` members.
    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    /// The number of members.
    var count: Int { members.count }

    /// Whether a byte-identical `value` is a member.
    func contains(_ value: String) -> Bool {
        members.contains(Array(value.utf8))
    }

    /// Adds `value` as the newest member, evicting the oldest beyond the capacity.
    mutating func insert(_ value: String) {
        let bytes = Array(value.utf8)
        if members.contains(bytes) {
            order.removeAll { $0 == bytes }
        } else {
            members.insert(bytes)
        }
        order.append(bytes)
        while order.count > capacity {
            members.remove(order.removeFirst())
        }
    }
}

/// A task delegate that follows a redirect only when its ``RedirectRule`` allows it.
///
/// A refused redirect is not followed: the request completes with the `3xx` response
/// itself. This matters on Linux, where swift-corelibs-foundation copies every header of
/// the original request, `Authorization` included, onto a redirect to any host. Apple's
/// Foundation dropped `Authorization` on the redirects tested, but still follows them to
/// another host; the same delegate keeps both platforms on one rule.
///
/// On Linux each request wraps this in its own `CancellableRedirectGate` (see
/// `URLSession.cancellationSafeData(for:redirectGuard:)`), so a cancelled request is never
/// answered.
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
