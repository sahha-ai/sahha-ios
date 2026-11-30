import Testing
import Foundation
@testable import Sahha

// MARK: - Test transport

/// Replies with the status and body a test set, so the response goes through the real
/// `APIClient`, service and manager: the text an app receives.
private final class BodyURLProtocol: URLProtocol {
    nonisolated(unsafe) static var body = Data()
    nonisolated(unsafe) static var status = 200

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://api.sahha.ai")!,
            statusCode: BodyURLProtocol.status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: BodyURLProtocol.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func makeClient(replying body: String, status: Int) -> APIClient {
    BodyURLProtocol.body = Data(body.utf8)
    BodyURLProtocol.status = status
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [BodyURLProtocol.self]
    return APIClient(baseURL: URL(string: "https://api.sahha.ai/api")!, session: URLSession(configuration: config))
}

private let start = Date(timeIntervalSince1970: 1_780_000_000)
private let end = start.addingTimeInterval(86_400)

private func getScores(replying body: String, status: Int = 200) async throws -> String {
    let manager = ScoreManager(scoreService: ScoreService(apiClient: makeClient(replying: body, status: status)))
    return try await manager.getScores(types: [.activity, .sleep], startDateTime: start, endDateTime: end)
}

private func getBiomarkers(replying body: String, status: Int = 200) async throws -> String {
    let manager = BiomarkerManager(biomarkerService: BiomarkerService(apiClient: makeClient(replying: body, status: status)))
    return try await manager.getBiomarkers(
        categories: [.activity, .vitals],
        types: [.steps, .heart_rate_resting],
        startDateTime: start,
        endDateTime: end
    )
}

/// The error string the app's callback receives for a failed call.
private func callbackError(_ call: () async throws -> String) async -> String? {
    do {
        _ = try await call()
        return nil
    } catch {
        return SahhaError.from(error).localizedDescription
    }
}

/// Parses JSON text into Foundation objects, which compare by value whatever the key order.
private func parsed(_ json: String) throws -> NSObject {
    try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSObject)
}

// MARK: - Bodies

// The shapes below are what the development API returned on 2026-11-30 (ids replaced):
// whole and fractional numbers, an offset on `scoreDateTime`, microseconds on `createdAtUtc`.

private let source = """
    {"id":"66666666-6666-4666-8666-666666666666","identifier":"com.apple.health.example",\
    "channel":"apple_health","provider":"apple","deviceType":"watch","deviceModel":null}
    """

private let sleepFactor = """
    {"id":"11111111-1111-4111-8111-111111111111","name":"sleep_duration","value":7.5,"goal":8,\
    "score":0.8999999761581421,"state":"high","unit":"hour"}
    """

private func activityFactor(
    value: String = "600",
    goal: String = "10000",
    score: String = "0.36000001430511475",
    state: String = "\"minimal\"",
    extra: String = ""
) -> String {
    """
    {"id":"22222222-2222-4222-8222-222222222222","name":"steps","value":\(value),"goal":\(goal),\
    "score":\(score),"state":\(state),"unit":"count"\(extra)}
    """
}

private func score(
    type: String,
    state: String,
    score: String,
    factors: String,
    version: String = "1",
    extra: String = ""
) -> String {
    """
    {"id":"33333333-3333-4333-8333-333333333333","type":"\(type)","state":\(state),"score":\(score),\
    "factors":[\(factors)],"dataSources":["activity","sleep"],\
    "scoreDateTime":"2026-11-30T00:00:00+13:00","createdAtUtc":"2026-11-30T05:25:35.487354+00:00",\
    "version":\(version)\(extra)}
    """
}

private let sleepScore = score(type: "sleep", state: "\"high\"", score: "0.82", factors: sleepFactor)
private let activityScore = score(type: "activity", state: "\"minimal\"", score: "0.37", factors: activityFactor())

private func biomarker(type: String = "steps", unit: String = "count", extra: String = "") -> String {
    """
    {"id":"44444444-4444-4444-8444-444444444444","category":"activity","type":"\(type)","periodicity":"daily",\
    "aggregation":"total","value":"8000","unit":"\(unit)","valueType":"long",\
    "startDateTime":"2026-11-29T00:00:00+13:00","endDateTime":"2026-11-29T23:59:59+13:00"\(extra)}
    """
}

private let restingHeartRate = """
    {"id":"55555555-5555-4555-8555-555555555555","category":"vitals","type":"heart_rate_resting","periodicity":"daily",\
    "aggregation":"average","value":"58.000","unit":"bpm","valueType":"double",\
    "startDateTime":"2026-11-27T18:00:00+13:00","endDateTime":"2026-11-28T17:59:59+13:00"}
    """

/// Score bodies the SDK's own models could not hold, or held only in part.
private let scoreBodies: [String: String] = [
    "state and score null": "[\(sleepScore),\(score(type: "activity", state: "null", score: "null", factors: activityFactor()))]",
    "factor value, goal, score and state null": "[\(score(type: "activity", state: "\"minimal\"", score: "0.37", factors: activityFactor(value: "null", goal: "null", score: "null", state: "null")))]",
    "sources and recordingMethod": "[\(score(type: "activity", state: "\"minimal\"", score: "0.37", factors: activityFactor(extra: ",\"sources\":[\(source)],\"recordingMethod\":\"automatic\""), extra: ",\"sources\":[\(source)]"))]",
    "a type the SDK has no case for": "[\(score(type: "stress_resilience", state: "\"high\"", score: "0.82", factors: sleepFactor))]",
    "a version with a fraction": "[\(score(type: "sleep", state: "\"high\"", score: "0.82", factors: sleepFactor, version: "1.5"))]",
    "no factors": "[\(score(type: "sleep", state: "\"high\"", score: "0.82", factors: ""))]",
    "an empty list": "[]",
]

/// Biomarker bodies the SDK's own models could not hold, or held only in part.
private let biomarkerBodies: [String: String] = [
    "sources and recordingMethod": "[\(biomarker(extra: ",\"sources\":[\(source)],\"recordingMethod\":\"automatic\""))]",
    "no sources and a null recordingMethod": "[\(biomarker(extra: ",\"sources\":[],\"recordingMethod\":null"))]",
    "a slash in the unit": "[\(biomarker(type: "vo2_max", unit: "mL/kg/min"))]",
    "an empty list": "[]",
]

/// Bodies that are not a JSON array: an object, bare values, text that is not JSON, a list cut short.
private let notAnArray = ["{\"scores\":[]}", "\"scores\"", "42", "null", "not json", "[{\"id\":\"1\"}"]

// MARK: - Tests

/// What `Sahha.getScores` and `Sahha.getBiomarkers` hand to the app: the manager's text goes
/// to the callback unchanged, and that text is the API's body.
@Suite(.serialized)
struct ScoreBiomarkerResultTests {

    // MARK: The API's body, unchanged

    @Test("Scores come back as the text the API sent")
    func scoresAreTheAPIsText() async throws {
        let body = "[\(sleepScore),\(activityScore)]"

        let result = try await getScores(replying: body)

        #expect(result == body)
    }

    @Test("Biomarkers come back as the text the API sent")
    func biomarkersAreTheAPIsText() async throws {
        let body = "[\(biomarker()),\(restingHeartRate)]"

        let result = try await getBiomarkers(replying: body)

        #expect(result == body)
    }

    @Test("A score body comes back unchanged", arguments: scoreBodies.keys.sorted())
    func scoreBodyIsUnchanged(name: String) async throws {
        let body = try #require(scoreBodies[name])

        let result = try await getScores(replying: body)

        #expect(result == body)
    }

    @Test("A biomarker body comes back unchanged", arguments: biomarkerBodies.keys.sorted())
    func biomarkerBodyIsUnchanged(name: String) async throws {
        let body = try #require(biomarkerBodies[name])

        let result = try await getBiomarkers(replying: body)

        #expect(result == body)
    }

    @Test("Fields the API adds reach the app")
    func newFieldsReachTheApp() async throws {
        let scoreBody = try #require(scoreBodies["sources and recordingMethod"])
        let scoreResult = try await getScores(replying: scoreBody)
        let scores = try #require(try parsed(scoreResult) as? [[String: Any]])
        let factors = try #require(scores[0]["factors"] as? [[String: Any]])
        #expect((scores[0]["sources"] as? [[String: Any]])?.first?["channel"] as? String == "apple_health")
        #expect((factors[0]["sources"] as? [[String: Any]])?.count == 1)
        #expect(factors[0]["recordingMethod"] as? String == "automatic")

        let biomarkerBody = try #require(biomarkerBodies["sources and recordingMethod"])
        let biomarkerResult = try await getBiomarkers(replying: biomarkerBody)
        let biomarkers = try #require(try parsed(biomarkerResult) as? [[String: Any]])
        #expect((biomarkers[0]["sources"] as? [[String: Any]])?.first?["provider"] as? String == "apple")
        #expect(biomarkers[0]["recordingMethod"] as? String == "automatic")
    }

    // MARK: Nulls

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

    // MARK: Bodies that are not a list

    @Test("A body that is not a JSON array fails the call instead of reaching the app", arguments: notAnArray)
    func notAnArrayFails(body: String) async throws {
        let scoresError = await callbackError { try await getScores(replying: body) }
        let biomarkersError = await callbackError { try await getBiomarkers(replying: body) }

        #expect(scoresError == "Decoding Error: The response is not a JSON array.")
        #expect(biomarkersError == "Decoding Error: The response is not a JSON array.")
    }

    @Test("A response with no body fails the call with No Content", arguments: [204, 200])
    func noBodyFails(status: Int) async throws {
        let scoresError = await callbackError { try await getScores(replying: "", status: status) }
        let biomarkersError = await callbackError { try await getBiomarkers(replying: "", status: status) }

        #expect(scoresError == "No Content: The response has no body.")
        #expect(biomarkersError == "No Content: The response has no body.")
    }
}
