import Foundation

// The SDK's awaited `HKHealthStore` calls go through these two functions rather than
// HealthKit's `async` methods. A customer's app was killed at start-up by a HealthKit
// completion handler that was called a second time, after the task awaiting it had
// finished (see `withSingleCompletion`). What made HealthKit repeat the call is not
// known, so each repeat is also posted as an error, naming the call it came from.

/// Awaits a HealthKit call that reports `(success, error)`, taking only the first call
/// of its completion handler.
///
/// - Parameters:
///   - operationName: The HealthKit call, and its subject where it has one, e.g.
///     `enableBackgroundDelivery(steps)`.
///   - logger: Receives one error for each repeated call of the handler.
///   - start: Makes the HealthKit call, passing it the completion handler it is given.
///
/// The error logger posts each origin once per session, so `file`, `function` and
/// `line` default to the caller's: every call site reports its repeats under its own.
func awaitHealthKitSuccess(
    of operationName: String,
    logger: ErrorLoggerProtocol?,
    file: String = #fileID,
    function: String = #function,
    line: UInt = #line,
    _ start: (_ completion: @escaping @Sendable (Bool, Error?) -> Void) -> Void
) async throws {
    try await withSingleCompletion(
        of: operationName,
        onRepeat: { reportRepeatedHealthKitCompletion($0, logger: logger, file: file, function: function, line: line) }
    ) { complete in
        start { success, error in
            complete(.completion(success: success, error: error, of: operationName))
        }
    }
}

/// Awaits a HealthKit call that reports `(value, error)`, taking only the first call of
/// its completion handler. See `awaitHealthKitSuccess` for the parameters.
func awaitHealthKitValue<Value: Sendable>(
    of operationName: String,
    logger: ErrorLoggerProtocol?,
    file: String = #fileID,
    function: String = #function,
    line: UInt = #line,
    _ start: (_ completion: @escaping @Sendable (Value, Error?) -> Void) -> Void
) async throws -> Value {
    try await withSingleCompletion(
        of: operationName,
        onRepeat: { reportRepeatedHealthKitCompletion($0, logger: logger, file: file, function: function, line: line) }
    ) { complete in
        start { value, error in
            complete(.completion(value: value, error: error))
        }
    }
}

private func reportRepeatedHealthKitCompletion(
    _ repeated: RepeatedCompletion,
    logger: ErrorLoggerProtocol?,
    file: String,
    function: String,
    line: UInt
) {
    let message = "HealthKit repeated a completion. \(repeated.message)"
    Sahha.log("[HealthKit] \(message)")
    // The origin is the awaiting call site, not this helper, which all six share.
    logger?.postError(SahhaError(message: message, file: file, function: function, line: line))
}
