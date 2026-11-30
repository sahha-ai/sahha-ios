import Testing
import Foundation
@testable import Sahha

// MARK: - Test doubles

/// Stands in for the Sahha API's demographic endpoint, with its storage rules: gender is kept
/// title-cased, the birth date as a date-time, and a post only replaces the fields it carries.
private actor FakeDemographicAPI: DemographicServiceProtocol {
    private var stored: SahhaDemographic?
    private var beforeLastPost: SahhaDemographic?
    private var lateReads = 0
    private var pendingLateReads = 0
    private(set) var readCount = 0
    private(set) var posts: [SahhaDemographic] = []

    init(stored: SahhaDemographic? = nil) {
        self.stored = stored
    }

    /// Makes the API slow to store a post: the next `count` reads after each post still answer
    /// with the demographic from before it.
    func storePostsLate(forReads count: Int) {
        lateReads = count
    }

    func getDemographic() async throws -> SahhaDemographic {
        readCount += 1
        if pendingLateReads > 0 {
            pendingLateReads -= 1
            return beforeLastPost ?? SahhaDemographic()
        }
        return stored ?? SahhaDemographic()
    }

    func patchDemographic(_ demographic: SahhaDemographic) async throws {
        posts.append(demographic)
        beforeLastPost = stored
        pendingLateReads = lateReads
        var next = stored ?? SahhaDemographic()
        if let gender = demographic.gender {
            next.gender = gender.capitalized
        }
        if let birthDate = demographic.birthDate {
            next.birthDate = birthDate.count == 10 ? birthDate + "T00:00:00" : birthDate
        }
        stored = next
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)

    var now: Date {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    func advance(by interval: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        current = current.addingTimeInterval(interval)
    }
}

private struct SignedInSession: SessionReading {
    func profileToken() -> String? { "test-profile-token" }
}

private let cacheKey = "test.demographic.storedform"

private func makeManager(
    api: FakeDemographicAPI,
    storage: MockKeychainStorage = MockKeychainStorage(),
    clock: TestClock = TestClock()
) -> DemographicManager {
    DemographicManager(
        demographicService: api,
        cache: DemographicCache(
            key: cacheKey,
            storage: storage,
            now: { clock.now },
            logger: NoopErrorLogger()
        ),
        logger: NoopErrorLogger()
    )
}

private let posted = SahhaDemographic(gender: "female", birthDate: "1990-05-15")
private let storedForm = SahhaDemographic(gender: "Female", birthDate: "1990-05-15T00:00:00")

// MARK: - Tests

/// `getDemographic` hands back the demographic as the API stores it (`Female`,
/// `1990-05-15T00:00:00`), the same as the Android SDK. Up to 1.5.0 it answered from a cache of
/// the app's own post for an hour (`female`, `1990-05-15`) and with the API's form after that.
@Suite("Demographic read-back is the API's stored form")
struct DemographicStoredFormTests {

    @Test("A read straight after a post returns what the API stores, not the posted strings")
    func readAfterPostIsTheStoredForm() async throws {
        let api = FakeDemographicAPI()
        let manager = makeManager(api: api)

        try await manager.updateDemographic(posted)

        #expect(try await manager.getDemographic() == storedForm)
        #expect(await api.readCount == 1)
    }

    @Test("The public getDemographic callback gets the stored form after a post")
    func publicCallbackGetsTheStoredForm() async throws {
        let api = FakeDemographicAPI()
        let manager = makeManager(api: api)
        try await manager.updateDemographic(posted)

        let (error, demographic): (String?, SahhaDemographic?) = await withCheckedContinuation { continuation in
            Sahha.getDemographic(
                callback: { continuation.resume(returning: ($0, $1)) },
                configurationTaskBox: ConfigurationTaskBox(),
                session: SignedInSession(),
                actor: SahhaActor(),
                demographicManager: { manager }
            )
        }

        #expect(error == nil)
        #expect(demographic == storedForm)
    }

    @Test("The form is the same within the cache hour and after it")
    func formDoesNotChangeWhenTheCacheExpires() async throws {
        let api = FakeDemographicAPI()
        let clock = TestClock()
        let manager = makeManager(api: api, clock: clock)
        try await manager.updateDemographic(posted)

        clock.advance(by: .minutes(2))
        let soonAfter = try await manager.getDemographic()
        clock.advance(by: .minutes(30))
        let withinTheHour = try await manager.getDemographic()
        clock.advance(by: .hours(2))
        let afterTheHour = try await manager.getDemographic()

        #expect(soonAfter == storedForm)
        #expect(withinTheHour == storedForm)
        #expect(afterTheHour == storedForm)
        // The API's answer is still kept for an hour: the second read did not ask again.
        #expect(await api.readCount == 2)
    }

    @Test("A post of one field does not hide the other field the API stores")
    func partialPostKeepsTheOtherStoredField() async throws {
        let api = FakeDemographicAPI(stored: storedForm)
        let manager = makeManager(api: api)
        #expect(try await manager.getDemographic() == storedForm)

        try await manager.updateDemographic(SahhaDemographic(gender: "male"))

        #expect(
            try await manager.getDemographic()
                == SahhaDemographic(gender: "Male", birthDate: "1990-05-15T00:00:00")
        )
    }

    @Test("A read that beat the API to storing the post is not kept")
    func readFromBeforeThePostWasStoredIsNotKept() async throws {
        let api = FakeDemographicAPI()
        await api.storePostsLate(forReads: 1)
        let clock = TestClock()
        let manager = makeManager(api: api, clock: clock)
        try await manager.updateDemographic(posted)

        // The API has accepted the post but not stored it yet: it still answers "nothing".
        #expect(try await manager.getDemographic().isEmpty)
        // That answer must not be served for the next hour. The next read asks again.
        clock.advance(by: .seconds(5))
        #expect(try await manager.getDemographic() == storedForm)

        // Once the post has had time to be stored, answers are kept again.
        clock.advance(by: .minutes(1))
        #expect(try await manager.getDemographic() == storedForm)
        #expect(try await manager.getDemographic() == storedForm)
        #expect(await api.readCount == 3)
    }

    @Test("The same demographic is posted once, and what the API returned is not posted back")
    func repeatedAndUnchangedPostsAreSkipped() async throws {
        let api = FakeDemographicAPI()
        let clock = TestClock()
        let manager = makeManager(api: api, clock: clock)

        try await manager.updateDemographic(posted)
        try await manager.updateDemographic(posted)
        #expect(await api.posts == [posted])

        clock.advance(by: .minutes(2))
        let read = try await manager.getDemographic()
        try await manager.updateDemographic(read)
        #expect(await api.posts == [posted])

        // A different demographic is still posted.
        let changed = SahhaDemographic(gender: "male", birthDate: "1990-05-15")
        try await manager.updateDemographic(changed)
        #expect(await api.posts == [posted, changed])
    }

    @Test("A cache record written by 1.5.0, which could hold posted strings, is not served")
    func recordWrittenBy150IsNotServed() async throws {
        let storage = MockKeychainStorage()
        let clock = TestClock()
        // The 1.5.0 record: the demographic the app posted, and when.
        struct Record150: Codable {
            let demographic: SahhaDemographic
            let lastSync: Date
        }
        try storage.setObject(Record150(demographic: posted, lastSync: clock.now), forKey: cacheKey)
        let api = FakeDemographicAPI(stored: storedForm)
        let manager = makeManager(api: api, storage: storage, clock: clock)

        #expect(try await manager.getDemographic() == storedForm)
        #expect(await api.readCount == 1)
    }

    @Test("The API's answer survives a restart; a post made before the restart is still not served")
    func restartKeepsTheStoredFormOnly() async throws {
        let storage = MockKeychainStorage()
        let clock = TestClock()
        let api = FakeDemographicAPI()
        let firstRun = makeManager(api: api, storage: storage, clock: clock)
        try await firstRun.updateDemographic(posted)

        // Relaunch straight after the post: nothing from the API is kept yet.
        let secondRun = makeManager(api: api, storage: storage, clock: clock)
        clock.advance(by: .minutes(2))
        #expect(try await secondRun.getDemographic() == storedForm)
        #expect(await api.readCount == 1)

        // Relaunch again: the API's answer is served from the keychain.
        let thirdRun = makeManager(api: api, storage: storage, clock: clock)
        #expect(try await thirdRun.getDemographic() == storedForm)
        #expect(await api.readCount == 1)
    }

    @Test("A post recorded after dispose leaves the keychain empty")
    func postAfterDisposeIsNotRecorded() async throws {
        let storage = MockKeychainStorage()
        let cache = DemographicCache(key: cacheKey, storage: storage, logger: NoopErrorLogger())
        await cache.dispose()

        await cache.didPost(posted)

        #expect(storage.storedKeys.isEmpty)
        #expect(await cache.needsUpdate(comparedTo: posted))
    }
}
