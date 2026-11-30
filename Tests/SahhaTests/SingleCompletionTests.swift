import Foundation
import Testing

@testable import Sahha

// Coverage for withSingleCompletion, which the SDK's awaited HealthKit calls go through:
// the first call of a completion handler resumes the caller, and every later one is
// reported instead of resuming a task that has already moved on.

private final class RepeatLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [RepeatedCompletion] = []

    func record(_ repeated: RepeatedCompletion) {
        lock.lock(); defer { lock.unlock() }
        items.append(repeated)
    }

    var all: [RepeatedCompletion] {
        lock.lock(); defer { lock.unlock() }
        return items
    }
}

private struct ProbeError: Error, Equatable {
    let code: Int
}

@Suite("SingleCompletion")
struct SingleCompletionTests {

    @Test("The first completion's value is returned")
    func returnsTheValue() async throws {
        let log = RepeatLog()

        let value: Int = try await withSingleCompletion(of: "probe", onRepeat: log.record) { complete in
            complete(.success(7))
        }

        #expect(value == 7)
        #expect(log.all.isEmpty)
    }

    @Test("The first completion's error is thrown")
    func throwsTheError() async {
        let log = RepeatLog()

        await #expect(throws: ProbeError(code: 3)) {
            let _: Int = try await withSingleCompletion(of: "probe", onRepeat: log.record) { complete in
                complete(.failure(ProbeError(code: 3)))
            }
        }
        #expect(log.all.isEmpty)
    }

    @Test("A second completion is ignored and reported with both outcomes")
    func secondCallIsReported() async throws {
        let log = RepeatLog()

        let value: Int = try await withSingleCompletion(of: "probe(steps)", onRepeat: log.record) { complete in
            complete(.success(1))
            complete(.failure(ProbeError(code: 9)))
        }

        #expect(value == 1)
        let repeats = log.all
        #expect(repeats.count == 1)
        let repeated = try #require(repeats.first)
        #expect(repeated.operationName == "probe(steps)")
        #expect(repeated.callCount == 2)
        #expect(repeated.firstOutcome == "success (1)")
        #expect(repeated.repeatedOutcome.hasPrefix("failure ("))
        #expect(repeated.message.contains("probe(steps) was called 2 times"))
    }

    /// The field crash: the repeat arrived after the awaiting task had finished.
    @Test("A completion that repeats after the caller has returned is ignored and reported")
    func lateRepeatIsReported() async throws {
        let log = RepeatLog()

        try await withSingleCompletion(of: "probe", onRepeat: log.record) { (complete: @escaping @Sendable (Result<Void, Error>) -> Void) in
            complete(.success(()))
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
                complete(.success(()))
            }
        }
        #expect(log.all.isEmpty)

        let deadline = Date().addingTimeInterval(5)
        while log.all.isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let repeated = try #require(log.all.first)
        #expect(repeated.callCount == 2)
        #expect(repeated.firstOutcome == "success")
        #expect(repeated.repeatedOutcome == "success")
        #expect(repeated.secondsSinceFirst >= 0.04)
    }

    @Test("Completions racing from many threads deliver exactly one")
    func racingCallsDeliverOne() async throws {
        let log = RepeatLog()
        let calls = 64

        let value: Int = try await withSingleCompletion(of: "probe", onRepeat: log.record) { complete in
            DispatchQueue.global().async {
                DispatchQueue.concurrentPerform(iterations: calls) { index in
                    complete(.success(index))
                }
            }
        }

        let deadline = Date().addingTimeInterval(5)
        while log.all.count < calls - 1, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let repeats = log.all
        #expect(repeats.count == calls - 1)
        #expect(Set(repeats.map(\.callCount)) == Set(2...calls))
        #expect(repeats.allSatisfy { $0.firstOutcome == "success (\(value))" })
    }

    @Test("A success flag decides a (success, error) completion")
    func flagDecides() throws {
        let stray = ProbeError(code: 1)

        // Success, even alongside an error.
        try Result<Void, Error>.completion(success: true, error: stray, of: "probe").get()

        #expect(throws: ProbeError(code: 1)) {
            try Result<Void, Error>.completion(success: false, error: stray, of: "probe").get()
        }

        // A failure that came with no error still throws, and says which call failed.
        let silent = Result<Void, Error>.completion(success: false, error: nil, of: "enableBackgroundDelivery(steps)")
        #expect(throws: SahhaError.self) { try silent.get() }
        if case .failure(let error) = silent {
            #expect(error.localizedDescription.contains("enableBackgroundDelivery(steps)"))
        }
    }

    @Test("An error decides a (value, error) completion")
    func errorDecides() throws {
        #expect(try Result<Int, Error>.completion(value: 4, error: nil).get() == 4)
        #expect(throws: ProbeError(code: 2)) {
            try Result<Int, Error>.completion(value: 4, error: ProbeError(code: 2)).get()
        }
    }
}
