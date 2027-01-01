import Foundation
import HealthKit
import Testing

@testable import Sahha

// Regression tests for the value of workout logs. Every exercise log was sent
// with a value of 1 and the unit "minute", whatever the workout's length.

private let workoutStart = Date(timeIntervalSince1970: 1_798_000_000)

private func makeWorkout(
    lasting seconds: TimeInterval,
    events: [HKWorkoutEvent]? = nil
) -> HKWorkout {
    HKWorkout(
        activityType: .running,
        start: workoutStart,
        end: workoutStart.addingTimeInterval(seconds),
        workoutEvents: events,
        totalEnergyBurned: nil,
        totalDistance: nil,
        metadata: nil
    )
}

private func makeEvent(
    _ type: HKWorkoutEventType,
    at offset: TimeInterval,
    lasting seconds: TimeInterval = 0
) -> HKWorkoutEvent {
    HKWorkoutEvent(
        type: type,
        dateInterval: DateInterval(start: workoutStart.addingTimeInterval(offset), duration: seconds),
        metadata: nil
    )
}

private func normalise(_ workout: HKWorkout) -> [DataLog] {
    HKWorkoutToDataLogNormaliser().normalise(workout, profileId: "test-profile")
}

@Test("Workout log: the session's value is its duration in minutes", arguments: [
    (TimeInterval(42 * 60), 42.0),
    (TimeInterval(90), 1.5),
    (TimeInterval(100), 1.6667),
    (TimeInterval(3 * 3600), 180.0),
])
func workoutSessionValueIsDuration(seconds: TimeInterval, minutes: Double) throws {
    let session = try #require(normalise(makeWorkout(lasting: seconds)).first)

    #expect(session.dataType == "exercise_session_running")
    #expect(session.value == minutes)
    #expect(session.unit == "minute")
    #expect(session.parentId == nil)
}

@Test("Workout log: a pause stays in the session's value, as in its start and end times")
func workoutSessionValueIncludesPauses() throws {
    let workout = makeWorkout(lasting: 30 * 60, events: [
        makeEvent(.pause, at: 10 * 60),
        makeEvent(.resume, at: 15 * 60),
    ])
    // The case only means something if HealthKit took the pause off its own duration.
    try #require(workout.duration == 25 * 60)

    let session = try #require(normalise(workout).first)

    #expect(session.value == 30)
    #expect(session.endDate.timeIntervalSince(session.startDate) == 30 * 60)
}

@Test("Workout log: an event's value is its own duration, and 0 for a moment")
func workoutEventValueIsItsOwnDuration() throws {
    let logs = normalise(makeWorkout(lasting: 30 * 60, events: [
        makeEvent(.lap, at: 0, lasting: 6 * 60),
        makeEvent(.segment, at: 6 * 60, lasting: 45),
        makeEvent(.marker, at: 20 * 60),
    ]))
    let session = try #require(logs.first)
    let events = logs.filter { $0.dataType.hasPrefix("exercise_event_") }

    #expect(events.map(\.dataType).sorted() == ["exercise_event_lap", "exercise_event_marker", "exercise_event_segment"])
    #expect(events.first { $0.dataType == "exercise_event_lap" }?.value == 6)
    #expect(events.first { $0.dataType == "exercise_event_segment" }?.value == 0.75)
    #expect(events.first { $0.dataType == "exercise_event_marker" }?.value == 0)
    #expect(events.allSatisfy { $0.unit == "minute" && $0.parentId == session.id })
}

@available(iOS 16.0, *)
@Test("Workout log: a segment's value is its own duration in minutes")
func workoutSegmentValueIsItsOwnDuration() throws {
    // HealthKit gives a workout made without activities one that spans it.
    let workout = makeWorkout(lasting: 42 * 60)
    try #require(workout.workoutActivities.count == 1)

    let logs = normalise(workout)
    let session = try #require(logs.first)
    let segment = try #require(logs.first { $0.dataType == "exercise_segment_running" })

    #expect(segment.value == 42)
    #expect(segment.unit == "minute")
    #expect(segment.parentId == session.id)
}
