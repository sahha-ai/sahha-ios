@available(*, deprecated, message: "The SDK no longer uses this type: getBiomarkers returns the API's JSON as text, with every field the API sends. Read that text instead.")
public struct SahhaBiomarker: Codable, Sendable {
    let id: String
    let category: String
    let type: String
    let periodicity: String
    let aggregation: String
    let value: String
    let unit: String
    let valueType: String
    let startDateTime: String
    let endDateTime: String
}

