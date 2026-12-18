import AppStoreConnectKit
import Foundation
import MCP

actor StatusMonitor {
    nonisolated let allowed: Set<String>
    private var modern: Set<String> = []
    private var legacy: Set<String> = []
    private var snapshots: [String: Value] = [:]

    init(_ setting: String = "") throws {
        let uris = Set(setting.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        let supported = ServerResources.specs.filter { ["submission-status", "testflight-status", "builds"].contains($0.name) }
        guard uris.count <= 4, uris.allSatisfy({ uri in supported.contains { $0.match(uri) != nil } }) else {
            throw ASCError.invalidConfiguration(reason: "ASC_WATCH_URIS accepts up to four build, submission or TestFlight resource URIs.")
        }
        allowed = uris
    }

    func subscribe(_ uri: String) throws {
        guard allowed.contains(uri) else { throw MCPError.invalidParams("Resource not configured for monitoring.") }
        legacy.insert(uri)
    }

    func unsubscribe(_ uri: String) { legacy.remove(uri) }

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

    func changed(_ uri: String, value: Value) -> Bool {
        guard let previous = snapshots.updateValue(value, forKey: uri) else { return false }
        return previous != value
    }

    func watch(on server: Server) async {
        while !Task.isCancelled && !allowed.isEmpty {
            for uri in allowed.sorted() {
                if Task.isCancelled { return }
                do {
                    let result = try await ServerResources.read(uri: uri)
                    guard case .text(let text) = result.contents.first?.body else { continue }
                    let value = try JSONDecoder().decode(Value.self, from: Data(text.utf8))
                    if changed(uri, value: value), legacy.contains(uri) || modern.contains(uri) {
                        try await server.notify(ResourceUpdatedNotification.message(uri: uri))
                    }
                } catch {
                    if Task.isCancelled { return }
                }
            }
            try? await Task.sleep(for: .seconds(300))
        }
    }
}
