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
/// on the session's delegate queue, resumes the continuation from the first completion only, and
/// hands `cancel()` to a Dispatch queue so it never runs under the runtime's lock. It records the
/// task for its cancellation handler only after resuming it, so a cancel never reaches a task that
/// has not started. Every request this module sends goes through it on swift-corelibs-foundation,
/// via `URLSession.cancellationSafeData(for:)`.
enum CancellationSafeRequest {
    /// The completion handler a `URLSession` task factory receives.
    typealias Completion = @Sendable (Data?, URLResponse?, (any Error)?) -> Void

    /// Creates a task with `makeTask`, resumes it, and returns its body and response.
    ///
    /// The continuation is resumed exactly once, from the task's first completion, except when
    /// the awaiting task is already cancelled before any task is created: then no request is sent
    /// and `URLError(.cancelled)` is thrown. A session whose delegate queue runs operations
    /// concurrently can deliver a second completion for a task cancelled as it completes; that
    /// one is dropped. swift-corelibs-foundation 6.3 still traps on its own then, removing the
    /// task from its registry twice, so a session there needs a serial delegate queue.
    ///
    /// The task is resumed before it is recorded for the cancellation handler, so a cancellation
    /// that arrives while the request runs, or between creating the task and recording it,
    /// cancels the task off the runtime's lock and only after it has started. The request then
    /// completes with `URLError(.cancelled)`, or with its response if that was already on its
    /// way. A cancellation after completion does nothing.
    ///
    /// - Parameter makeTask: Creates, without resuming, the task for the request, passing the
    ///   given completion handler to `URLSession`. Called at most once.
    /// - Returns: The response body (empty when the session reports none) and the response.
    static func run<RequestTask: CancellableRequestTask>(
        _ makeTask: (@escaping Completion) -> RequestTask
    ) async throws -> (Data, URLResponse) {
        let state = RequestState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !state.isCancelled else {
                    continuation.resume(throwing: URLError(.cancelled))
                    return
                }
                let task = makeTask { data, response, error in
                    guard state.finish() else { return }
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let response {
                        continuation.resume(returning: (data ?? Data(), response))
                    } else {
                        continuation.resume(throwing: URLError(.badServerResponse))
                    }
                }
                task.resume()
                if !state.attach(task) {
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
    static func cancel(_ task: some CancellableRequestTask) {
        DispatchQueue.global().async {
            task.cancel()
        }
    }
}

/// The task ``CancellationSafeRequest/run(_:)`` sends a request with: a `URLSessionTask` for
/// every request this module sends.
protocol CancellableRequestTask: Sendable {
    /// Starts the request.
    func resume()

    /// Stops the request; a task that has not completed then completes with
    /// `URLError(.cancelled)`.
    func cancel()
}

extension URLSessionTask: CancellableRequestTask {}

/// Where one ``CancellationSafeRequest/run(_:)`` call is, shared by its body, its completion
/// handler, and its cancellation handler.
///
/// The lock only guards this state: no method calls into `URLSession` while holding it.
private final class RequestState: Sendable {
    private enum Phase {
        /// No task is recorded yet and nothing has been cancelled.
        case waiting
        /// The task is resumed and recorded and has not completed.
        case running(any CancellableRequestTask)
        /// The awaiting task was cancelled before the request completed.
        case cancelled
        /// The task completed; a later completion for it is dropped.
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

    /// Records the task once it has been resumed, so a cancellation from now on cancels it.
    /// Returns `false` when the awaiting task was cancelled in the meantime, so the caller cancels
    /// the task itself. A task that has already completed is not recorded.
    func attach(_ task: any CancellableRequestTask) -> Bool {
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
    ///
    /// Returns `true` for the first completion only: the caller resumes the continuation then,
    /// and drops any later completion the session delivers for the same task.
    func finish() -> Bool {
        phase.withLock { phase in
            if case .finished = phase { return false }
            phase = .finished
            return true
        }
    }

    /// Marks the request cancelled and returns the running task to cancel, if there is one.
    func cancel() -> (any CancellableRequestTask)? {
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
    /// `data(for:delegate:)`, whose cancellation does not block.
    ///
    /// - Parameters:
    ///   - request: The request to send.
    ///   - redirectGuard: Decides which redirects are followed, as the task's own delegate on
    ///     both platforms. `nil` leaves redirects to the session.
    /// - Returns: The response body and the response.
    func cancellationSafeData(
        for request: URLRequest,
        redirectGuard: RedirectGuard? = nil
    ) async throws -> (Data, URLResponse) {
        #if canImport(FoundationNetworking)
        try await CancellationSafeRequest.run { completion in
            let task = dataTask(with: request, completionHandler: completion)
            // swift-corelibs-foundation asks the task's delegate about a redirect even for a
            // task with a completion handler; it must be set before the task is resumed.
            if let redirectGuard {
                task.delegate = redirectGuard
            }
            return task
        }
        #else
        try await data(for: request, delegate: redirectGuard)
        #endif
    }
}
