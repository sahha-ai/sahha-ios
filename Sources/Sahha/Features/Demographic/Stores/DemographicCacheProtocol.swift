protocol DemographicCacheProtocol: Actor, Disposable {
    /// The API's last answer to a read, while it is still fresh.
    func getDemographic() async -> SahhaDemographic?
    /// Keeps `demographic` as the API's answer to a read.
    func cacheDemographic(_ demographic: SahhaDemographic) async
    /// Records that `demographic` was posted, and drops the API's last answer: it no longer
    /// describes what the API stores.
    func didPost(_ demographic: SahhaDemographic) async
    func needsUpdate(comparedTo demographic: SahhaDemographic) async -> Bool
}
