import Testing
import Foundation
import HealthKit
@testable import Sahha

/// HealthKit calling a completion handler twice must not take the host app down.
///
/// A customer's app was killed 0–8 seconds after start-up in
/// `swift_continuation_throwingResumeImpl`, on HealthKit's own queue: a completion
/// handler was called again after the task awaiting it had finished. The SDK awaited
/// these calls through the compiler's bridge for Objective-C completion handlers,
/// which resumes its continuation on every call. Each test here drives one of those
/// calls against a store that calls every completion handler a second time, later and
/// from another queue. Before the fix, each one ended the test process.
@Suite("RepeatedHealthKitCompletion")
struct RepeatedHealthKitCompletionTests {

    /// Waits for the store's late, repeated completion calls to land, so a test only
    /// passes once the repeats have really been made.
    private func waitForRepeats(_ expected: Int, from store: RecordingHealthStore) async throws {
        let deadline = Date().addingTimeInterval(5)
        while store.extraCompletionsDelivered < expected, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(store.extraCompletionsDelivered == expected)
    }

    private func repeatingStore() -> RecordingHealthStore {
        let store = RecordingHealthStore()
        store.extraCompletionCalls = 1
        return store
    }

    private func messages(_ logger: RecordingErrorLogger) -> [String] {
        logger.drain().map { $0.error.localizedDescription }
    }

    // MARK: - Background delivery

    @Test("enableBackgroundDelivery survives a repeated completion and reports it")
    func enableBackgroundDelivery() async throws {
        let store = repeatingStore()
        let observerStore = HealthKitObserverStore()
        let logger = RecordingErrorLogger()
        let service = HealthKitObserverService(healthStore: store, observerStore: observerStore, logger: logger)

        try await service.enableBackgroundDelivery(for: [.steps, .heart_rate, .sleep])
        try await waitForRepeats(3, from: store)

        #expect(store.enabledBackgroundTypes.count == 3)
        #expect(await observerStore.getDeliveryEnabledKeys() == ["steps", "heart_rate", "sleep"])
        let reports = messages(logger)
        #expect(reports.count == 3)
        #expect(reports.allSatisfy { $0.contains("enableBackgroundDelivery") && $0.contains("2 times") })
    }

    @Test("disableBackgroundDelivery survives a repeated completion and reports it")
    func disableBackgroundDelivery() async throws {
        let store = repeatingStore()
        let logger = RecordingErrorLogger()
        let service = HealthKitObserverService(healthStore: store, observerStore: HealthKitObserverStore(), logger: logger)

        try await service.disableBackgroundDelivery(for: [.steps, .heart_rate])
        try await waitForRepeats(2, from: store)

        #expect(store.disabledBackgroundTypes.count == 2)
        let reports = messages(logger)
        #expect(reports.count == 2)
        #expect(reports.allSatisfy { $0.contains("disableBackgroundDelivery") })
    }

    @Test("dispose survives a repeated disableAllBackgroundDelivery completion and reports it")
    func disableAllBackgroundDelivery() async throws {
        let store = repeatingStore()
        let logger = RecordingErrorLogger()
        let service = HealthKitObserverService(healthStore: store, observerStore: HealthKitObserverStore(), logger: logger)

        await service.dispose()
        try await waitForRepeats(1, from: store)

        #expect(store.disableAllBackgroundDeliveryCount == 1)
        let reports = messages(logger)
        #expect(reports.count == 1)
        #expect(reports.first?.contains("disableAllBackgroundDelivery") == true)
    }

    @Test("A repeat that reports a different result does not change what the caller received")
    func repeatAfterFailureKeepsTheFailure() async throws {
        let store = repeatingStore()
        store.failingBackgroundTypes = [SahhaSensor.heart_rate.hkSampleType!]
        let observerStore = HealthKitObserverStore()
        let service = HealthKitObserverService(healthStore: store, observerStore: observerStore, logger: RecordingErrorLogger())

        await #expect(throws: SahhaError.self) {
            try await service.enableBackgroundDelivery(for: [.steps, .heart_rate])
        }
        try await waitForRepeats(2, from: store)

        #expect(await observerStore.getDeliveryEnabledKeys() == ["steps"])
    }

    // MARK: - Authorization

    @Test("getPermissionsStatus survives a repeated completion and reports it")
    func permissionsStatus() async throws {
        let store = repeatingStore()
        store.statusToReturn = .shouldRequest
        let logger = RecordingErrorLogger()
        let service = HealthKitPermissionsService(healthStore: store, requestTimeout: 5, logger: logger)

        let status = try await service.getPermissionsStatus(for: [.steps, .sleep])
        try await waitForRepeats(1, from: store)

        #expect(status == .shouldRequest)
        let reports = messages(logger)
        #expect(reports.count == 1)
        #expect(reports.first?.contains("getRequestStatusForAuthorization") == true)
    }

    @Test("hasPermissions survives a repeated completion and reports it")
    func hasPermissions() async throws {
        let store = repeatingStore()
        let logger = RecordingErrorLogger()
        let service = HealthKitPermissionsService(healthStore: store, requestTimeout: 5, logger: logger)

        let granted = try await service.hasPermissions(for: .steps)
        try await waitForRepeats(1, from: store)

        #expect(granted)
        #expect(messages(logger).count == 1)
    }

    @Test("requestPermissions survives a repeated completion and reports it")
    func requestPermissions() async throws {
        let store = repeatingStore()
        let logger = RecordingErrorLogger()
        let service = HealthKitPermissionsService(healthStore: store, requestTimeout: 5, logger: logger)

        try await service.requestPermissions(for: [.steps])
        try await waitForRepeats(1, from: store)

        #expect(store.authorizationRequests.count == 1)
        let reports = messages(logger)
        #expect(reports.count == 1)
        #expect(reports.first?.contains("requestAuthorization") == true)
    }

    // MARK: - Reporting

    /// The error logger posts each origin once per session, so the six calls must not
    /// share one: a repeat on one call would hide a repeat on another.
    @Test("Each call reports its repeats under its own origin")
    func eachCallHasItsOwnOrigin() async throws {
        let store = repeatingStore()
        let logger = RecordingErrorLogger()
        let observers = HealthKitObserverService(healthStore: store, observerStore: HealthKitObserverStore(), logger: logger)
        let permissions = HealthKitPermissionsService(healthStore: store, requestTimeout: 5, logger: logger)

        try await observers.enableBackgroundDelivery(for: [.steps])
        try await observers.disableBackgroundDelivery(for: [.steps])
        await observers.dispose()
        try await permissions.requestPermissions(for: [.steps])
        _ = try await permissions.getPermissionsStatus(for: [.steps])
        _ = try await permissions.hasPermissions(for: .steps)
        try await waitForRepeats(6, from: store)

        let origins = logger.drain().compactMap { $0.error as? SahhaError }.map { "\($0.file):\($0.line)" }
        #expect(origins.count == 6)
        #expect(Set(origins).count == 6)
    }

    @Test("A well-behaved store reports nothing")
    func noRepeatNoReport() async throws {
        let store = RecordingHealthStore()
        let logger = RecordingErrorLogger()
        let observers = HealthKitObserverService(healthStore: store, observerStore: HealthKitObserverStore(), logger: logger)
        let permissions = HealthKitPermissionsService(healthStore: store, requestTimeout: 5, logger: logger)

        try await observers.enableBackgroundDelivery(for: [.steps, .sleep])
        try await permissions.requestPermissions(for: [.steps])
        _ = try await permissions.getPermissionsStatus(for: [.steps])

        #expect(logger.count == 0)
    }
}
