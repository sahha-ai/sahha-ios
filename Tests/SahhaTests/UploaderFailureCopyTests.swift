import Testing
import Foundation
import UIKit

@testable import Sahha

// Coverage for what an upload that fails leaves in the dead-letter queue.
//
// Every chunk has a file in the dead-letter queue from the moment it is enqueued,
// and the queue can only add files. Each failure path used to add another file
// and leave the first where it was:
//
// 1. Out of retries: a copy with the error, beside the original.
// 2. An upload that failed with the device now offline: a copy, beside the
//    original.
// 3. Offline at the start of an attempt: a copy for the wait. A wait that timed
//    out then took path 2 for a third file, and a loop stopped during the wait
//    left the copy behind.
//
// Nothing was uploaded twice: a later read of the queue queued every copy, the
// first was sent and the sent store dropped the rest. But each copy cost a wasted
// pass, the statistics counted a chunk two or three times, and a chunk that kept
// failing kept multiplying. A failure now leaves the chunk in the queue once.

// MARK: - Test doubles

/// Records the IDs of every upload the service is asked to make.
private final class UploadRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _uploads: [[String]] = []

    var uploads: [[String]] {
        lock.lock(); defer { lock.unlock() }
        return _uploads
    }

    func record(_ requests: [DataLogRequest]) {
        lock.lock(); defer { lock.unlock() }
        _uploads.append(requests.map(\.id))
    }
}

/// Stands in for `UIApplication`: grants background time for every loop and keeps
/// every expiration handler so a test can fire them.
@MainActor
private final class FakeBackgroundTaskProvider: BackgroundTaskProviding {
    private var nextIdentifier = 1
    private var expirationHandlers: [@MainActor @Sendable () -> Void] = []

    nonisolated init() {}

    func beginBackgroundTask(
        withName name: String,
        expirationHandler: @escaping @MainActor @Sendable () -> Void
    ) -> UIBackgroundTaskIdentifier {
        let identifier = UIBackgroundTaskIdentifier(rawValue: nextIdentifier)
        nextIdentifier += 1
        expirationHandlers.append(expirationHandler)
        return identifier
    }

    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {}

    /// Fires every expiration handler, as UIKit does when background time runs out.
    func expire() {
        for handler in expirationHandlers {
            handler()
        }
    }
}

/// Stops the upload loop as it posts the error for a chunk that has run out of
/// retries: after the loop has decided the chunk failed, before it writes the
/// failure to the dead-letter queue. That is where the end of the app's background
/// time lands if it comes at that moment. The error is posted from the loop's own
/// task, so cancelling the current task stops the loop as the expiration handler
/// does.
private final class LoopStoppingErrorLogger: ErrorLoggerProtocol, @unchecked Sendable {
    func postError(_ error: Error, file: StaticString, function: StaticString, line: UInt) {
        guard "\(error)".contains("Max retry attempts exceeded") else { return }
        withUnsafeCurrentTask { $0?.cancel() }
    }
}

/// Tears the uploader down between the loop's check that it is not disposed and
/// its write of an upload failure to the dead-letter queue.
///
/// The loop posts the failure after that check, then asks the network monitor
/// whether the device is offline, then writes. So as the failure is posted, this
/// keeps the network monitor busy for a moment and starts the teardown. The
/// loop's question waits behind the busy monitor, and by the time it is answered
/// the teardown has purged the queue.
private final class DisposingErrorLogger: ErrorLoggerProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var target: (uploader: UnifiedUploader<DataLog, DataLogRequest>, monitor: NetworkMonitor)?
    private var _disposal: Task<Void, Never>?

    /// The teardown, once the loop has posted a failure.
    var disposal: Task<Void, Never>? {
        lock.lock(); defer { lock.unlock() }
        return _disposal
    }

    func disposeOnFailure(_ uploader: UnifiedUploader<DataLog, DataLogRequest>, monitor: NetworkMonitor) {
        lock.lock(); defer { lock.unlock() }
        target = (uploader, monitor)
    }

    func postError(_ error: Error, file: StaticString, function: StaticString, line: UInt) {
        lock.lock()
        let target = self.target
        self.target = nil
        lock.unlock()
        guard let target else { return }

        // This blocks the loop's thread until the monitor is busy. The limit is
        // there so that a test run short of threads can't hang here.
        let monitorIsBusy = DispatchSemaphore(value: 0)
        Task { await occupy(target.monitor, for: 0.3, signalling: monitorIsBusy) }
        _ = monitorIsBusy.wait(timeout: .now() + 2)

        let disposal = Task { await target.uploader.dispose() }
        lock.lock()
        _disposal = disposal
        lock.unlock()
    }
}

/// Keeps `monitor` busy: this runs on the monitor itself, so nothing else the
/// monitor is asked gets an answer until it returns.
private func occupy(_ monitor: isolated NetworkMonitor, for seconds: TimeInterval, signalling started: DispatchSemaphore) {
    started.signal()
    Thread.sleep(forTimeInterval: seconds)
}

/// A one-shot signal: `wait()` returns once `open()` has been called.
private actor Latch {
    private(set) var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters {
            waiter.resume()
        }
        waiters.removeAll()
    }
}

private func makeRequest(id: String) -> DataLogRequest {
    DataLogRequest(
        id: id,
        logType: "activity",
        dataType: "steps",
        value: 1,
        unit: "count",
        source: "test",
        recordingMethod: "automatic",
        deviceType: "iPhone",
        startDateTime: "2024-01-01T00:00:00.000",
        endDateTime: "2024-01-01T00:00:00.000",
        deviceId: "test-device"
    )
}

private func makeChunk(_ ids: [String]) -> UploadChunk<DataLogRequest> {
    UploadChunk(requests: ids.map { makeRequest(id: $0) }, sizeInBytes: 10, priority: .high)
}

/// Polls `condition` until it holds or `timeout` elapses; returns the final result.
private func waitUntil(timeout: Double = 5, _ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return await condition()
}

// MARK: - Tests

@Suite("Upload failure dead-letter copies")
struct UploaderFailureCopyTests {

    /// An uploader that retries a failed upload at once, instead of after the
    /// minute or more it waits in production.
    private func makeUploader(
        tempDir: URL,
        monitor: NetworkMonitor = NetworkMonitor(isConnected: true),
        provider: BackgroundTaskProviding = FakeBackgroundTaskProvider(),
        logger: ErrorLoggerProtocol = NoopErrorLogger(),
        maxRetries: Int = UploadConfig.default.maxRetries,
        connectivityTimeout: TimeInterval = UploadConfig.default.connectivityTimeout,
        uploadService: @escaping @Sendable ([DataLogRequest]) async throws -> Void
    ) -> UnifiedUploader<DataLog, DataLogRequest> {
        let defaults = UploadConfig.default
        let config = UploadConfig(
            maxChunkKB: defaults.maxChunkKB,
            maxLogsPerChunk: defaults.maxLogsPerChunk,
            maxConcurrentUploads: defaults.maxConcurrentUploads,
            maxRetries: maxRetries,
            connectivityTimeout: connectivityTimeout,
            retryDelay: { _ in 0 }
        )
        return UnifiedUploader<DataLog, DataLogRequest>(
            uploadService: uploadService,
            logger: logger,
            // These tests are not about the circuit breaker: with no recovery
            // timeout it never holds a request back, however the test's failures
            // and connectivity changes have left it.
            circuitBreaker: CircuitBreaker(recoveryTimeout: 0),
            networkMonitor: monitor,
            persistentQueue: UnifiedDeadLetterQueue<DataLogRequest>(baseDirectory: tempDir),
            streamingProcessor: StreamingChunkProcessor<DataLog, DataLogRequest>(
                // Unused: these tests drive enqueue(_:) and retryPendingUploads() directly.
                mapItem: { _ in makeRequest(id: "unused") },
                assignPriority: { _ in .normal }
            ),
            sentStore: SentItemStore(storage: InMemoryStorage(), storageKey: "test.sent.\(UUID().uuidString)"),
            backgroundTasks: provider,
            logLabel: "UploaderFailureCopyTest",
            config: config
        )
    }

    private func makeTempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    /// The batches on disk, read as the next process would read them.
    private func persistedBatches(in tempDir: URL) async -> [PersistedBatch<DataLogRequest>] {
        await UnifiedDeadLetterQueue<DataLogRequest>(baseDirectory: tempDir).loadAllBatches()
    }

    @Test("The default configuration keeps the production waits")
    func defaultWaits() {
        let config = UploadConfig.default
        #expect(config.maxRetries == 10)
        #expect(config.connectivityTimeout == 60)
        // 1, 2, 4 and 8 minutes, then 16 minutes each time.
        #expect((1...7).map { config.retryDelay($0) } == [60, 120, 240, 480, 960, 960, 960])
    }

    @Test("A chunk that runs out of retries is left in the dead-letter queue once, with its attempts and its error")
    func retriesExhaustedLeavesOneBatch() async throws {
        let tempDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let recorder = UploadRecorder()
        let uploader = makeUploader(tempDir: tempDir, maxRetries: 3) { requests in
            recorder.record(requests)
            throw URLError(.badServerResponse)
        }

        await uploader.enqueue(makeChunk(["a", "b"]))
        #expect(await waitUntil { !(await uploader.isUploadLoopRunning) })
        #expect(recorder.uploads == [["a", "b"], ["a", "b"], ["a", "b"]])

        let batches = await persistedBatches(in: tempDir)
        #expect(batches.count == 1)
        #expect(batches.first?.chunk.requests.map(\.id) == ["a", "b"])
        #expect(batches.first?.attemptCount == 3)
        #expect(batches.first?.lastError?.contains("Max retry attempts exceeded") == true)
        let statistics = await uploader.getDLQStatistics()
        #expect(statistics.totalBatches == 1)
        #expect(statistics.totalItems == 2)
        #expect(statistics.failedBatches == 1)

        await uploader.dispose()
    }

    @Test("An upload that fails as the device goes offline leaves the chunk in the dead-letter queue once")
    func failureWhileGoingOfflineLeavesOneBatch() async throws {
        let tempDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let recorder = UploadRecorder()
        let monitor = NetworkMonitor(isConnected: true)
        let uploader = makeUploader(tempDir: tempDir, monitor: monitor) { requests in
            recorder.record(requests)
            // The connection drops in the middle of the request.
            await monitor.setConnectedForTesting(false)
            throw URLError(.networkConnectionLost)
        }

        await uploader.enqueue(makeChunk(["a"]))
        #expect(await waitUntil { !(await uploader.isUploadLoopRunning) })
        #expect(recorder.uploads == [["a"]])

        let batches = await persistedBatches(in: tempDir)
        #expect(batches.count == 1)
        #expect(batches.first?.attemptCount == 1)
        #expect(batches.first?.lastError == nil)
        #expect(await uploader.getDLQStatistics().totalBatches == 1)

        await uploader.dispose()
    }

    @Test("A wait for connectivity that times out leaves the chunk in the dead-letter queue once")
    func connectivityTimeoutLeavesOneBatch() async throws {
        let tempDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let recorder = UploadRecorder()
        // The network monitor looks for connectivity once a second, so this wait
        // gives up after about a second.
        let uploader = makeUploader(
            tempDir: tempDir,
            monitor: NetworkMonitor(isConnected: false),
            connectivityTimeout: 0.1
        ) { requests in
            recorder.record(requests)
        }

        await uploader.enqueue(makeChunk(["a"]))
        #expect(await waitUntil { !(await uploader.isUploadLoopRunning) })
        #expect(recorder.uploads.isEmpty)

        let batches = await persistedBatches(in: tempDir)
        #expect(batches.count == 1)
        #expect(batches.first?.attemptCount == 1)
        #expect(await uploader.getDLQStatistics().totalBatches == 1)

        await uploader.dispose()
    }

    @Test("A loop stopped while it waits for connectivity leaves the chunk in the dead-letter queue once, and the next loop sends it")
    func expiryDuringConnectivityWaitLeavesOneBatch() async throws {
        let tempDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let recorder = UploadRecorder()
        let monitor = NetworkMonitor(isConnected: false)
        let provider = FakeBackgroundTaskProvider()
        let uploader = makeUploader(tempDir: tempDir, monitor: monitor, provider: provider) { requests in
            recorder.record(requests)
        }

        await uploader.enqueue(makeChunk(["a"]))
        // Nothing signals that the loop has found the device offline and started
        // to wait, so give it a moment to get there.
        try await Task.sleep(nanoseconds: 300_000_000)

        // The app's background time runs out during the wait.
        await provider.expire()
        #expect(await waitUntil { !(await uploader.isUploadLoopRunning) })
        #expect(recorder.uploads.isEmpty)
        #expect(await uploader.queuedChunkCount == 1)
        #expect(await persistedBatches(in: tempDir).count == 1)

        // Back online, the next wake sends the chunk and nothing is left behind.
        await monitor.setConnectedForTesting(true)
        await uploader.retryPendingUploads()
        #expect(await waitUntil { !(await uploader.isUploadLoopRunning) })
        #expect(recorder.uploads == [["a"]])
        #expect(await persistedBatches(in: tempDir).isEmpty)

        await uploader.dispose()
    }

    @Test("The file a failure leaves holds only the requests still to send")
    func failedChunkKeepsOnlyUnsentRequests() async throws {
        let tempDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let recorder = UploadRecorder()
        // An upload that includes "b" fails; any other is sent.
        let uploader = makeUploader(tempDir: tempDir, maxRetries: 1) { requests in
            recorder.record(requests)
            if requests.contains(where: { $0.id == "b" }) {
                throw URLError(.badServerResponse)
            }
        }

        await uploader.enqueue(makeChunk(["a"]))
        #expect(await waitUntil { !(await uploader.isUploadLoopRunning) })
        #expect(recorder.uploads == [["a"]])

        // "a" comes round again in a chunk with "b", as a sample does when
        // HealthKit delivers it twice. It is already sent, so only "b" is
        // uploaded, and only "b" is left to send when that fails.
        await uploader.enqueue(makeChunk(["a", "b"]))
        #expect(await waitUntil { !(await uploader.isUploadLoopRunning) })
        #expect(recorder.uploads == [["a"], ["b"]])

        let batches = await persistedBatches(in: tempDir)
        #expect(batches.map { $0.chunk.requests.map(\.id) } == [["b"]])
        #expect(await uploader.getDLQStatistics().totalItems == 1)

        await uploader.dispose()
    }

    @Test("A chunk that failed is queued once by the next read of the dead-letter queue, and removed once it is sent")
    func failedChunkIsQueuedOnceByNextRead() async throws {
        let tempDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let recorder = UploadRecorder()
        let inFlight = Latch()
        let release = Latch()
        // The first upload fails. The next holds until `release` opens, so the
        // test can look at what else is queued while it is in flight.
        let uploader = makeUploader(tempDir: tempDir, maxRetries: 1) { requests in
            let isFirst = recorder.uploads.isEmpty
            recorder.record(requests)
            if isFirst {
                throw URLError(.badServerResponse)
            }
            await inFlight.open()
            await release.wait()
        }

        await uploader.enqueue(makeChunk(["a"]))
        #expect(await waitUntil { !(await uploader.isUploadLoopRunning) })
        #expect(await uploader.queuedChunkCount == 0)
        #expect(await persistedBatches(in: tempDir).count == 1)

        // The next resume, foreground or unlock reads the dead-letter queue.
        await uploader.retryPendingUploads()
        try #require(await waitUntil { await inFlight.isOpen }, "The failed chunk was never retried")
        #expect(await uploader.queuedChunkCount == 0, "The failed chunk was queued more than once")
        #expect(await persistedBatches(in: tempDir).count == 1)

        await release.open()
        #expect(await waitUntil { !(await uploader.isUploadLoopRunning) })
        #expect(recorder.uploads == [["a"], ["a"]])
        #expect(await persistedBatches(in: tempDir).isEmpty)

        await uploader.dispose()
    }

    @Test("A chunk whose failure is written as the loop is stopped goes back on the queue under its new file")
    func failureWrittenAsLoopStopsIsNotQueuedTwice() async throws {
        let tempDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let recorder = UploadRecorder()
        let inFlight = Latch()
        let release = Latch()
        // As above: the first upload fails, the next holds until `release` opens.
        let uploader = makeUploader(tempDir: tempDir, logger: LoopStoppingErrorLogger(), maxRetries: 1) { requests in
            let isFirst = recorder.uploads.isEmpty
            recorder.record(requests)
            if isFirst {
                throw URLError(.badServerResponse)
            }
            await inFlight.open()
            await release.wait()
        }

        await uploader.enqueue(makeChunk(["a"]))
        #expect(await waitUntil { !(await uploader.isUploadLoopRunning) })

        // The loop was stopped, so the chunk went back on the queue for the next
        // loop. Its failure was written all the same, in place of its first file.
        #expect(await uploader.queuedChunkCount == 1)
        let batches = await persistedBatches(in: tempDir)
        #expect(batches.count == 1)
        #expect(batches.first?.lastError != nil)

        // The next wake reads the dead-letter queue and finds that file. It is
        // the chunk already on the queue, not a second one.
        await uploader.retryPendingUploads()
        try #require(await waitUntil { await inFlight.isOpen }, "The failed chunk was never retried")
        #expect(await uploader.queuedChunkCount == 0, "The failed chunk was queued more than once")

        await release.open()
        #expect(await waitUntil { !(await uploader.isUploadLoopRunning) })
        #expect(recorder.uploads == [["a"], ["a"]])
        #expect(await persistedBatches(in: tempDir).isEmpty)

        await uploader.dispose()
    }

    @Test("A chunk whose write at enqueue failed is written once while the device is offline, and goes back on the queue under that file")
    func chunkWithoutFileIsWrittenOnceWhileOffline() async throws {
        let tempDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let recorder = UploadRecorder()
        let monitor = NetworkMonitor(isConnected: true)
        let provider = FakeBackgroundTaskProvider()
        let blockerInFlight = Latch()
        let releaseBlocker = Latch()
        let inFlight = Latch()
        let release = Latch()
        let uploader = makeUploader(tempDir: tempDir, monitor: monitor, provider: provider) { requests in
            recorder.record(requests)
            if requests.map(\.id) == ["blocker"] {
                await blockerInFlight.open()
                await releaseBlocker.wait()
            } else {
                await inFlight.open()
                await release.wait()
            }
        }

        // Keep the loop busy, so that the next chunk waits on the queue.
        await uploader.enqueue(makeChunk(["blocker"]))
        try #require(await waitUntil { await blockerInFlight.isOpen }, "The upload never started")

        // The dead-letter queue can't be written: its directory is gone. "a" is
        // queued with no file behind it.
        let directory = tempDir.appendingPathComponent("PersistentQueue")
        try FileManager.default.removeItem(at: directory)
        await uploader.enqueue(makeChunk(["a"]))
        #expect(await uploader.queuedChunkCount == 1)
        #expect(await uploader.getDLQStatistics().totalBatches == 0)

        // The queue can be written again, and the device goes offline. The loop
        // reaches "a" and waits for connectivity. "a" has no file to fall back on
        // if the process ends during the wait, so it is given one.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        await monitor.setConnectedForTesting(false)
        await releaseBlocker.open()
        #expect(await waitUntil { await uploader.getDLQStatistics().totalBatches == 1 })

        // The app's background time runs out during the wait, and "a" goes back
        // on the queue.
        await provider.expire()
        #expect(await waitUntil { !(await uploader.isUploadLoopRunning) })
        #expect(await uploader.queuedChunkCount == 1)
        #expect(await uploader.getDLQStatistics().totalBatches == 1)

        // Back online, the next wake reads the dead-letter queue and finds that
        // file. It is the chunk already on the queue, not a second one.
        await monitor.setConnectedForTesting(true)
        await uploader.retryPendingUploads()
        try #require(await waitUntil { await inFlight.isOpen }, "The chunk was never sent")
        #expect(await uploader.queuedChunkCount == 0, "The chunk was queued more than once")

        await release.open()
        #expect(await waitUntil { !(await uploader.isUploadLoopRunning) })
        #expect(recorder.uploads == [["blocker"], ["a"]])
        #expect(await uploader.getDLQStatistics().totalBatches == 0)

        await uploader.dispose()
    }

    @Test("A failure that resolves after dispose writes nothing back to the dead-letter queue")
    func failureAfterDisposeWritesNothing() async throws {
        let tempDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let logger = DisposingErrorLogger()
        let monitor = NetworkMonitor(isConnected: true)
        let uploader = makeUploader(tempDir: tempDir, monitor: monitor, logger: logger) { _ in
            // The connection drops in the middle of the request.
            await monitor.setConnectedForTesting(false)
            throw URLError(.networkConnectionLost)
        }
        // Deauthentication, as the loop posts the failure.
        logger.disposeOnFailure(uploader, monitor: monitor)

        await uploader.enqueue(makeChunk(["a"]))
        try #require(await waitUntil { logger.disposal != nil }, "The upload never failed")
        await logger.disposal?.value
        #expect(await waitUntil { !(await uploader.isUploadLoopRunning) })

        // Give the failure's write time to land, had it been made.
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(await persistedBatches(in: tempDir).isEmpty, "A batch was written back after dispose")
        #expect(await uploader.getDLQStatistics().totalBatches == 0)
    }
}
