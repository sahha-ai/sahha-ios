import Foundation

/// A completion handler that was called again after it had delivered its result.
struct RepeatedCompletion: Sendable, Equatable {
    /// The call whose handler repeated, e.g. `enableBackgroundDelivery(steps)`.
    let operationName: String
    /// Calls of the handler so far, this one included: 2 for the first repeat.
    let callCount: Int
    /// What the first call delivered. The caller received this.
    let firstOutcome: String
    /// What this call carried. It was discarded.
    let repeatedOutcome: String
    /// Seconds from the first call to this one.
    let secondsSinceFirst: TimeInterval

    var message: String {
        let gap = String(format: "%.3f", secondsSinceFirst)
        return "The completion handler of \(operationName) was called \(callCount) times: first with \(firstOutcome), then \(gap) s later with \(repeatedOutcome). The repeat was ignored."
    }
}

/// Starts a completion-handler call and returns what the handler delivers, taking only
/// its first call.
///
/// Use this instead of the `async` form Swift generates for an Objective-C method with
/// a completion handler. That bridge resumes its continuation every time the handler
/// is called, and a second call resumes a task that has already moved on: memory
/// corruption when the module is built in Swift 5 mode, a deliberate trap in Swift 6
/// mode. Either way a framework calling back twice kills the host app. Here the first
/// call resumes the caller and every later one goes to `onRepeat`.
///
/// Like the bridge it replaces, this does not respond to cancellation and waits for as
/// long as the handler stays uncalled. Bound it with `withAbandoningTimeout` where
/// that can happen.
///
/// - Parameters:
///   - operationName: Names the call in a `RepeatedCompletion`.
///   - onRepeat: Called for each call of the handler after the first, on whatever
///     thread made it.
///   - start: Makes the call, giving it `complete` to call from its completion handler.
func withSingleCompletion<T: Sendable>(
    of operationName: String,
    onRepeat: @escaping @Sendable (RepeatedCompletion) -> Void,
    _ start: (_ complete: @escaping @Sendable (Result<T, Error>) -> Void) -> Void
) async throws -> T {
    let gate = SingleCompletionGate(operationName: operationName)
    return try await withCheckedThrowingContinuation { continuation in
        start { result in
            if let repeated = gate.admit(result) {
                onRepeat(repeated)
            } else {
                continuation.resume(with: result)
            }
        }
    }
}

/// Admits the first call of a completion handler and describes every later one.
private final class SingleCompletionGate: @unchecked Sendable {
    private let operationName: String
    private let lock = NSLock()
    private var callCount = 0
    private var firstOutcome = ""
    private var firstCallUptime: TimeInterval = 0

    init(operationName: String) {
        self.operationName = operationName
    }

    /// Returns nil for the first call, whose result the caller delivers, and a report
    /// for each call after it.
    func admit<T>(_ result: Result<T, Error>) -> RepeatedCompletion? {
        let outcome = Self.describe(result)
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        callCount += 1
        guard callCount > 1 else {
            firstOutcome = outcome
            firstCallUptime = now
            return nil
        }
        return RepeatedCompletion(
            operationName: operationName,
            callCount: callCount,
            firstOutcome: firstOutcome,
            repeatedOutcome: outcome,
            secondsSinceFirst: now - firstCallUptime
        )
    }

    private static func describe<T>(_ result: Result<T, Error>) -> String {
        switch result {
        case .success(let value):
            return T.self == Void.self ? "success" : "success (\(value))"
        case .failure(let error):
            let nsError = error as NSError
            return "failure (\(nsError.domain) \(nsError.code): \(nsError.localizedDescription))"
        }
    }
}

extension Result where Failure == Error {
    /// Reads an Objective-C `(value, error)` completion: the error if there is one,
    /// otherwise the value.
    static func completion(value: Success, error: Error?) -> Result {
        if let error { return .failure(error) }
        return .success(value)
    }
}

extension Result where Success == Void, Failure == Error {
    /// Reads an Objective-C `(success, error)` completion. The flag decides, as it does
    /// in Swift's own bridge: a failure throws the error it came with, and one that came
    /// with none throws an error naming the call.
    static func completion(success: Bool, error: Error?, of operationName: String) -> Result {
        if success { return .success(()) }
        return .failure(error ?? SahhaError(message: "\(operationName) failed without reporting an error."))
    }
}
