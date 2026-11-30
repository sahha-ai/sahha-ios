import HealthKit

/// Normalises each sleep analysis sample into one `sleep_stage_*` log.
///
/// No `sleep_session` log is sent. HealthKit has no sleep session object, and
/// the backend already groups a source's stages into sessions. A session
/// derived here could only cover the samples in one query page, so a night that
/// spans two pages would arrive as two partial sessions, and the backend uses a
/// session it is sent in place of the one it would have derived.
final class HKSleepAnalysisToDataLogNormaliser: HKSampleToDataLogNormaliserProtocol {
    func normalise(_ sample: HKSample, profileId: String?) -> [DataLog] {
        guard let sample = sample as? HKCategorySample,
            let sensor = sample.categoryType.sahhaSensor,
            sensor == .sleep
        else { return [] }

        let sleepStage = HKCategoryValueSleepAnalysis(rawValue: sample.value)?.name ?? "unknown"
        let duration = Calendar.current.dateComponents([.minute], from: sample.startDate, to: sample.endDate).minute ?? 0
        let value = Double(duration).rounded(toPlaces: 4)

        return [
            DataLog(
                profileId: profileId,
                logType: sensor.dataLogType,
                dataType: "sleep_stage_\(sleepStage)",
                value: value,
                unit: sensor.unitString,
                source: sample.sourceId,
                recordingMethod: sample.recordingMethod,
                deviceType: sample.deviceType,
                startDate: sample.startDate,
                endDate: sample.endDate
            )
        ]
    }
}
