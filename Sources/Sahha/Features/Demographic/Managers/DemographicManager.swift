final class DemographicManager: DemographicManagerProtocol, Disposable {
    private let demographicService: DemographicServiceProtocol
    private let cache: DemographicCacheProtocol
    private let logger: ErrorLoggerProtocol

    private let updateTaskActor = SingleThrowingTaskActor<Void>()

    init(
        demographicService: DemographicServiceProtocol,
        cache: DemographicCacheProtocol,
        logger: ErrorLoggerProtocol
    ) {
        self.demographicService = demographicService
        self.cache = cache
        self.logger = logger
    }

    /// The demographic as the API stores it: its last answer while that is fresh, else a new
    /// read. Never the strings the app posted, which the API stores in its own form.
    func getDemographic() async throws -> SahhaDemographic {
        if let demographic = await cache.getDemographic() {
            return demographic
        }
        let remote = try await demographicService.getDemographic()
        await cache.cacheDemographic(remote)
        return remote
    }

    func updateDemographic(_ demographic: SahhaDemographic) async throws {
        try await updateTaskActor.run {
            guard await self.cache.needsUpdate(comparedTo: demographic) else { return }
            try await self.demographicService.patchDemographic(demographic)
            await self.cache.didPost(demographic)
        }
    }
    
    func dispose() async {
        await updateTaskActor.cancel()
    }
}
