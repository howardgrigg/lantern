import Foundation
import Synchronization

/// Hands a non-Sendable reference across a `@Sendable` boundary. Only for
/// values that are actually used safely (a realtime block, an XPC connection
/// that is itself thread-safe, an object only touched on one queue).
public struct UnsafeSendable<T>: @unchecked Sendable {
    public let value: T
    public init(_ value: T) { self.value = value }
}

public struct TimeoutError: Error {}

/// Runs `body`, cancelling it and throwing `TimeoutError` after `duration`.
/// `body` must respond to cancellation (HaishinKit's connect/close do); for
/// callback APIs that can't be cancelled use `firstAnswer(within:orElse:_:)`.
public func withTimeout<T: Sendable>(_ duration: Duration, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: duration)
            throw TimeoutError()
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw TimeoutError() }
        return first
    }
}

/// Waits for the first of several callbacks to answer: `start` is handed an
/// `answer` function it can pass to any number of callbacks (a reply, an
/// error handler…). The first call wins and later ones are ignored. If
/// nothing answers within `timeout`, the result is `fallback`.
public func firstAnswer<T: Sendable>(within timeout: Duration, orElse fallback: T,
                                     _ start: (@escaping @Sendable (T) -> Void) -> Void) async -> T {
    let once = OnceContinuation<T>()
    let timer = Task {
        try await Task.sleep(for: timeout)
        once.resume(fallback)
    }
    defer { timer.cancel() }
    return await withCheckedContinuation { (c: CheckedContinuation<T, Never>) in
        once.set(c)
        start { once.resume($0) }
    }
}

/// Resumes a continuation exactly once, even if the answer arrives before
/// the continuation is set.
private final class OnceContinuation<T: Sendable>: Sendable {
    private let state = Mutex<(CheckedContinuation<T, Never>?, T?)>((nil, nil))

    func set(_ c: CheckedContinuation<T, Never>) {
        let early: T? = state.withLock { s in
            if let v = s.1 { return v }
            s.0 = c
            return nil
        }
        if let early { c.resume(returning: early) }
    }

    func resume(_ value: T) {
        let c: CheckedContinuation<T, Never>? = state.withLock { s in
            guard s.1 == nil else { return nil }
            s.1 = value
            let c = s.0
            s.0 = nil
            return c
        }
        c?.resume(returning: value)
    }
}
