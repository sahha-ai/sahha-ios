import Foundation

/// Configuration for upload behavior across the SDK
struct UploadConfig {
    /// Maximum chunk size in kilobytes
    let maxChunkKB: Int

    /// Maximum number of logs per chunk
    let maxLogsPerChunk: Int

    /// Maximum concurrent uploads
    let maxConcurrentUploads: Int

    /// Maximum retry attempts for failed uploads
    let maxRetries: Int

    /// How long an upload attempt waits for connectivity, when the device is
    /// offline, before it counts as failed.
    var connectivityTimeout: TimeInterval = 60

    /// How long to wait before the next attempt, given how many attempts at the
    /// chunk have failed so far. Tests pass a short delay to reach the end of the
    /// retries quickly.
    var retryDelay: @Sendable (_ failedAttempts: Int) -> TimeInterval = {
        UploadConfig.exponentialRetryDelay(afterFailedAttempts: $0)
    }

    /// Default configuration
    static let `default` = UploadConfig(
        maxChunkKB: 150,
        maxLogsPerChunk: 100,
        maxConcurrentUploads: 3,
        maxRetries: 10
    )

    /// The default `retryDelay`: 1, 2, 4 and 8 minutes, then 16 minutes each time.
    static func exponentialRetryDelay(afterFailedAttempts failedAttempts: Int) -> TimeInterval {
        let backoffExponent = Double(min(max(failedAttempts - 1, 0), 4))
        let waitMinutes = pow(2.0, backoffExponent)
        return min(TimeInterval.minutes(waitMinutes), TimeInterval.minutes(16))
    }
}
