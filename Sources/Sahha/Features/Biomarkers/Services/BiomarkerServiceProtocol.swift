protocol BiomarkerServiceProtocol: Sendable {
    /// The biomarkers as the API's JSON array, as text and unchanged.
    func fetchBiomarkers(
        categories: Set<SahhaBiomarkerCategory>,
        types: Set<SahhaBiomarkerType>,
        startDateTime: String,
        endDateTime: String
    ) async throws -> String
}
