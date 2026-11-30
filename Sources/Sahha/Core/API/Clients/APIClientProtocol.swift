protocol APIClientProtocol: Sendable {
    func send(_ request: APIRequest) async throws
    /// Decodes the response body. A 204 or an empty body throws "No Content".
    func send<T: Decodable>(_ request: APIRequest) async throws -> T
    /// Decodes the response body, returning `nil` for a 204 or an empty body.
    /// Use for endpoints where "nothing stored yet" is a normal state, not a failure.
    func sendOptional<T: Decodable>(_ request: APIRequest) async throws -> T?
    /// Returns the response body as text, exactly as the API sent it, after checking that it is
    /// a JSON array. For list endpoints whose result goes to the app as JSON, so the app gets
    /// every field the API sends. A 204 or an empty body throws "No Content".
    func sendJSONArray(_ request: APIRequest) async throws -> String
}
