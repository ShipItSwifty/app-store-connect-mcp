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
actor StatusMonitor {
    /// Reads one resource. Tests substitute a stub.
    typealias Reader = @Sendable (String) async throws -> ReadResource.Result
    /// Tells subscribers that a resource changed. Tests substitute a recorder.
    typealias Notifier = @Sendable (String) async throws -> Void

    nonisolated let allowed: Set<String>
    private let logger: Logger
    private var legacy: Set<String> = []
    private var modern: Set<String> = []
    private var snapshots: [String: Value] = [:]

    init(_ setting: String = "", logger: Logger = Logger(label: "app-store-connect-mcp")) throws {
        let uris = Set(setting.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        let supported = ServerResources.specs.filter { ["submission-status", "testflight-status", "builds"].contains($0.name) }
        guard uris.count <= 4, uris.allSatisfy({ uri in supported.contains { $0.match(uri) != nil } }) else {
            throw ASCError.invalidConfiguration(reason: "ASC_WATCH_URIS accepts up to four build, submission or TestFlight resource URIs.")
        }
        allowed = uris
        self.logger = logger
    }

    /// The resources the next poll reads: every allowed URI a client subscribed to.
    var subscribed: Set<String> { legacy.union(modern) }

    func subscribe(_ uri: String) throws {
        guard allowed.contains(uri) else { throw MCPError.invalidParams("Resource not configured for monitoring.") }
        legacy.insert(uri)
    }

    /// Stops polling `uri` for a handshake client, and forgets its snapshot so that a later
    /// subscription starts from the state at that time instead of reporting a stale change.
    func unsubscribe(_ uri: String) {
        legacy.remove(uri)
        if !modern.contains(uri) { snapshots[uri] = nil }
    }

    func authorize(_ filter: SubscriptionFilter) -> SubscriptionFilter {
        var result = filter
        result.resourceSubscriptions = filter.resourceSubscriptions?.filter(allowed.contains)
        modern.formUnion(result.resourceSubscriptions ?? [])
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
    func poll(read: Reader, notify: Notifier) async {
        for uri in subscribed.sorted() {
            if Task.isCancelled { return }
            do {
                let result = try await read(uri)
                guard case .text(let text) = result.contents.first?.body else { continue }
                let value = try JSONDecoder().decode(Value.self, from: Data(text.utf8))
                if changed(uri, value: value), subscribed.contains(uri) {
                    try await notify(uri)
                }
            } catch {
                if Task.isCancelled { return }
                logger.error("Polling \(uri) failed: \(error.localizedDescription)")
            }
        }
    }

    /// Polls every `interval` until the task is cancelled.
    func watch(
        on server: Server, interval: Duration = .seconds(300),
        read: @escaping Reader = { try await ServerResources.read(uri: $0) }
    ) async {
        while !Task.isCancelled && !allowed.isEmpty {
            await poll(read: read) { uri in
                try await server.notify(ResourceUpdatedNotification.message(uri: uri))
            }
            try? await Task.sleep(for: interval)
        }
    }
}
