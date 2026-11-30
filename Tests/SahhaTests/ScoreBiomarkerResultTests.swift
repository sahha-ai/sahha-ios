import Testing
import Foundation
@testable import Sahha

// MARK: - Test transport

/// Replies `200` with the body a test set, so the response goes through the real
/// `APIClient` decoding and the manager's re-encoding: the text an app receives.
private final class BodyURLProtocol: URLProtocol {
    nonisolated(unsafe) static var body = Data()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://api.sahha.ai")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: BodyURLProtocol.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func makeClient(replying body: String) -> APIClient {
    BodyURLProtocol.body = Data(body.utf8)
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [BodyURLProtocol.self]
    return APIClient(baseURL: URL(string: "https://api.sahha.ai/api")!, session: URLSession(configuration: config))
}

private let start = Date(timeIntervalSince1970: 1_780_000_000)
private let end = start.addingTimeInterval(86_400)

private func getScores(replying body: String) async throws -> String {
    let manager = ScoreManager(scoreService: ScoreService(apiClient: makeClient(replying: body)))
    return try await manager.getScores(types: [.activity, .sleep], startDateTime: start, endDateTime: end)
}

private func getBiomarkers(replying body: String) async throws -> String {
    let manager = BiomarkerManager(biomarkerService: BiomarkerService(apiClient: makeClient(replying: body)))
    return try await manager.getBiomarkers(
        categories: [.activity, .vitals],
        types: [.steps, .heart_rate_resting],
        startDateTime: start,
        endDateTime: end
    )
}

/// Parses JSON text into Foundation objects, which compare by value whatever the key order.
private func parsed(_ json: String) throws -> NSObject {
    try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSObject)
}

// MARK: - Bodies

// The shapes below are what the development API returned on 2026-11-30 (ids replaced):
// whole and fractional numbers, an offset on `scoreDateTime`, microseconds on `createdAtUtc`.

private let sleepFactor = """
    {"id":"11111111-1111-4111-8111-111111111111","name":"sleep_duration","value":7.5,"goal":8,\
    "score":0.8999999761581421,"state":"high","unit":"hour"}
    """

private func activityFactor(value: String = "600", goal: String = "10000", score: String = "0.36000001430511475", state: String = "\"minimal\"") -> String {
    """
    {"id":"22222222-2222-4222-8222-222222222222","name":"steps","value":\(value),"goal":\(goal),\
    "score":\(score),"state":\(state),"unit":"count"}
    """
}

private func score(type: String, state: String, score: String, factors: String) -> String {
    """
    {"id":"33333333-3333-4333-8333-333333333333","type":"\(type)","state":\(state),"score":\(score),\
    "factors":[\(factors)],"dataSources":["activity","sleep"],\
    "scoreDateTime":"2026-11-30T00:00:00+13:00","createdAtUtc":"2026-11-30T05:25:35.487354+00:00","version":1}
    """
}

private let sleepScore = score(type: "sleep", state: "\"high\"", score: "0.82", factors: sleepFactor)

private let biomarkers = """
    [{"id":"44444444-4444-4444-8444-444444444444","category":"activity","type":"steps","periodicity":"daily",\
    "aggregation":"total","value":"8000","unit":"count","valueType":"long",\
    "startDateTime":"2026-11-29T00:00:00+13:00","endDateTime":"2026-11-29T23:59:59+13:00"},\
    {"id":"55555555-5555-4555-8555-555555555555","category":"vitals","type":"heart_rate_resting","periodicity":"daily",\
    "aggregation":"average","value":"58.000","unit":"bpm","valueType":"double",\
    "startDateTime":"2026-11-27T18:00:00+13:00","endDateTime":"2026-11-28T17:59:59+13:00"}]
    """

// MARK: - Tests

/// What `Sahha.getScores` and `Sahha.getBiomarkers` hand to the app: the manager's text goes
/// to the callback unchanged.
@Suite(.serialized)
struct ScoreBiomarkerResultTests {

    @Test("Scores with items come back with every value the API sent, in the API's order")
    func scoresKeepEveryValue() async throws {
        let body = "[\(sleepScore),\(score(type: "activity", state: "\"minimal\"", score: "0.37", factors: activityFactor()))]"

        let result = try await getScores(replying: body)

        #expect(try parsed(result) == parsed(body))
    }

    @Test("Biomarkers with items come back with every value the API sent, in the API's order")
    func biomarkersKeepEveryValue() async throws {
        let result = try await getBiomarkers(replying: biomarkers)

        #expect(try parsed(result) == parsed(biomarkers))
    }

    @Test("A score with a null state and score is returned with nulls, and the call succeeds")
    func nullStateAndScoreAreReturnedAsNull() async throws {
        let body = "[\(sleepScore),\(score(type: "activity", state: "null", score: "null", factors: activityFactor()))]"

        let result = try await getScores(replying: body)

        #expect(try parsed(result) == parsed(body))
        // The keys stay in the text with a null value, as the API sends them.
        let scores = try #require(try parsed(result) as? [[String: Any]])
        #expect(scores.count == 2)
        #expect(scores[1]["state"] is NSNull)
        #expect(scores[1]["score"] is NSNull)
    }

    @Test(
        "A factor with a null field is returned with a null, and the call succeeds",
        arguments: ["value", "goal", "score", "state"]
    )
    func nullFactorFieldIsReturnedAsNull(field: String) async throws {
        let factor: String
        switch field {
        case "value": factor = activityFactor(value: "null")
        case "goal": factor = activityFactor(goal: "null")
        case "score": factor = activityFactor(score: "null")
        default: factor = activityFactor(state: "null")
        }
        let body = "[\(sleepScore),\(score(type: "activity", state: "\"minimal\"", score: "0.37", factors: factor))]"

        let result = try await getScores(replying: body)

        #expect(try parsed(result) == parsed(body))
        let scores = try #require(try parsed(result) as? [[String: Any]])
        let factors = try #require(scores[1]["factors"] as? [[String: Any]])
        #expect(factors[0][field] is NSNull)
    }
}
