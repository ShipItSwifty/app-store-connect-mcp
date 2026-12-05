import Dispatch
import Foundation
import Synchronization

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Runs a `URLSession` request so that cancelling the awaiting task cannot deadlock.
///
/// swift-corelibs-foundation's async `URLSession` methods install a cancellation handler that
/// calls `URLSessionTask.cancel()`, which waits synchronously on the session's work queue. The
/// Swift runtime runs a cancellation handler while holding the cancelled task's status lock, and
/// those async methods resume their continuation inline on that same work queue, which needs the
/// lock. A task cancelled while its response is being delivered (an `async let` sibling of a
/// request that threw, a task group child, a cancelled tool call) therefore hangs both threads.
///
/// ``run(_:)`` instead creates the task with a completion handler, so the response is delivered
/// on the session's delegate queue, resumes the continuation from that handler only, and hands
/// `cancel()` to a Dispatch queue so it never runs under the runtime's lock. Every request this
/// module sends goes through it on swift-corelibs-foundation, via
/// `URLSession.cancellationSafeData(for:)`.
enum CancellationSafeRequest {
    /// The completion handler a `URLSession` task factory receives.
    typealias Completion = @Sendable (Data?, URLResponse?, (any Error)?) -> Void

    /// Creates a task with `makeTask`, resumes it, and returns its body and response.
    ///
    /// The continuation is resumed exactly once, from the task's completion handler, except when
    /// the awaiting task is already cancelled before any task is created: then no request is sent
    /// and `URLError(.cancelled)` is thrown. A cancellation that arrives while the request runs,
    /// or between creating the task and recording it, cancels the `URLSessionTask` off the
    /// runtime's lock; the request then completes with `URLError(.cancelled)`, or with its
    /// response if that was already on its way. A cancellation after completion does nothing.
    ///
    /// - Parameter makeTask: Creates, without resuming, the task for the request, passing the
    ///   given completion handler to `URLSession`. Called at most once.
    /// - Returns: The response body (empty when the session reports none) and the response.
    static func run(_ makeTask: (@escaping Completion) -> URLSessionTask) async throws -> (Data, URLResponse) {
        let state = RequestState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !state.isCancelled else {
                    continuation.resume(throwing: URLError(.cancelled))
                    return
                }
                let task = makeTask { data, response, error in
                    state.finish()
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let response {
                        continuation.resume(returning: (data ?? Data(), response))
                    } else {
                        continuation.resume(throwing: URLError(.badServerResponse))
                    }
                }
                let cancelledMeanwhile = !state.attach(task)
                task.resume()
                if cancelledMeanwhile {
                    cancel(task)
                }
            }
        } onCancel: {
            if let task = state.cancel() {
                cancel(task)
            }
        }
    }

    /// Cancels `task` on a Dispatch queue rather than on the calling thread.
    ///
    /// Use it from a `withTaskCancellationHandler` `onCancel` closure: on
    /// swift-corelibs-foundation `URLSessionTask.cancel()` waits on the session's work queue,
    /// which must not happen while the runtime holds the cancelled task's status lock.
    ///
    /// - Parameter task: The task to cancel. Cancelling a finished task does nothing.
    static func cancel(_ task: URLSessionTask) {
        DispatchQueue.global().async {
            task.cancel()
        }
    }
}

/// Where one ``CancellationSafeRequest/run(_:)`` call is, shared by its body, its completion
/// handler, and its cancellation handler.
///
/// The lock only guards this state: no method calls into `URLSession` while holding it.
private final class RequestState: Sendable {
    private enum Phase {
        /// No `URLSessionTask` is recorded yet and nothing has been cancelled.
        case waiting
        /// The task is recorded and has not completed.
        case running(URLSessionTask)
        /// The awaiting task was cancelled before the request completed.
        case cancelled
        /// The completion handler ran.
        case finished
    }

    private let phase = Mutex(Phase.waiting)

    /// Whether the awaiting task was cancelled before a request was sent.
    var isCancelled: Bool {
        phase.withLock { phase in
            if case .cancelled = phase { return true }
            return false
        }
    }

    /// Records the task about to be resumed. Returns `false` when the awaiting task was cancelled
    /// in the meantime, so the caller cancels the task once it is running.
    func attach(_ task: URLSessionTask) -> Bool {
        phase.withLock { phase in
            switch phase {
            case .waiting:
                phase = .running(task)
                return true
            case .cancelled:
                return false
            case .running, .finished:
                return true
            }
        }
    }

    /// Marks the request complete, releasing the task so a later cancellation finds nothing.
    func finish() {
        phase.withLock { $0 = .finished }
    }

    /// Marks the request cancelled and returns the running task to cancel, if there is one.
    func cancel() -> URLSessionTask? {
        phase.withLock { phase in
            switch phase {
            case .waiting:
                phase = .cancelled
                return nil
            case .running(let task):
                phase = .cancelled
                return task
            case .cancelled, .finished:
                return nil
            }
        }
    }
}

extension URLSession {
    /// Loads `request` and returns its body and response, safe to cancel on every platform.
    ///
    /// Every request this module sends goes through here. On swift-corelibs-foundation it runs
    /// through ``CancellationSafeRequest/run(_:)``; on Apple platforms it is Foundation's own
    /// `data(for:)`, whose cancellation does not block.
    ///
    /// - Parameter request: The request to send.
    /// - Returns: The response body and the response.
    func cancellationSafeData(for request: URLRequest) async throws -> (Data, URLResponse) {
        #if canImport(FoundationNetworking)
        try await CancellationSafeRequest.run { completion in
            dataTask(with: request, completionHandler: completion)
        }
        #else
        try await data(for: request)
        #endif
    }
}
