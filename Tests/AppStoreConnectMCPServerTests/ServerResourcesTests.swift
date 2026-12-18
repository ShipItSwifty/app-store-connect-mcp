import Foundation
import MCP
import Testing

@testable import AppStoreConnectKit
@testable import AppStoreConnectMCPServer

/// Covers the resource catalog: that every resource reads through a real read-only
/// tool whose arguments its URI supplies, URI matching, and what a read returns.
@Suite("ServerResources", .serialized)
struct ServerResourcesTests {
    private let readOnlySpecs = Dictionary(
        uniqueKeysWithValues: CITools.specs(writesEnabled: false).map { ($0.name, $0) }
    )

    @Test("URIs and names are unique, and fixed resources and templates partition the specs")
    func catalogIsConsistent() {
        let uris = ServerResources.specs.map(\.uriTemplate)
        #expect(Set(uris).count == uris.count)
        let names = ServerResources.specs.map(\.name)
        #expect(Set(names).count == names.count)
        #expect(ServerResources.resources.count + ServerResources.templates.count == ServerResources.specs.count)
        #expect(ServerResources.resources.allSatisfy { !$0.uri.contains("{") })
        #expect(ServerResources.templates.allSatisfy { $0.uriTemplate.contains("{") })
        #expect(ServerResources.specs.allSatisfy { $0.uriTemplate.hasPrefix("asc://") })
    }

    @Test("Every resource reads through a read-only tool, and its URI supplies that tool's arguments")
    func resourcesMapOntoReadOnlyTools() {
        for spec in ServerResources.specs {
            guard let tool = readOnlySpecs[spec.tool] else {
                Issue.record("\(spec.name) reads through \(spec.tool), which is not an advertised read-only tool")
                continue
            }
            let accepted = Set(tool.arguments.map(\.name))
            let required = Set(tool.arguments.filter(\.isRequired).map(\.name))
            let supplied = Set(spec.placeholders)
            #expect(supplied.isSubset(of: accepted), "\(spec.uriTemplate) binds arguments \(spec.tool) doesn't take")
            #expect(required.isSubset(of: supplied), "\(spec.uriTemplate) leaves required arguments of \(spec.tool) unbound")
        }
    }

    @Test("A URI binds its placeholders, percent-decoded, and nothing else matches")
    func matching() throws {
        let spec = try #require(ServerResources.specs.first { $0.name == "submission-status" })
        #expect(spec.match("asc://bundles/com.example.app/submission-status") == ["bundle_id": .string("com.example.app")])
        #expect(spec.match("asc://bundles/com.example%2Dapp/submission-status") == ["bundle_id": .string("com.example-app")])
        #expect(spec.match("asc://bundles//submission-status") == nil)
        #expect(spec.match("asc://bundles/com.example.app/testflight") == nil)
        #expect(spec.match("asc://bundles/com.example.app/submission-status/extra") == nil)

        let fixed = try #require(ServerResources.specs.first { $0.name == "apps" })
        #expect(fixed.match("asc://apps") == [:])
        #expect(fixed.match("asc://apps/123") == nil)
    }

    @Test("Reading a resource returns the tool's JSON under the requested URI")
    func readReturnsToolPayload() async throws {
        let client = makeMockMCPClient([
            jsonCanned(["data": []], headers: ["X-Rate-Limit": "user-hour-lim:3500;user-hour-rem:700"])
        ])
        let result = try await ServerResources.read(uri: "asc://rate-limit") { client }

        let content = try #require(result.contents.first)
        #expect(result.contents.count == 1)
        #expect(content.uri == "asc://rate-limit")
        #expect(content.mimeType == "application/json")
        #expect(content.payload?.contains("3500") == true)
    }

    @Test("A templated read passes the bound argument to the tool")
    func templatedReadPassesArguments() async throws {
        let client = makeMockMCPClient([
            jsonCanned(["data": [["id": "b1", "attributes": ["version": "42"]]]], pathContains: "app-7")
        ])
        let result = try await ServerResources.read(uri: "asc://apps/app-7/builds") { client }
        #expect(result.contents.first?.payload?.contains("b1") == true)
    }

    @Test("The rate-limit heads-up is not folded into a resource's contents")
    func headsUpIsDropped() async throws {
        let client = makeMockMCPClient([
            jsonCanned(["data": []], headers: ["X-Rate-Limit": "user-hour-lim:1000;user-hour-rem:50"])
        ])
        let result = try await ServerResources.read(uri: "asc://rate-limit") { client }
        #expect(result.contents.count == 1)
        #expect(result.contents.first?.payload?.contains("⚠️") == false)
    }

    @Test("An unknown URI is an invalid-params error")
    func unknownURI() async {
        await #expect(throws: MCPError.invalidParams("Unknown resource: asc://nope")) {
            _ = try await ServerResources.read(uri: "asc://nope") { makeMockMCPClient([]) }
        }
    }

    @Test("A failing read surfaces App Store Connect's message instead of an empty resource")
    func failingReadThrows() async {
        let client = makeMockMCPClient([.init(statusCode: 403, body: Data("forbidden for this role".utf8))])
        await #expect(throws: MCPError.self) {
            _ = try await ServerResources.read(uri: "asc://apps/app-1/ci/latest-failure") { client }
        }
    }
}

extension Resource.Content {
    fileprivate var payload: String? {
        guard case .text(let value) = body else { return nil }
        return value
    }
}

@Test("Watch lists reject unrelated resources and suppress unchanged snapshots")
func watchedResources() async throws {
    #expect(throws: (any Error).self) { try StatusMonitor("asc://apps") }
    let uri = "asc://apps/123/builds"
    let monitor = try StatusMonitor(uri, read: offline)
    try await monitor.subscribe(uri)
    #expect(await !monitor.changed(uri, value: ["state": "processing"]))
    #expect(await !monitor.changed(uri, value: ["state": "processing"]))
    #expect(await monitor.changed(uri, value: ["state": "ready"]))
}

private actor Recorder {
    private(set) var uris: [String] = []
    func record(_ uri: String) { uris.append(uri) }
}

private let offline: StatusMonitor.Reader = { _ in throw ASCError.invalidConfiguration(reason: "offline") }

/// Stands in for App Store Connect: every read returns `state`, and a read can be held open
/// until the test releases it, to interleave it with a subscription change.
private actor StatusSource {
    private(set) var reads: [String] = []
    private var state = "a"
    private var failing = false
    private var holdNext = false
    private var held: CheckedContinuation<String, Never>?

    var isHoldingRead: Bool { held != nil }

    func set(_ state: String, failing: Bool = false) {
        self.state = state
        self.failing = failing
    }

    func holdNextRead() { holdNext = true }

    func release(returning state: String) {
        held?.resume(returning: state)
        held = nil
    }

    func read(_ uri: String) async throws -> ReadResource.Result {
        reads.append(uri)
        if failing { throw ASCError.invalidConfiguration(reason: "offline") }
        var value = state
        if holdNext {
            holdNext = false
            value = await withCheckedContinuation { held = $0 }
        }
        return .init(contents: [.text(#"{"state":"\#(value)"}"#, uri: uri, mimeType: "application/json")])
    }
}

private func makeMonitor(_ uris: [String]) throws -> (StatusMonitor, StatusSource, Recorder, StatusMonitor.Notifier) {
    let source = StatusSource()
    let notified = Recorder()
    let monitor = try StatusMonitor(uris.joined(separator: ","), read: { try await source.read($0) })
    return (monitor, source, notified, { await notified.record($0) })
}

@Test("The monitor reads only subscribed resources and notifies when one changes")
func monitorPolling() async throws {
    let builds = "asc://apps/123/builds"
    let status = "asc://bundles/com.example.app/submission-status"
    let (monitor, source, notified, notify) = try makeMonitor([builds, status])

    await monitor.poll(notify: notify)
    #expect(await source.reads.isEmpty)

    try await monitor.subscribe(builds)
    #expect(await source.reads == [builds])
    await monitor.poll(notify: notify)
    #expect(await notified.uris.isEmpty)
    await source.set("b")
    await monitor.poll(notify: notify)
    #expect(await notified.uris == [builds])

    await monitor.unsubscribe(builds)
    #expect(await monitor.subscribed.isEmpty)
    await source.set("c")
    try await monitor.subscribe(builds)
    await monitor.poll(notify: notify)
    #expect(await notified.uris == [builds])
    #expect(await source.reads == [builds, builds, builds, builds, builds])
}

@Test("A change between subscribing and the first poll is reported")
func monitorBaselineAtSubscription() async throws {
    let builds = "asc://apps/123/builds"
    let (monitor, source, notified, notify) = try makeMonitor([builds])
    try await monitor.subscribe(builds)
    await source.set("b")
    await monitor.poll(notify: notify)
    #expect(await notified.uris == [builds])

    let status = "asc://bundles/com.example.app/submission-status"
    let (listening, listenSource, listenNotified, listenNotify) = try makeMonitor([status])
    _ = await listening.authorize(SubscriptionFilter(resourceSubscriptions: [status]))
    _ = await listening.authorize(SubscriptionFilter(resourceSubscriptions: [status]))
    #expect(await listenSource.reads == [status])
    await listenSource.set("b")
    await listening.poll(notify: listenNotify)
    #expect(await listenNotified.uris == [status])
}

@Test("A read that finishes after its subscription ended records nothing")
func monitorDiscardsExpiredRead() async throws {
    let builds = "asc://apps/123/builds"
    let (monitor, source, notified, notify) = try makeMonitor([builds])
    try await monitor.subscribe(builds)

    await source.holdNextRead()
    let polling = Task { await monitor.poll(notify: notify) }
    while await !source.isHoldingRead { await Task.yield() }
    await monitor.unsubscribe(builds)
    await source.release(returning: "stale")
    await polling.value

    await source.set("b")
    try await monitor.subscribe(builds)
    await monitor.poll(notify: notify)
    #expect(await notified.uris.isEmpty)

    await source.holdNextRead()
    let resubscribing = Task { await monitor.poll(notify: notify) }
    while await !source.isHoldingRead { await Task.yield() }
    await monitor.unsubscribe(builds)
    try await monitor.subscribe(builds)
    await source.release(returning: "stale")
    await resubscribing.value
    await monitor.poll(notify: notify)
    #expect(await notified.uris.isEmpty)
}

@Test("A listen filter is narrowed to the watched resources, and a failed read is skipped")
func monitorListenAndFailures() async throws {
    let builds = "asc://apps/123/builds"
    let (monitor, source, notified, notify) = try makeMonitor([builds])
    await source.set("a", failing: true)
    let filter = await monitor.authorize(SubscriptionFilter(resourceSubscriptions: [builds, "asc://apps/9/builds"]))
    #expect(filter.resourceSubscriptions == [builds])
    #expect(await monitor.subscribed == [builds])
    await #expect(throws: MCPError.self) { try await monitor.subscribe("asc://apps/9/builds") }

    await monitor.poll(notify: notify)
    await source.set("a")
    await monitor.poll(notify: notify)
    await source.set("b")
    await monitor.poll(notify: notify)
    #expect(await notified.uris == [builds])
}
