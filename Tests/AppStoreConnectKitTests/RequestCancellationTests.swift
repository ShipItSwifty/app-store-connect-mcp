import Dispatch
import Foundation
import Synchronization
import Testing

@testable import AppStoreConnectKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Resumes a continuation once, from whichever caller gets there first.
private final class FirstOutcome<Value: Sendable>: Sendable {
    private let continuation = Mutex<CheckedContinuation<Value?, Never>?>(nil)

    init(_ continuation: CheckedContinuation<Value?, Never>) {
        self.continuation.withLock { $0 = continuation }
    }

    func resolve(_ value: Value?) {
        continuation.withLock { $0.take() }?.resume(returning: value)
    }
}

/// The value of `work`, or `nil` when it has not finished within `seconds`.
///
/// The work runs in an unstructured task and the limit on a Dispatch timer, so a deadlock inside
/// the work fails the test instead of holding the suite: a structured child that never returns
/// would keep its parent waiting too.
private func value<Value: Sendable>(
    withinSeconds seconds: Int,
    _ work: @escaping @Sendable () async -> Value
) async -> Value? {
    await withCheckedContinuation { continuation in
        let outcome = FirstOutcome(continuation)
        Task {
            outcome.resolve(await work())
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(seconds)) {
            outcome.resolve(nil)
        }
    }
}

/// A flag the mock handler sets and clears from the URLSession work queue.
private final class Flag: Sendable {
    private let value = Mutex(false)

    func set() {
        value.withLock { $0 = true }
    }

    func take() -> Bool {
        value.withLock { value in
            defer { value = false }
            return value
        }
    }
}

/// Counts the requests that reach the mock.
private final class RequestCounter: Sendable {
    private let value = Mutex(0)

    var count: Int {
        value.withLock { $0 }
    }

    func record() {
        value.withLock { $0 += 1 }
    }

    /// Waits until at least one request has reached the mock.
    func waitForFirst() async throws {
        for _ in 0..<500 where count == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(count > 0, "the request never reached the mock")
    }
}

/// Cancels the current task, so whatever it awaits next starts out cancelled.
private func cancelCurrentTask() {
    withUnsafeCurrentTask { $0?.cancel() }
}

private func isCancellation(_ error: (any Error)?) -> Bool {
    (error as? URLError)?.code == .cancelled
}

/// Runs each of `deliveries` on its own thread, releasing them together once every thread has
/// started, and leaves `finished` once per delivery as it returns.
private func deliverConcurrently(_ deliveries: [@Sendable () -> Void], finished: DispatchGroup) {
    let started = DispatchGroup()
    for _ in deliveries {
        started.enter()
        finished.enter()
    }
    for deliver in deliveries {
        Thread {
            started.leave()
            started.wait()
            deliver()
            finished.leave()
        }
        .start()
    }
}

/// A task that sends nothing and records when it is started and cancelled.
///
/// It completes the way swift-corelibs-foundation completes a `URLSessionTask` for a URL no
/// protocol handles: a `cancel()` after `resume()` completes it with `URLError.cancelled`, and a
/// `cancel()` before `resume()` leaves it never completing. Its `resume()` first cancels the
/// awaiting task and gives a cancellation handler that already holds this task time to cancel
/// it, so a cancel that could reach the task before it starts does.
private final class StartOrderTask: CancellableRequestTask {
    enum Event: Sendable, Equatable {
        case resumed
        case cancelled
    }

    private let completion: CancellationSafeRequest.Completion
    private let recorded = Mutex<[Event]>([])
    private let cancelSeen = DispatchSemaphore(value: 0)

    init(completion: @escaping CancellationSafeRequest.Completion) {
        self.completion = completion
    }

    var events: [Event] {
        recorded.withLock { $0 }
    }

    func resume() {
        cancelCurrentTask()
        _ = cancelSeen.wait(timeout: .now() + .milliseconds(200))
        recorded.withLock { $0.append(.resumed) }
    }

    func cancel() {
        let started = recorded.withLock { events in
            defer { events.append(.cancelled) }
            return events.contains(.resumed)
        }
        cancelSeen.signal()
        if started {
            completion(nil, nil, URLError(.cancelled))
        }
    }
}

/// Waits until every `enter()` on `group` has been matched by a `leave()`.
private func waitFor(_ group: DispatchGroup) async {
    await withCheckedContinuation { continuation in
        group.notify(queue: .global()) {
            continuation.resume()
        }
    }
}

private func makeCancellationClient(
    session: URLSession,
    retryPolicy: TransientRetryPolicy = .disabled
) -> AppStoreConnectClient {
    AppStoreConnectClient(
        keyID: "KEY",
        issuerID: "ISSUER",
        privateKeyData: Data("placeholder".utf8),
        session: session,
        tokenProvider: { "test-token" },
        retryPolicy: retryPolicy
    )
}

extension Result {
    /// The error of a failed result, or `nil`.
    fileprivate var error: Failure? {
        guard case .failure(let error) = self else { return nil }
        return error
    }
}

@Suite("Request cancellation", .serialized)
struct RequestCancellationTests {
    /// Iterations of the cancel-while-completing race. Roughly half of them order the requests so
    /// the race is reached, and each of those costs the mock's 2 ms hold on the work queue.
    static let raceIterations = 300

    /// Requests that each receive two completions from two threads at once.
    static let concurrentCompletionIterations = 200

    private static let url = URL(string: "https://api.example.test/v1/resource")

    /// Two requests in parallel through the client; the first fails, so leaving the `async let`
    /// scope cancels the second while its response is being delivered. swift-corelibs-foundation's
    /// async `URLSession.data(for:)` deadlocks on exactly this: its cancellation handler blocks on
    /// the session's work queue while holding the task's status lock, and the work queue is
    /// resuming that same task.
    @Test("A request cancelled while its response is delivered does not deadlock")
    func cancelWhileCompleting() async throws {
        let failureAnswered = Flag()
        let session = makeMockSession { request in
            if request.url?.path.hasSuffix("/fails") == true {
                failureAnswered.set()
                return .error(statusCode: 400, body: #"{"errors":[{"detail":"rejected"}]}"#)
            }
            // Holding the work queue while the failure reaches the caller makes the
            // cancellation arrive while this response is still being delivered.
            if failureAnswered.take() {
                Thread.sleep(forTimeInterval: 0.002)
            }
            return .json(["data": []])
        }
        let client = makeCancellationClient(session: session)

        let finished = await value(withinSeconds: 30) {
            for _ in 0..<Self.raceIterations {
                async let failing = client.getRaw("/v1/fails")
                async let succeeding = client.getRaw("/v1/succeeds")
                _ = try? await (failing, succeeding)
            }
            return true
        }
        #expect(
            finished == true,
            "\(Self.raceIterations) cancelled request pairs did not finish within 30 seconds: a request deadlocked"
        )
    }

    @Test("The helper returns the body and response of a completed request")
    func helperCompletes() async throws {
        let url = try #require(Self.url)
        let session = makeMockSession { _ in .json(["data": []]) }

        let (data, response) = try await CancellationSafeRequest.run { completion in
            session.dataTask(with: URLRequest(url: url), completionHandler: completion)
        }
        #expect(String(decoding: data, as: UTF8.self) == #"{"data":[]}"#)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
    }

    @Test("The session extension sends the request and returns its response")
    func sessionExtensionCompletes() async throws {
        let url = try #require(Self.url)
        let session = makeMockSession { _ in .error(statusCode: 404, body: "missing") }

        let (data, response) = try await session.cancellationSafeData(for: URLRequest(url: url))
        #expect(String(decoding: data, as: UTF8.self) == "missing")
        #expect((response as? HTTPURLResponse)?.statusCode == 404)
    }

    @Test("The helper passes a transport error through")
    func helperTransportError() async throws {
        let url = try #require(Self.url)
        let session = makeMockSession { _ in .failure(.timedOut) }

        let error = await #expect(throws: URLError.self) {
            try await CancellationSafeRequest.run { completion in
                session.dataTask(with: URLRequest(url: url), completionHandler: completion)
            }
        }
        #expect(error?.code == .timedOut)
    }

    @Test("An already cancelled task sends no request and throws URLError.cancelled")
    func helperCancelledBeforeStart() async throws {
        let url = try #require(Self.url)
        let requests = RequestCounter()
        let session = makeMockSession { _ in
            requests.record()
            return .json([:])
        }
        let tasksCreated = Mutex(0)

        let result = await Task {
            cancelCurrentTask()
            return try await CancellationSafeRequest.run { completion in
                tasksCreated.withLock { $0 += 1 }
                return session.dataTask(with: URLRequest(url: url), completionHandler: completion)
            }
        }.result
        #expect(isCancellation(result.error))
        #expect(tasksCreated.withLock { $0 } == 0)
        #expect(requests.count == 0)
    }

    /// The cancel arrives before the task is resumed or recorded; the helper resumes the task
    /// first and only then cancels it.
    @Test("A cancel between creating the task and recording it still cancels the request")
    func helperCancelledWhileCreatingTask() async throws {
        let url = try #require(Self.url)
        let session = makeMockSession { _ in .stall }

        let task = Task {
            try await CancellationSafeRequest.run { completion in
                let task = session.dataTask(with: URLRequest(url: url), completionHandler: completion)
                cancelCurrentTask()
                return task
            }
        }
        let result = await value(withinSeconds: 10) { await task.result }
        let failure = try #require(result, "the cancelled request never finished").error
        #expect(isCancellation(failure))
    }

    /// On swift-corelibs-foundation a task cancelled before it is resumed may never complete, so
    /// a cancellation that arrives while the task is being started must not reach it until
    /// `resume()` has returned.
    @Test("A cancel while the task is being started reaches it only after it has started")
    func helperCancelledWhileStarting() async throws {
        let created = Mutex<StartOrderTask?>(nil)

        let task = Task {
            try await CancellationSafeRequest.run { completion in
                let task = StartOrderTask(completion: completion)
                created.withLock { $0 = task }
                return task
            }
        }
        let result = await value(withinSeconds: 10) { await task.result }
        let startOrder = try #require(created.withLock { $0 }, "no task was created")
        #expect(startOrder.events == [.resumed, .cancelled])
        let failure = try #require(result, "the request cancelled while starting never finished").error
        #expect(isCancellation(failure))
    }

    @Test("A cancel after the request finished does nothing and the response is returned once")
    func helperCancelledAfterFinishing() async throws {
        let url = try #require(Self.url)
        let session = makeMockSession { _ in .stall }
        defer { session.invalidateAndCancel() }
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))

        let (data, returned) = try await Task {
            try await CancellationSafeRequest.run { completion in
                // A task whose own completion is ignored, so the only completion is this one,
                // delivered before the task is recorded and followed by a cancellation.
                let task = session.dataTask(with: URLRequest(url: url)) { _, _, _ in }
                completion(Data("done".utf8), response, nil)
                cancelCurrentTask()
                return task
            }
        }.value
        #expect(String(decoding: data, as: UTF8.self) == "done")
        #expect((returned as? HTTPURLResponse)?.statusCode == 200)
    }

    /// A session whose delegate queue runs operations concurrently can complete a task twice when
    /// it is cancelled as its response is delivered: once with the response and once with
    /// `URLError.cancelled`. The first completion decides the result and the second is dropped;
    /// resuming the continuation for both would stop the process.
    @Test("A second completion for the same request is dropped", arguments: [true, false])
    func helperSecondCompletion(responseFirst: Bool) async throws {
        let url = try #require(Self.url)
        let session = makeMockSession { _ in .stall }
        defer { session.invalidateAndCancel() }
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))

        let result = await Task {
            try await CancellationSafeRequest.run { completion in
                let task = session.dataTask(with: URLRequest(url: url)) { _, _, _ in }
                let deliveries: [@Sendable () -> Void] = [
                    { completion(Data("done".utf8), response, nil) },
                    { completion(nil, nil, URLError(.cancelled)) },
                ]
                for deliver in responseFirst ? deliveries : deliveries.reversed() {
                    deliver()
                }
                return task
            }
        }.result
        if responseFirst {
            let (data, returned) = try result.get()
            #expect(String(decoding: data, as: UTF8.self) == "done")
            #expect((returned as? HTTPURLResponse)?.statusCode == 200)
        } else {
            #expect(isCancellation(result.error))
        }
    }

    /// Two completions for one request delivered from two threads at the same moment, as a
    /// concurrent delegate queue can: exactly one of them is returned, whichever came first.
    @Test("Two completions delivered at once resume the request once")
    func helperConcurrentCompletions() async throws {
        let url = try #require(Self.url)
        let session = makeMockSession { _ in .stall }
        defer { session.invalidateAndCancel() }
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))

        for _ in 0..<Self.concurrentCompletionIterations {
            let delivered = DispatchGroup()
            let result = await Task {
                try await CancellationSafeRequest.run { completion in
                    let task = session.dataTask(with: URLRequest(url: url)) { _, _, _ in }
                    deliverConcurrently(
                        [
                            { completion(Data("done".utf8), response, nil) },
                            { completion(nil, nil, URLError(.cancelled)) },
                        ],
                        finished: delivered
                    )
                    return task
                }
            }.result
            // The dropped completion must have run too before the next iteration starts.
            await waitFor(delivered)
            switch result {
            case .success(let (data, _)):
                #expect(String(decoding: data, as: UTF8.self) == "done")
            case .failure(let error):
                #expect(isCancellation(error), "unexpected error: \(error)")
            }
        }
    }

    @Test("A completion with neither a response nor an error is a bad server response")
    func helperMissingResponse() async throws {
        let url = try #require(Self.url)
        let session = makeMockSession { _ in .stall }
        defer { session.invalidateAndCancel() }

        let error = await #expect(throws: URLError.self) {
            try await CancellationSafeRequest.run { completion in
                let task = session.dataTask(with: URLRequest(url: url)) { _, _, _ in }
                completion(nil, nil, nil)
                return task
            }
        }
        #expect(error?.code == .badServerResponse)
    }

    @Test("Cancelling a request in flight stops it with URLError.cancelled")
    func helperCancelledInFlight() async throws {
        let url = try #require(Self.url)
        let requests = RequestCounter()
        let session = makeMockSession { _ in
            requests.record()
            return .stall
        }

        let task = Task {
            try await CancellationSafeRequest.run { completion in
                session.dataTask(with: URLRequest(url: url), completionHandler: completion)
            }
        }
        try await requests.waitForFirst()
        task.cancel()
        let result = await value(withinSeconds: 10) { await task.result }
        let failure = try #require(result, "the cancelled request never finished").error
        #expect(isCancellation(failure))
    }

    /// A cancelled request reaches the caller as `URLError.cancelled`, unwrapped, and is not
    /// retried even though the policy retries every GET failure it can.
    @Test("A cancelled client request fails with URLError.cancelled and is not retried", arguments: ["get", "download"])
    func clientCancelledInFlight(kind: String) async throws {
        let requests = RequestCounter()
        let session = makeMockSession { request in
            // The artifact list names the download host; only the request under test stalls.
            if request.url?.path.hasSuffix("/artifacts") == true {
                return artifactsNaming("https://artifacts.example.test/build.log")
            }
            requests.record()
            return .stall
        }
        let client = makeCancellationClient(
            session: session,
            retryPolicy: TransientRetryPolicy(maxAttempts: 3, baseDelay: .milliseconds(1), maxDelay: .milliseconds(5))
        )

        let task = Task {
            if kind == "get" {
                return try await client.getRaw("/v1/apps")
            }
            _ = try await client.ciArtifacts(buildActionID: "act-1")
            return try await client.downloadArtifact(from: "https://artifacts.example.test/build.log")
        }
        try await requests.waitForFirst()
        task.cancel()
        let result = await value(withinSeconds: 10) { await task.result }
        let failure = try #require(result, "the cancelled request never finished").error
        #expect(isCancellation(failure), "unexpected error: \(String(describing: failure))")
        #expect(requests.count == 1)
    }

    @Test("An already cancelled client call sends nothing")
    func clientCancelledBeforeStart() async throws {
        let requests = RequestCounter()
        let session = makeMockSession { _ in
            requests.record()
            return .json(["data": []])
        }
        let client = makeCancellationClient(session: session)

        let result = await Task {
            cancelCurrentTask()
            return try await client.getRaw("/v1/apps")
        }.result
        #expect(isCancellation(result.error), "unexpected error: \(String(describing: result.error))")
        #if canImport(FoundationNetworking)
        #expect(requests.count == 0)
        #endif
    }

    /// The uploader's retry wrapper catches the cancelled part, and its backoff sleep then throws
    /// `CancellationError`, so the part is never sent again and that is what reaches the caller.
    @Test("A cancelled part upload is not sent again")
    func uploadCancelledInFlight() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ascmcp-cancel-\(UUID().uuidString).bin")
        try Data(repeating: 7, count: 32).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let requests = RequestCounter()
        let session = makeMockSession { _ in
            requests.record()
            return .stall
        }
        let reservation = UploadReservation(
            id: "res-cancel",
            operations: [UploadOperation(method: "PUT", url: "https://uploads.example.test/part1", offset: 0, length: 32)]
        )
        let uploader = AssetUploader(session: session, retryPolicy: RetryPolicy(maxAttempts: 3, initialDelay: .milliseconds(1)))

        let task = Task {
            try await uploader.upload(fileURL: fileURL, to: reservation)
        }
        try await requests.waitForFirst()
        task.cancel()
        let result = await value(withinSeconds: 10) { await task.result }
        let failure = try #require(result, "the cancelled upload never finished").error
        #expect(failure is CancellationError, "unexpected error: \(String(describing: failure))")
        #expect(requests.count == 1)
    }
}
