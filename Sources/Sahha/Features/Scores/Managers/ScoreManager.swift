import Foundation

final class ScoreManager: ScoreManagerProtocol {
    private let scoreService: ScoreServiceProtocol

    init(scoreService: ScoreServiceProtocol) {
        self.scoreService = scoreService
    }

    func getScores(
        types: Set<SahhaScoreType>,
        startDateTime: Date,
        endDateTime: Date
    ) async throws -> String {
        guard !types.isEmpty else {
            throw SahhaError(message: "Empty types set is not allowed.")
        }
        guard startDateTime <= endDateTime else {
            throw SahhaError(message: "Start date time must be less than or equal to end date time.")
        }
        
        // The API's own JSON, unchanged: the app gets every field the API sends, as the
        // Android SDK's getScores returns it.
        return try await scoreService.fetchScores(
            types: types,
            startDateTime: startDateTime.isoDateTimeWithoutTimeZone,
            endDateTime: endDateTime.isoDateTimeWithoutTimeZone
        )
    }
}
