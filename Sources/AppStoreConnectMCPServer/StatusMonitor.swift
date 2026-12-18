import AppStoreConnectKit
import Foundation
import Logging
import MCP

/// Polls the resources named by `ASC_WATCH_URIS` and tells subscribers when one changes.
///
/// Only resources a client subscribed to are read: through `resources/subscribe` on a
/// handshake session, or a `subscriptions/listen` stream at 2026-07-28. Each read costs App
/// Store Connect requests against the key's hourly limit, so nothing is polled until someone
/// listens. The SDK reports no end of a listen stream, so its URIs stay polled until the
/// process exits; over stdio that is when the one client goes away.
///
/// A resource is read once when it gains its first subscriber, so a change between then and
/// the next poll is reported instead of becoming the baseline.
actor StatusMonitor {
    /// Reads one resource. Tests substitute a stub.
    typealias Reader = @Sendable (String) async throws -> ReadResource.Result
    /// Tells subscribers that a resource changed. Tests substitute a recorder.
    typealias Notifier = @Sendable (String) async throws -> Void

    nonisolated let allowed: Set<String>
    private let logger: Logger
    private let read: Reader
    private var legacy: Set<String> = []
    private var modern: Set<String> = []
    private var snapshots: [String: Value] = [:]
    /// Bumped each time a resource's subscription ends, so that a read started before then is
    /// discarded instead of recording a snapshot for a later subscription.
    private var generations: [String: Int] = [:]

    init(
        _ setting: String = "", logger: Logger = Logger(label: "app-store-connect-mcp"),
        read: @escaping Reader = { try await ServerResources.read(uri: $0) }
    ) throws {
        let uris = Set(setting.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        let supported = ServerResources.specs.filter { ["submission-status", "testflight-status", "builds"].contains($0.name) }
        guard uris.count <= 4, uris.allSatisfy({ uri in supported.contains { $0.match(uri) != nil } }) else {
            throw ASCError.invalidConfiguration(reason: "ASC_WATCH_URIS accepts up to four build, submission or TestFlight resource URIs.")
        }
        allowed = uris
        self.logger = logger
        self.read = read
    }

    /// The resources the next poll reads: every allowed URI a client subscribed to.
    var subscribed: Set<String> { legacy.union(modern) }

    /// Subscribes a handshake client to `uri` and records its current state.
    func subscribe(_ uri: String) async throws {
        guard allowed.contains(uri) else { throw MCPError.invalidParams("Resource not configured for monitoring.") }
        legacy.insert(uri)
        await recordBaseline(for: [uri])
    }

    /// Stops polling `uri` for a handshake client, and forgets its snapshot so that a later
    /// subscription starts from the state at that time instead of reporting a stale change.
    func unsubscribe(_ uri: String) {
        legacy.remove(uri)
        guard !modern.contains(uri) else { return }
        snapshots[uri] = nil
        generations[uri, default: 0] += 1
    }

    /// Narrows a listen filter to the watched resources and records the current state of the
    /// ones it subscribes to for the first time.
    func authorize(_ filter: SubscriptionFilter) async -> SubscriptionFilter {
        var result = filter
        let uris = filter.resourceSubscriptions?.filter(allowed.contains)
        result.resourceSubscriptions = uris
        modern.formUnion(uris ?? [])
        await recordBaseline(for: uris ?? [])
        return result
    }

    func register(on server: Server) async {
        guard !allowed.isEmpty else { return }
        await server.setHandler(for: SubscribeToResource.self) { params, _ in
            try await self.subscribe(params.uri)
            return .init()
        }
        await server.setHandler(for: UnsubscribeFromResource.self) { params, _ in
            await self.unsubscribe(params.uri)
            return .init()
        }
        await server.setSubscriptionAuthorizer { filter, _ in
            await self.authorize(filter)
        }
    }

    /// Records `value` as the latest state of `uri`, and says whether it differs from the
    /// previous one. The first state seen is a baseline, not a change.
    func changed(_ uri: String, value: Value) -> Bool {
        guard let previous = snapshots.updateValue(value, forKey: uri) else { return false }
        return previous != value
    }

    /// Reads each subscribed resource once and notifies for the ones that changed.
    ///
    /// A failed read is logged and skipped; the resource is read again on the next pass.
    func poll(notify: Notifier) async {
        for uri in subscribed.sorted() {
            if Task.isCancelled { return }
            do {
                if try await refresh(uri) {
                    try await notify(uri)
                }
            } catch {
                if Task.isCancelled { return }
                logger.error("Polling \(uri) failed: \(error.localizedDescription)")
            }
        }
    }

    /// Polls every `interval` until the task is cancelled.
    func watch(on server: Server, interval: Duration = .seconds(300)) async {
        while !Task.isCancelled && !allowed.isEmpty {
            await poll { uri in
                try await server.notify(ResourceUpdatedNotification.message(uri: uri))
            }
            try? await Task.sleep(for: interval)
        }
    }

    /// Reads the resources in `uris` that have no snapshot yet. A failed read leaves the
    /// baseline to the next poll.
    private func recordBaseline(for uris: [String]) async {
        for uri in uris.sorted() where snapshots[uri] == nil {
            do {
                _ = try await refresh(uri)
            } catch {
                if Task.isCancelled { return }
                logger.error("Reading \(uri) for a new subscription failed: \(error.localizedDescription)")
            }
        }
    }

    /// Reads `uri` and records its state, saying whether it changed. A read that finishes
    /// after its subscription ended or was replaced is discarded and reports no change.
    private func refresh(_ uri: String) async throws -> Bool {
        let generation = generations[uri, default: 0]
        let result = try await read(uri)
        guard subscribed.contains(uri), generations[uri, default: 0] == generation else { return false }
        guard case .text(let text) = result.contents.first?.body else { return false }
        let value = try JSONDecoder().decode(Value.self, from: Data(text.utf8))
        return changed(uri, value: value)
    }
}
