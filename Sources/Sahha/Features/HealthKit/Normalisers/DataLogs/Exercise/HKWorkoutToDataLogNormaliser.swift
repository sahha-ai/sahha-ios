import HealthKit

/// Normalises a workout into one `exercise_session_*` log, plus a child log for
/// each of its events and activities.
///
/// Every value is the log's own span in minutes, `endDate` less `startDate`, so
/// it agrees with the times sent beside it. Pauses are included, as they are in
/// the Android SDK, the wearable integrations and the `exercise_duration`
/// biomarker; `HKWorkout.duration` leaves them out. An event that marks a moment,
/// such as a pause, has no length and is 0.
final class HKWorkoutToDataLogNormaliser: HKSampleToDataLogNormaliserProtocol {
    func normalise(_ sample: HKSample, profileId: String?) -> [DataLog] {
        guard let sample = sample as? HKWorkout,
            let sensor = HKWorkoutType.workoutType().sahhaSensor,
            sensor == .exercise
        else { return [] }

        var properties: [String: String] = [:]

        if let distance = sample.totalDistance {
            let value = distance.doubleValue(for: .meter()).rounded(toPlaces: 4)
            properties["total_distance"] = "\(value)"
        }

        if let energy = sample.totalEnergyBurned {
            let value = energy.doubleValue(for: .largeCalorie()).rounded(toPlaces: 4)
            properties["total_energy_burned"] = "\(value)"
        }

        let additionalProperties: [String: String]? = properties.isEmpty ? nil : properties

        let parent = DataLog(
            profileId: profileId,
            logType: sensor.dataLogType,
            dataType: "exercise_session_\(sample.workoutActivityType.name)",
            value: minutes(from: sample.startDate, to: sample.endDate),
            unit: sensor.unitString,
            source: sample.sourceId,
            recordingMethod: sample.recordingMethod,
            deviceType: sample.deviceType,
            startDate: sample.startDate,
            endDate: sample.endDate,
            additionalProperties: additionalProperties
        )

        var logs = [parent]

        if let workoutEvents = sample.workoutEvents, !workoutEvents.isEmpty {
            logs.append(
                contentsOf: workoutEvents.compactMap { event in
                    DataLog(
                        profileId: profileId,
                        parentId: parent.id,
                        logType: sensor.dataLogType,
                        dataType: "exercise_event_\(event.type.name)",
                        value: minutes(from: event.dateInterval.start, to: event.dateInterval.end),
                        unit: sensor.unitString,
                        source: sample.sourceId,
                        recordingMethod: sample.recordingMethod,
                        deviceType: sample.deviceType,
                        startDate: event.dateInterval.start,
                        endDate: event.dateInterval.end
                    )
                }
            )
        }

        if #available(iOS 16.0, *), !sample.workoutActivities.isEmpty {
            logs.append(
                contentsOf: sample.workoutActivities.compactMap { activity in
                    let endDate = activity.endDate ?? activity.startDate + activity.duration
                    return DataLog(
                        profileId: profileId,
                        parentId: parent.id,
                        logType: sensor.dataLogType,
                        dataType: "exercise_segment_\(activity.workoutConfiguration.activityType.name)",
                        value: minutes(from: activity.startDate, to: endDate),
                        unit: sensor.unitString,
                        source: sample.sourceId,
                        recordingMethod: sample.recordingMethod,
                        deviceType: sample.deviceType,
                        startDate: activity.startDate,
                        endDate: endDate
                    )
                }
            )
        }

        return logs
    }

    private func minutes(from start: Date, to end: Date) -> Double {
        (end.timeIntervalSince(start) / 60).rounded(toPlaces: 4)
    }
}
