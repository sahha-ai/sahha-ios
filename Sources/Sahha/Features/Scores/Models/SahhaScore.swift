@available(*, deprecated, message: "The SDK no longer uses this type: getScores returns the API's JSON as text, with every field the API sends. Read that text instead.")
public struct SahhaScore: Codable, Sendable {
    let id: String
    let type: SahhaScoreType
    /// The API declares `state` and `score` nullable.
    let state: String?
    let score: Double?
    let factors: [SahhaScoreFactor]
    let dataSources: [String]
    let scoreDateTime: String
    let createdAtUtc: String
    let version: Int

    /// Writes a missing `state` or `score` as `null`, the way the API sends it, instead of
    /// leaving the key out as the synthesized encoding would.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(type, forKey: .type)
        try container.encode(state, forKey: .state)
        try container.encode(score, forKey: .score)
        try container.encode(factors, forKey: .factors)
        try container.encode(dataSources, forKey: .dataSources)
        try container.encode(scoreDateTime, forKey: .scoreDateTime)
        try container.encode(createdAtUtc, forKey: .createdAtUtc)
        try container.encode(version, forKey: .version)
    }
}
