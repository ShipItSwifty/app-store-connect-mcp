import AppStoreConnectKit
import Foundation
import MCP

actor AppCompletions {
    private var apps: [ASCApp] = []
    private var expires = ContinuousClock.now
    private var loading: Task<[ASCApp], Error>?

    func values(argument: String, prefix: String, makeClient: @escaping CITools.ClientProvider) async throws -> Complete.Result {
        if expires <= .now {
            if loading == nil { loading = Task { try await makeClient().apps().data } }
            let fetch = loading
            defer { loading = nil }
            apps = try await fetch?.value ?? []
            expires = .now.advanced(by: .seconds(60))
        }
        let matches = apps.compactMap { argument == "bundle_id" ? $0.attributes?.bundleId : $0.id }
            .filter { $0.lowercased().hasPrefix(prefix.lowercased()) }.sorted()
        return .init(values: Array(matches.prefix(100)), total: matches.count, hasMore: matches.count > 100)
    }

    static func register(on server: Server, makeClient: @escaping CITools.ClientProvider) async {
        let catalog = AppCompletions()
        for argument in ["app_id", "bundle_id"] {
            let prompts = ServerPrompts.specs.filter { $0.arguments.contains { $0.name == argument } }
                .map { CompletionReference.prompt(named: $0.name) }
            let templates = ServerResources.specs.filter { $0.uriTemplate.contains("{\(argument)}") }
                .map { CompletionReference.resource(uri: $0.uriTemplate) }
            for reference in prompts + templates {
                await server.addCompletion(for: reference, argument: argument) { params, _ in
                    try await catalog.values(argument: argument, prefix: params.argument.value, makeClient: makeClient)
                }
            }
        }
    }
}
