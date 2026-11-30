import Foundation

/// What the cache keeps in the keychain.
///
/// A record written by 1.5.0 or earlier has other keys (`demographic`, `lastSync`) and could
/// hold the app's own posted strings. It decodes here with both entries `nil`, so it is never
/// served.
private struct CachedDemographic: Codable {
    struct Entry: Codable {
        let demographic: SahhaDemographic
        let date: Date
    }

    /// The API's last answer to a read.
    var stored: Entry?
    /// The last demographic posted. Only used to skip posting the same one again.
    var posted: Entry?
}

/// Remembers the API's last answer to a demographic read, so that `getDemographic` does not
/// ask the API on every call.
///
/// It only ever serves what the API returned. The API stores a demographic in its own form
/// (gender as `Female`, birth date as `1990-05-15T00:00:00`), so a posted demographic is not
/// served back: a post drops the remembered answer and the next read asks the API.
actor DemographicCache: DemographicCacheProtocol {
    private let key: String
    private let storage: KeychainStorageProtocol
    private let ttl: TimeInterval
    private let settleInterval: TimeInterval
    private let now: @Sendable () -> Date
    private let logger: ErrorLoggerProtocol

    private var record: CachedDemographic?
    /// Latched by `dispose()` (container teardown, e.g. deauthentication). A demographic
    /// flight that resolves after teardown must not write the departing profile's
    /// demographic back into the keychain — the next profile would inherit it.
    private var disposed = false

    /// - Parameters:
    ///   - ttl: How long an answer from the API is served, and how long a post is remembered
    ///     for `needsUpdate`.
    ///   - settleInterval: How long after a post answers from the API are not kept. The API
    ///     accepts a post before it has stored it, so a read made straight after one can still
    ///     show the old demographic; kept, it would be served for the whole `ttl`.
    init(
        key: String = StorageKeys.Keychain.demographic.rawValue,
        storage: KeychainStorageProtocol,
        ttl: TimeInterval = .hours(1),
        settleInterval: TimeInterval = .minutes(1),
        now: @escaping @Sendable () -> Date = { Date() },
        logger: ErrorLoggerProtocol
    ) {
        self.key = key
        self.storage = storage
        self.ttl = ttl
        self.settleInterval = settleInterval
        self.now = now
        self.logger = logger

        self.record = try? storage.object(forKey: key)
    }

    /// The record in memory, else the one in the keychain. The keychain is asked again on each
    /// call while memory has none: it can be unreadable when the cache is created.
    private func currentRecord() -> CachedDemographic {
        if let record { return record }
        guard !disposed else { return CachedDemographic() }
        let loaded: CachedDemographic? = try? storage.object(forKey: key)
        record = loaded
        return loaded ?? CachedDemographic()
    }

    private func save(_ newRecord: CachedDemographic) {
        record = newRecord
        do {
            try storage.setObject(newRecord, forKey: key)
        } catch {
        }
    }

    private func isFresh(_ entry: CachedDemographic.Entry) -> Bool {
        entry.date.addingTimeInterval(ttl) >= now()
    }

    func getDemographic() async -> SahhaDemographic? {
        guard let stored = currentRecord().stored, isFresh(stored) else { return nil }
        return stored.demographic
    }

    func cacheDemographic(_ demographic: SahhaDemographic) {
        guard !disposed else { return }
        var newRecord = currentRecord()
        if let posted = newRecord.posted, posted.date.addingTimeInterval(settleInterval) > now() {
            return
        }
        newRecord.stored = .init(demographic: demographic, date: now())
        save(newRecord)
    }

    func didPost(_ demographic: SahhaDemographic) {
        guard !disposed else { return }
        var newRecord = currentRecord()
        newRecord.stored = nil
        newRecord.posted = .init(demographic: demographic, date: now())
        save(newRecord)
    }

    /// False when posting `demographic` would change nothing: it is what was last posted, or
    /// what the API last returned, within the TTL.
    func needsUpdate(comparedTo demographic: SahhaDemographic) -> Bool {
        let current = currentRecord()
        let alreadyPosted = current.posted.map { isFresh($0) && $0.demographic == demographic } ?? false
        let alreadyStored = current.stored.map { isFresh($0) && $0.demographic == demographic } ?? false
        return !(alreadyPosted || alreadyStored)
    }

    func dispose() async {
        disposed = true
        record = nil
        do {
            try storage.removeObject(forKey: key)
        } catch {
        }
    }
}
