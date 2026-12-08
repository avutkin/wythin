import XCTest
import SwiftData
@testable import Wythin

final class HealthIsolationTests: XCTestCase {
    @MainActor func testLargeDiskHistoryDoesNotScanEveryPolarRowForEveryOldHike() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("HealthPolarScale-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let schema = Schema([ActivityLog.self, HRVSample.self])
        let config = ModelConfiguration(schema: schema, url: directory.appendingPathComponent("history.store"), cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        let start = Date(timeIntervalSince1970: 1_000_000_000)
        for batch in 0..<100 {
            try autoreleasepool {
                let context = ModelContext(container); context.autosaveEnabled = false
                for i in 0..<1000 {
                    context.insert(HRVSample(anchorTestTimestamp: start.addingTimeInterval(Double(batch * 1000 + i) * 2), meanBPM: 70))
                }
                try context.save()
            }
        }
        var entries = (1...1000).map {
            HealthEntry(workout: workout(at: start.addingTimeInterval(-Double($0) * 3600)), activityId: UUID())
        }
        let match = HealthEntry(workout: workout(at: start), activityId: UUID())
        entries.append(match)
        let begun = ContinuousClock.now
        try await HealthActivityProjector(modelContainer: container).project(entries)
        let elapsed = begun.duration(to: .now)
        print("Health Polar disk projection: 100000 samples, 1001 workouts, \(elapsed)")
        XCTAssertLessThan(elapsed, .seconds(2), "Unmatched old workouts must share one recording scan")
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<ActivityLog>()).map(\.id), [match.activityId])
    }

    private func workout(at start: Date) -> HealthWorkout {
        HealthWorkout(id: UUID(), activityCode: 52, activityName: "Hiking", startedAt: start,
            endedAt: start.addingTimeInterval(600), activeDurationSeconds: 600,
            source: HealthSourceInfo(bundleIdentifier: "test.watch", name: "Watch"), timezone: "UTC")
    }

    @MainActor func testProjectionRequiresRecordedPulseDuringWorkoutNotBeforeOrAfter() async throws {
        let container = try ModelContainer(for: ActivityLog.self, HRVSample.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        let start = Date(timeIntervalSince1970: 10000)
        let entries = (0..<7).map { HealthEntry(workout: workout(at: start.addingTimeInterval(Double($0) * 3600)), activityId: UUID()) }
        // Before only, exactly at end, missing pulse, invalid pulse, inside,
        // exactly at start, and no Wythin data at all (even with Health stats).
        for (index, offset, bpm) in [(0, -1.0, Float?(70)), (1, 600.0, Float?(70)),
                                     (2, 100.0, nil), (3, 100.0, Float?(0)),
                                     (4, 100.0, Float?(90)), (5, 0.0, Float?(80))] {
            context.insert(HRVSample(anchorTestTimestamp: entries[index].workout.startedAt.addingTimeInterval(offset), meanBPM: bpm))
        }
        try context.save()
        try await HealthActivityProjector(modelContainer: container).project(entries)
        let rows = try ModelContext(container).fetch(FetchDescriptor<ActivityLog>())
        XCTAssertEqual(Set(rows.map(\.id)), Set([entries[4].activityId, entries[5].activityId]))
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<HRVSample>()), 6)
    }

    @MainActor func testReconciliationRemovesOldUnrecordedHikeAndRestoresItWhenPolarDataArrives() async throws {
        let container = try ModelContainer(for: ActivityLog.self, HRVSample.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container), projector = HealthActivityProjector(modelContainer: container)
        var entry = HealthEntry(workout: workout(at: Date(timeIntervalSince1970: 10000)), activityId: UUID())
        entry.title = "My hike"; entry.notes = "Keep this note"
        let imported = ActivityLog(activityType: "Exercise", startedAt: entry.workout.startedAt, endedAt: entry.workout.endedAt)
        imported.id = entry.activityId; imported.origin = "apple_health"; imported.externalWorkoutID = entry.workout.id.uuidString
        imported.notes = entry.notes
        let manual = ActivityLog(activityType: "Exercise", startedAt: entry.workout.startedAt, endedAt: entry.workout.endedAt)
        manual.notes = "Manual note"
        context.insert(imported); context.insert(manual); try context.save()
        try await projector.project([entry])
        let first = try ModelContext(container).fetch(FetchDescriptor<ActivityLog>())
        XCTAssertEqual(first.map(\.id), [manual.id])
        XCTAssertEqual(first.first?.notes, "Manual note")
        let writer = ModelContext(container)
        writer.insert(HRVSample(anchorTestTimestamp: entry.workout.startedAt.addingTimeInterval(10), meanBPM: 90))
        try writer.save()
        try await projector.project([entry])
        try await projector.project([entry])
        let restored = try ModelContext(container).fetch(FetchDescriptor<ActivityLog>())
        XCTAssertEqual(restored.count, 2, "Rechecks must not duplicate workouts")
        XCTAssertEqual(restored.first(where: \.isHealthImported)?.id, entry.activityId)
        XCTAssertEqual(restored.first(where: \.isHealthImported)?.notes, "Keep this note")
        XCTAssertEqual(restored.first(where: \.isHealthImported)?.activitySubtype, "My hike")
    }

    @MainActor func testProjectionPreservesRecordedTimeZoneIncludingUnknownZone() async throws {
        let schema = Schema([HRVSession.self, HRVSample.self, ResonanceResult.self, TrainSession.self, ActivityLog.self, DailyAnchor.self, UsageEventLog.self, FeltStateLog.self, SleepWindowOverride.self])
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let projector = HealthActivityProjector(modelContainer: container)
        var workout = HealthWorkout(id: UUID(), activityCode: 37, activityName: "Running", startedAt: Date(timeIntervalSince1970: 10000), endedAt: Date(timeIntervalSince1970: 10600), activeDurationSeconds: 600, source: HealthSourceInfo(bundleIdentifier: "test", name: "Watch"), timezone: "Asia/Dubai")
        let activityId = UUID()
        container.mainContext.insert(HRVSample(anchorTestTimestamp: workout.startedAt, meanBPM: 80))
        try container.mainContext.save()
        try await projector.project([HealthEntry(workout: workout, activityId: activityId)])
        let first = try ModelContext(container).fetch(FetchDescriptor<ActivityLog>())
        XCTAssertEqual(first.first?.timezone, "Asia/Dubai")
        workout.timezone = nil
        try await projector.project([HealthEntry(workout: workout, activityId: activityId)])
        let second = try ModelContext(container).fetch(FetchDescriptor<ActivityLog>())
        XCTAssertNil(second.first?.timezone, "An unknown historical zone must not become the importing phone's zone")
        XCTAssertEqual(second.first?.startedAt, workout.startedAt)
    }
    @MainActor func testProjectionSavesMetadataBeforePolarCalculationsAndInvalidatesChangedWindows() async throws {
        let schema = Schema([ActivityLog.self, HRVSample.self, HRVSession.self])
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let projector = HealthActivityProjector(modelContainer: container)
        var workout = HealthWorkout(id: UUID(), activityCode: 37, activityName: "Running",
            startedAt: Date(timeIntervalSince1970: 10000), endedAt: Date(timeIntervalSince1970: 10600),
            activeDurationSeconds: 600, source: HealthSourceInfo(bundleIdentifier: "test", name: "Watch"), timezone: "Asia/Dubai")
        let id = UUID()
        container.mainContext.insert(HRVSample(anchorTestTimestamp: workout.startedAt, meanBPM: 80))
        try container.mainContext.save()
        try await projector.project([HealthEntry(workout: workout, activityId: id)])
        let firstContext = ModelContext(container)
        let first = try XCTUnwrap(try firstContext.fetch(FetchDescriptor<ActivityLog>()).first)
        XCTAssertNil(first.settledAt, "Import must durably save metadata without waiting for expensive Polar calculations")
        XCTAssertEqual(first.id, id)
        first.settledAt = Date(timeIntervalSince1970: 20000)
        first.duringHR = 80
        try firstContext.save()
        try await projector.project([HealthEntry(workout: workout, activityId: id)])
        let unchanged = try XCTUnwrap(try ModelContext(container).fetch(FetchDescriptor<ActivityLog>()).first)
        XCTAssertEqual(unchanged.settledAt, Date(timeIntervalSince1970: 20000))
        XCTAssertEqual(unchanged.duringHR, 80)
        workout.endedAt = Date(timeIntervalSince1970: 11200)
        try await projector.project([HealthEntry(workout: workout, activityId: id)])
        let changed = try XCTUnwrap(try ModelContext(container).fetch(FetchDescriptor<ActivityLog>()).first)
        XCTAssertNil(changed.settledAt, "A changed interval must become eligible for background repair")
        XCTAssertTrue(changed.needsWindowRefresh())
        XCTAssertEqual(changed.endedAt, workout.endedAt)
    }

    @MainActor func testImportedActivitiesNeverEnterAutomaticAIQueue() throws {
        let container = try ModelContainer(for: ActivityLog.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let imported = ActivityLog(activityType: "Exercise", startedAt: .now.addingTimeInterval(-120), endedAt: .now)
        imported.origin = "apple_health"; imported.externalWorkoutID = UUID().uuidString
        let manual = ActivityLog(activityType: "Exercise", startedAt: .now.addingTimeInterval(-600), endedAt: .now.addingTimeInterval(-300))
        context.insert(imported); context.insert(manual); try context.save()
        let pending = InsightGenerator.pendingActivities(context: context, limit: 1)
        XCTAssertEqual(pending.map(\.id), [manual.id])
    }
    @MainActor func testHealthOriginPersistsWithoutChangingExistingActivityFields() throws {
        let container = try ModelContainer(for: ActivityLog.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        let manual = ActivityLog(activityType: "Exercise", startedAt: .now, endedAt: .now, isManual: true)
        manual.notes = "Keep this"; manual.beforeRMSSD = 42
        let imported = ActivityLog(activityType: "Exercise", startedAt: .now, endedAt: .now, isManual: true)
        imported.origin = "apple_health"; imported.externalWorkoutID = UUID().uuidString
        context.insert(manual); context.insert(imported); try context.save()
        let reloaded = try ModelContext(container).fetch(FetchDescriptor<ActivityLog>())
        XCTAssertEqual(reloaded.filter(\.isHealthImported).count, 1)
        XCTAssertEqual(reloaded.first { !$0.isHealthImported }?.notes, "Keep this")
        XCTAssertEqual(reloaded.first { !$0.isHealthImported }?.beforeRMSSD, 42)
    }
}
