import Testing
import Foundation
import UIKit

@testable import Sahha

// Coverage for work that arrives as an upload loop stops.
//
// A loop stops once `dequeue()` finds the queue empty, but it only clears
// `uploadTask` after it has stopped the network monitor, which is a suspension
// point. An `enqueue(_:)` that ran in that gap queued its chunk, found the loop
// still set and not cancelled, and left the chunk to it. The loop then cleared
// `uploadTask` and ended, and nothing started a loop for the chunk. It waited in
// the queue, and in the dead-letter queue, until the next enqueue or retry, which
// on a background wake may be the next wake.

// MARK: - Test doubles

/// The ordered record of a test: what the fake provider and the upload service did.
private final class EventLog: @unchecked Sendable {
    enum Event: Equatable {
        case began
        case ended(Int)
        case uploadSent([String])
    }

    private let lock = NSLock()
    private var _events: [Event] = []

    var events: [Event] {
        lock.lock(); defer { lock.unlock() }
        return _events
    }

    var sent: [[String]] {
        events.compactMap {
            if case .uploadSent(let ids) = $0 { return ids }
            return nil
        }
    }

    var beganCount: Int {
        events.filter { $0 == .began }.count
    }

    func record(_ event: Event) {
        lock.lock(); defer { lock.unlock() }
        _events.append(event)
    }
}

/// Stands in for `UIApplication`: hands out sequential identifiers from 1,
/// records begins and ends, and keeps every expiration handler so a test can
/// fire them.
@MainActor
private final class FakeBackgroundTaskProvider: BackgroundTaskProviding {
    private let log: EventLog
    private var nextIdentifier = 1
    private var expirationHandlers: [@MainActor @Sendable () -> Void] = []

    nonisolated init(log: EventLog) {
        self.log = log
    }

    func beginBackgroundTask(
        withName name: String,
        expirationHandler: @escaping @MainActor @Sendable () -> Void
    ) -> UIBackgroundTaskIdentifier {
        log.record(.began)
        let identifier = UIBackgroundTaskIdentifier(rawValue: nextIdentifier)
        nextIdentifier += 1
        expirationHandlers.append(expirationHandler)
        return identifier
    }

    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
        log.record(.ended(identifier.rawValue))
    }

    /// Fires every expiration handler, as UIKit does when background time runs out.
    func expire() {
        for handler in expirationHandlers {
            handler()
        }
    }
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

@Suite("Upload loop lost wake-up")
struct UploaderLostWakeUpTests {

    private func makeUploader(
        tempDir: URL,
        provider: FakeBackgroundTaskProvider,
        log: EventLog
    ) -> UnifiedUploader<DataLog, DataLogRequest> {
        UnifiedUploader<DataLog, DataLogRequest>(
            uploadService: { requests in
                log.record(.uploadSent(requests.map(\.id)))
            },
            logger: NoopErrorLogger(),
            circuitBreaker: CircuitBreaker(),
            networkMonitor: NetworkMonitor(isConnected: true),
            persistentQueue: UnifiedDeadLetterQueue<DataLogRequest>(baseDirectory: tempDir),
            streamingProcessor: StreamingChunkProcessor<DataLog, DataLogRequest>(
                // Unused: these tests drive enqueue(_:) directly.
                mapItem: { _ in makeRequest(id: "unused") },
                assignPriority: { _ in .normal }
            ),
            sentStore: SentItemStore(storage: InMemoryStorage(), storageKey: "test.sent.\(UUID().uuidString)"),
            backgroundTasks: provider,
            logLabel: "UploaderLostWakeUpTest"
        )
    }

    private func makeTempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    /// Holds the first loop that finds the queue empty until `proceed` opens.
    /// `ranDry` opens once it is held. Later loops pass straight through.
    private func holdLoopWhenQueueRunsDry(
        _ uploader: UnifiedUploader<DataLog, DataLogRequest>,
        ranDry: Latch,
        proceed: Latch
    ) async {
        await uploader.setQueueRanDryHookForTesting {
            await ranDry.open()
            await proceed.wait()
        }
    }

    @Test("Work queued as a loop stops is sent by a fresh loop, under a background task of its own, with no further wake")
    func workQueuedAsLoopStopsIsSent() async throws {
        let tempDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let log = EventLog()
        let provider = FakeBackgroundTaskProvider(log: log)
        let uploader = makeUploader(tempDir: tempDir, provider: provider, log: log)
        let ranDry = Latch()
        let proceed = Latch()
        await holdLoopWhenQueueRunsDry(uploader, ranDry: ranDry, proceed: proceed)

        await uploader.enqueue(makeChunk(["a"]))
        try #require(await waitUntil { await ranDry.isOpen }, "The loop never found the queue empty")
        #expect(log.sent == [["a"]])

        // New data arrives after the loop found the queue empty, before it has
        // cleared uploadTask. The loop is still set, so the enqueue leaves the
        // chunk to it.
        await uploader.enqueue(makeChunk(["b"]))
        #expect(await uploader.isUploadLoopRunning, "The enqueue did not land while the loop was stopping")
        #expect(await uploader.queuedChunkCount == 1)

        // Nothing else wakes the uploader from here: no enqueue, no retry.
        await proceed.open()

        #expect(
            await waitUntil { log.sent == [["a"], ["b"]] },
            "The chunk queued as the loop stopped was left waiting for another wake"
        )
        #expect(await waitUntil { !(await uploader.isUploadLoopRunning) })
        #expect(await uploader.queuedChunkCount == 0)
        #expect(await uploader.getDLQStatistics().totalBatches == 0)

        // The fresh loop held a background task of its own, and both tasks ended.
        #expect(log.beganCount == 2)
        #expect(await waitUntil { log.events.contains(.ended(1)) && log.events.contains(.ended(2)) })

        await uploader.dispose()
    }

    /// When the work arrives, relative to the expiry of the stopping loop.
    enum Arrival: CaseIterable, Sendable {
        /// The app's background time has not yet run out.
        case beforeExpiry
        /// The app is awake again after its background time ran out.
        case afterExpiry
    }

    @Test(
        "Work queued as a loop stops waits for the next wake if the loop then expires, and starts a fresh loop if it arrives after the expiry",
        arguments: Arrival.allCases
    )
    func expiryWhileLoopStops(arrival: Arrival) async throws {
        let tempDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let log = EventLog()
        let provider = FakeBackgroundTaskProvider(log: log)
        let uploader = makeUploader(tempDir: tempDir, provider: provider, log: log)
        let ranDry = Latch()
        let proceed = Latch()
        await holdLoopWhenQueueRunsDry(uploader, ranDry: ranDry, proceed: proceed)

        await uploader.enqueue(makeChunk(["a"]))
        try #require(await waitUntil { await ranDry.isOpen }, "The loop never found the queue empty")

        switch arrival {
        case .beforeExpiry:
            await uploader.enqueue(makeChunk(["b"]))
            await provider.expire()
        case .afterExpiry:
            await provider.expire()
            await uploader.enqueue(makeChunk(["b"]))
        }
        #expect(log.events.contains(.ended(1)))
        await proceed.open()

        switch arrival {
        case .beforeExpiry:
            // The app's background time is up, so the loop doesn't start another
            // that would carry on without it. The chunk stays queued and
            // persisted, and the next wake sends it.
            #expect(await waitUntil { !(await uploader.isUploadLoopRunning) })
            // Give a loop wrongly started as this one stopped time to show itself.
            try? await Task.sleep(nanoseconds: 200_000_000)
            #expect(!(await uploader.isUploadLoopRunning))
            #expect(log.sent == [["a"]])
            #expect(log.beganCount == 1)
            #expect(await uploader.queuedChunkCount == 1)
            #expect(await uploader.getDLQStatistics().totalBatches == 1)

            await uploader.enqueue(makeChunk(["c"]))
            #expect(await waitUntil { log.sent == [["a"], ["b"], ["c"]] })

        case .afterExpiry:
            // The work woke the app after the expiry: a fresh loop, under a
            // fresh background task, sends it.
            #expect(await waitUntil { log.sent == [["a"], ["b"]] })
            #expect(log.beganCount == 2)
        }

        #expect(await waitUntil { !(await uploader.isUploadLoopRunning) })
        #expect(await uploader.getDLQStatistics().totalBatches == 0)

        await uploader.dispose()
    }
}
