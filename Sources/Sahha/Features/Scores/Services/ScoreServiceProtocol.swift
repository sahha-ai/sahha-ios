protocol ScoreServiceProtocol: Sendable {
    /// The scores as the API's JSON array, as text and unchanged.
    func fetchScores(
        types: Set<SahhaScoreType>,
        startDateTime: String,
        endDateTime: String
    ) async throws -> String
}
