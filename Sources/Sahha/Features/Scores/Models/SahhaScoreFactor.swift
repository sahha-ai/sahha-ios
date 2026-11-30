@available(*, deprecated, message: "The SDK no longer uses this type: getScores returns the API's JSON as text, with every field the API sends. Read that text instead.")
public struct SahhaScoreFactor: Codable, Sendable {
    let name: String
    /// The API declares `value`, `goal`, `score` and `state` nullable.
    let value: Double?
    let goal: Double?
    let score: Double?
    let state: String?
    let id: String
    let unit: String

    /// Writes a missing `value`, `goal`, `score` or `state` as `null`, the way the API sends
    /// it, instead of leaving the key out as the synthesized encoding would.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(value, forKey: .value)
        try container.encode(goal, forKey: .goal)
        try container.encode(score, forKey: .score)
        try container.encode(state, forKey: .state)
        try container.encode(id, forKey: .id)
        try container.encode(unit, forKey: .unit)
    }
}
