import XCTest
import SwiftData
import Observation
@testable import Wythin

@MainActor
final class ActivityWindowMaintenanceTests: XCTestCase {
    private func container() throws -> ModelContainer {
        let schema = Schema([ActivityLog.self, HRVSample.self, HRVSession.self])
        return try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
    }

    func testSettledActivityWithoutPolarStressDoesNotReenterLaunchBackfill() {
        let now = Date()
        let row = ActivityLog(activityType: "Exercise", startedAt: now.addingTimeInterval(-7200),
                              endedAt: now.addingTimeInterval(-3600))
        row.origin = "apple_health"
        row.settledAt = now.addingTimeInterval(-1800)
        XCTAssertNil(row.duringStress)
        XCTAssertFalse(row.needsWindowRefresh(now: now), "Nil stress is valid missing Polar data, not an unfinished calculation")
    }

    private final class Gate: @unchecked Sendable {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var calls = 0
        func next() -> Int { lock.lock(); defer { lock.unlock() }; calls += 1; return calls }
        var count: Int { lock.lock(); defer { lock.unlock() }; return calls }
    }

    func testMaintenanceLeavesMainActorResponsiveAndCoalescesForegroundRequests() async throws {
        let gate = Gate()
        let worker = ActivityWindowMaintenance(container: try container()) { _ in
            XCTAssertFalse(Thread.isMainThread, "The symbolicated watchdog was a main-thread window fetch")
            if gate.next() == 1 {
                gate.entered.signal()
                XCTAssertEqual(gate.release.wait(timeout: .now() + 1), .success,
                               "Main actor must be able to release a running maintenance job")
            }
        }
        let first = worker.request()
        let entered = await Task.detached { gate.entered.wait(timeout: .now() + 3) == .success }.value
        XCTAssertTrue(entered)
        var requests: [Task<Void, Never>] = []
        for _ in 0..<20 { requests.append(worker.request()) }
        gate.release.signal()
        await first.value
        for task in requests { await task.value }
        XCTAssertEqual(gate.count, 2, "Concurrent requests require at most one follow-up pass")
    }

    func testFailedMaintenanceCanBeRetried() async throws {
        let gate = Gate()
        let worker = ActivityWindowMaintenance(container: try container()) { _ in
            if gate.next() == 1 { throw CocoaError(.fileReadNoPermission) }
        }
        await worker.request().value
        await worker.request().value
        XCTAssertEqual(gate.count, 2)
    }

    func testLargeHistoryRepairPersistsResultsAndLeavesSettledEmptyActivitiesAlone() async throws {
        let defaults = UserDefaults.standard
        let old = defaults.object(forKey: "activityBackfillVersion")
        defaults.set(ActivityLog.currentBackfillVersion, forKey: "activityBackfillVersion")
        defer {
            if let old { defaults.set(old, forKey: "activityBackfillVersion") }
            else { defaults.removeObject(forKey: "activityBackfillVersion") }
        }
        let store = try container()
        let start = Date(timeIntervalSince1970: 1_000_000)
        let settled = start.addingTimeInterval(-86400)
        let context = ModelContext(store)
        for i in 0..<20_000 {
            let point = HRVSample(anchorTestTimestamp: start.addingTimeInterval(Double(i) * 30), meanBPM: 65)
            point.sdnn = 40; point.rmssd = 30; point.signalQuality = 0.95
            context.insert(point)
        }
        for i in 0..<100 {
            let before = start.addingTimeInterval(-Double(i + 10) * 86400)
            let row = ActivityLog(activityType: "Exercise", startedAt: before,
                                  endedAt: before.addingTimeInterval(1800))
            row.origin = "apple_health"; row.settledAt = settled
            context.insert(row)
        }
        let pending = ActivityLog(activityType: "Exercise", startedAt: start,
                                  endedAt: start.addingTimeInterval(3600))
        let pendingID = pending.id
        context.insert(pending)
        try context.save()
        let worker = ActivityWindowMaintenance(container: store)
        await worker.request().value
        let read = ModelContext(store)
        let rows = try read.fetch(FetchDescriptor<ActivityLog>())
        XCTAssertEqual(rows.count, 101)
        let repaired = try XCTUnwrap(rows.first { $0.id == pendingID })
        XCTAssertNotNil(repaired.settledAt)
        XCTAssertEqual(repaired.duringHR, 65)
        XCTAssertFalse(repaired.needsWindowRefresh())
        XCTAssertTrue(rows.filter { $0.id != pendingID }.allSatisfy { $0.settledAt == settled },
                      "Already settled empty windows must not be fetched/recomputed each launch")
        XCTAssertEqual(try read.fetchCount(FetchDescriptor<HRVSample>()), 20_000)
    }

    func testHealthProjectionWaitsForOldWriterAndAutomaticallyRepairsNewInterval() async throws {
        let store = try container()
        let ctx = ModelContext(store)
        let start = Date(timeIntervalSince1970: 10000)
        var workout = HealthWorkout(id: UUID(), activityCode: 37, activityName: "Running",
            startedAt: start, endedAt: start.addingTimeInterval(600), activeDurationSeconds: 600,
            source: HealthSourceInfo(bundleIdentifier: "test", name: "Watch"), timezone: "Asia/Dubai")
        let id = UUID()
        let row = ActivityLog(activityType: "Exercise", startedAt: start, endedAt: workout.endedAt)
        row.id = id; row.origin = "apple_health"; row.externalWorkoutID = workout.id.uuidString
        ctx.insert(row)
        let point = HRVSample(anchorTestTimestamp: start.addingTimeInterval(3700), meanBPM: 90)
        point.sdnn = 40; point.rmssd = 30; point.signalQuality = 0.95
        ctx.insert(point); try ctx.save()
        let gate = Gate()
        let worker = ActivityWindowMaintenance(container: store) { container in
            XCTAssertFalse(Thread.isMainThread)
            let context = ModelContext(container)
            if gate.next() == 1 {
                let old = try XCTUnwrap(try context.fetch(FetchDescriptor<ActivityLog>()).first)
                gate.entered.signal()
                _ = gate.release.wait(timeout: .now() + 3)
                old.duringHR = 60; old.duringStress = 30; old.settledAt = Date()
                try context.save()
            } else {
                ActivityLog.backfillMissingWindows(context: context)
            }
        }
        let running = worker.request()
        let entered = await Task.detached { gate.entered.wait(timeout: .now() + 3) == .success }.value
        XCTAssertTrue(entered)
        workout.startedAt = start.addingTimeInterval(3600)
        workout.endedAt = start.addingTimeInterval(4200)
        var projected = false
        let importing = Task {
            try await worker.projectHealthActivities([HealthEntry(workout: workout, activityId: id)])
            projected = true
        }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(projected)
        gate.release.signal()
        try await importing.value; await running.value
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var repaired: ActivityLog?
        repeat {
            await Task.yield()
            repaired = try ModelContext(store).fetch(FetchDescriptor<ActivityLog>()).first
            if repaired?.duringHR == 90, repaired?.settledAt != nil { break }
        } while ContinuousClock.now < deadline
        XCTAssertEqual(repaired?.startedAt, start.addingTimeInterval(3600))
        XCTAssertEqual(repaired?.duringHR, 90, "Projection must schedule repair without another foreground event")
        XCTAssertNotNil(repaired?.settledAt)
        XCTAssertEqual(try ModelContext(store).fetchCount(FetchDescriptor<HRVSample>()), 1)
    }

    func testNewerHealthDeletionSupersedesSnapshotWaitingForMaintenance() async throws {
        for _ in 0..<16 {
            let store = try container(), gate = Gate()
            let workout = HealthWorkout(id: UUID(), activityCode: 37, activityName: "Running",
                startedAt: Date(timeIntervalSince1970: 10000), endedAt: Date(timeIntervalSince1970: 10600),
                activeDurationSeconds: 600, source: HealthSourceInfo(bundleIdentifier: "test", name: "Watch"), timezone: "UTC")
            let entry = HealthEntry(workout: workout, activityId: UUID())
            store.mainContext.insert(HRVSample(anchorTestTimestamp: workout.startedAt, meanBPM: 80))
            try store.mainContext.save()
            let worker = ActivityWindowMaintenance(container: store) { _ in
                if gate.next() == 1 {
                    gate.entered.signal()
                    _ = gate.release.wait(timeout: .now() + 3)
                }
            }
            let running = worker.request()
            let entered = await Task.detached { gate.entered.wait(timeout: .now() + 3) == .success }.value
            XCTAssertTrue(entered)
            let stale = Task { try await worker.projectHealthActivities([entry]) }
            for _ in 0..<20 { await Task.yield() }
            let deletion = Task { try await worker.projectHealthActivities([]) }
            for _ in 0..<20 { await Task.yield() }
            gate.release.signal()
            try await stale.value; try await deletion.value; await running.value
            XCTAssertEqual(try ModelContext(store).fetchCount(FetchDescriptor<ActivityLog>()), 0,
                           "An older waiting snapshot must never resurrect a newly deleted imported workout")
        }
    }

    func testProjectionSkipsDensePolarHistoryBetweenWorkouts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let schema = Schema([ActivityLog.self, HRVSample.self])
        let configuration = ModelConfiguration(schema: schema, url: directory.appendingPathComponent("history.store"),
                                               cloudKitDatabase: .none)
        let store = try ModelContainer(for: schema, configurations: configuration)
        let first = Date(timeIntervalSince1970: 1_000_000_000)
        let last = first.addingTimeInterval(600 * 86_400)
        let entries = [first, last].map { start in
            HealthEntry(workout: HealthWorkout(id: UUID(), activityCode: 52, activityName: "Hiking",
                startedAt: start, endedAt: start.addingTimeInterval(600), activeDurationSeconds: 600,
                source: HealthSourceInfo(bundleIdentifier: "watch", name: "Watch"), timezone: "UTC"), activityId: UUID())
        }
        for batch in 0..<120 {
            try autoreleasepool {
                let writer = ModelContext(store)
                for index in 0..<1000 {
                    let timestamp = first.addingTimeInterval(Double(batch * 1000 + index + 1000) * 2)
                    writer.insert(HRVSample(anchorTestTimestamp: timestamp, meanBPM: 70))
                }
                try writer.save()
            }
        }
        let writer = ModelContext(store)
        writer.insert(HRVSample(anchorTestTimestamp: first, meanBPM: 35))
        writer.insert(HRVSample(anchorTestTimestamp: last, meanBPM: 210))
        try writer.save()

        let projector = HealthActivityProjector(modelContainer: store)
        let begun = ContinuousClock.now
        for _ in 0..<4 { try await projector.project(entries) }
        let elapsed = begun.duration(to: .now)
        print("Dense Polar history between workout intervals, four projections: \(elapsed)")
        XCTAssertLessThan(elapsed, .seconds(2), "Workout admission read the Polar rows between workouts")
        let rows = try ModelContext(store).fetch(FetchDescriptor<ActivityLog>())
        XCTAssertEqual(Set(rows.map(\.id)), Set(entries.map(\.activityId)))
    }

    func testAdmissionFollowsOnlyDurableChangesToTheWitnessSample() async throws {
        let store = try container()
        let writer = ModelContext(store)
        writer.autosaveEnabled = false
        let start = Date(timeIntervalSince1970: 10_000)
        let entries = [start, start.addingTimeInterval(300)].map { date in
            HealthEntry(workout: HealthWorkout(id: UUID(), activityCode: 52, activityName: "Hiking",
                startedAt: date, endedAt: date.addingTimeInterval(600), activeDurationSeconds: 600,
                source: HealthSourceInfo(bundleIdentifier: "watch", name: "Watch"), timezone: "UTC"), activityId: UUID())
        }
        let row = HRVSample(anchorTestTimestamp: start, meanBPM: 70)
        writer.insert(row)
        try writer.save()
        let projector = HealthActivityProjector(modelContainer: store)
        func activityIDs() throws -> Set<UUID> {
            Set(try ModelContext(store).fetch(FetchDescriptor<ActivityLog>()).map(\.id))
        }

        try await projector.project(entries)
        XCTAssertEqual(try activityIDs(), [entries[0].activityId])

        row.timestamp = start.addingTimeInterval(300)
        try await projector.project(entries)
        XCTAssertEqual(try activityIDs(), [entries[0].activityId], "Uncommitted rows cannot admit a workout")
        try writer.save()
        try await projector.project(entries)
        XCTAssertEqual(try activityIDs(), [entries[0].activityId, entries[1].activityId])

        row.meanBPM = 211
        try writer.save()
        try await projector.project(entries)
        XCTAssertTrue(try activityIDs().isEmpty)

        row.meanBPM = 80
        try writer.save()
        try await projector.project(entries)
        XCTAssertEqual(try activityIDs(), [entries[0].activityId, entries[1].activityId])

        writer.delete(row)
        try writer.save()
        try await projector.project(entries)
        XCTAssertTrue(try activityIDs().isEmpty, "A deleted witness must never preserve an unrecorded workout")
    }

    func testCancelledAdmissionDoesNotDeleteAnExistingWorkout() async throws {
        let store = try container()
        let start = Date(timeIntervalSince1970: 10_000)
        let workout = HealthWorkout(id: UUID(), activityCode: 52, activityName: "Hiking",
            startedAt: start, endedAt: start.addingTimeInterval(600), activeDurationSeconds: 600,
            source: HealthSourceInfo(bundleIdentifier: "watch", name: "Watch"), timezone: "UTC")
        let entry = HealthEntry(workout: workout, activityId: UUID())
        store.mainContext.insert(HRVSample(anchorTestTimestamp: start, meanBPM: 80))
        try store.mainContext.save()
        let projector = HealthActivityProjector(modelContainer: store)
        try await projector.project([entry])

        let deletion = Task { try await projector.project([]) }
        deletion.cancel()
        do {
            _ = try await deletion.value
            XCTFail("A cancelled projection must stop before applying its snapshot")
        } catch is CancellationError {}
        XCTAssertEqual(try ModelContext(store).fetch(FetchDescriptor<ActivityLog>()).map(\.id), [entry.activityId])
    }

    func testPendingHealthProjectionResumesAfterBackgroundingAnInFlightRepair() async throws {
        let store = try container(), gate = Gate()
        let start = Date(timeIntervalSince1970: 10_000)
        let workout = HealthWorkout(id: UUID(), activityCode: 52, activityName: "Hiking",
            startedAt: start, endedAt: start.addingTimeInterval(600), activeDurationSeconds: 600,
            source: HealthSourceInfo(bundleIdentifier: "watch", name: "Watch"), timezone: "UTC")
        let entry = HealthEntry(workout: workout, activityId: UUID())
        store.mainContext.insert(HRVSample(anchorTestTimestamp: start, meanBPM: 80))
        try store.mainContext.save()
        let worker = ActivityWindowMaintenance(container: store) { _ in
            if gate.next() == 1 {
                gate.entered.signal()
                _ = gate.release.wait(timeout: .now() + 3)
                XCTAssertTrue(Task.isCancelled)
            }
        }
        try await worker.projectHealthActivities([entry])
        let entered = await Task.detached { gate.entered.wait(timeout: .now() + 3) == .success }.value
        XCTAssertTrue(entered)
        let deletion = Task { try await worker.projectHealthActivities([]) }
        for _ in 0..<20 { await Task.yield() }
        worker.setForeground(false)
        gate.release.signal()
        try await deletion.value
        await worker.request().value
        XCTAssertEqual(try ModelContext(store).fetchCount(FetchDescriptor<ActivityLog>()), 1)
        XCTAssertEqual(gate.count, 1)

        worker.setForeground(true)
        await worker.request().value
        XCTAssertEqual(try ModelContext(store).fetchCount(FetchDescriptor<ActivityLog>()), 0)
        XCTAssertEqual(gate.count, 2)
    }

    func testMaintenanceRechecksHealthAfterLatePolarRestoreAndComputesThreeWindows() async throws {
        let store = try container()
        let start = Date(timeIntervalSince1970: 10000)
        let workout = HealthWorkout(id: UUID(), activityCode: 52, activityName: "Hiking",
            startedAt: start, endedAt: start.addingTimeInterval(600), activeDurationSeconds: 600,
            source: HealthSourceInfo(bundleIdentifier: "watch", name: "Watch"), timezone: "UTC")
        let worker = ActivityWindowMaintenance(container: store) { container in
            let context = ModelContext(container)
            for row in try context.fetch(FetchDescriptor<ActivityLog>()) where row.needsWindowRefresh() {
                row.computeHRVWindows(context: context)
            }
            try context.save()
        }
        try await worker.projectHealthActivities([HealthEntry(workout: workout, activityId: UUID())])
        await worker.request().value
        XCTAssertEqual(try ModelContext(store).fetchCount(FetchDescriptor<ActivityLog>()), 0)
        let writer = ModelContext(store)
        for (offset, hr) in [(-120.0, Float(60)), (300.0, Float(100)), (720.0, Float(70))] {
            writer.insert(HRVSample(anchorTestTimestamp: start.addingTimeInterval(offset), meanBPM: hr,
                                    rmssd: 30, sdnn: 40))
        }
        try writer.save()
        await worker.request().value
        let row = try XCTUnwrap(try ModelContext(store).fetch(FetchDescriptor<ActivityLog>()).first)
        XCTAssertEqual(row.beforeHR, 60)
        XCTAssertEqual(row.duringHR, 100)
        XCTAssertEqual(row.afterHR, 70)
        XCTAssertNotNil(row.settledAt)

        // A settled activity must still pick up a delayed recovery measurement.
        let late = ModelContext(store)
        late.insert(HRVSample(anchorTestTimestamp: start.addingTimeInterval(750), meanBPM: 90,
                              rmssd: 30, sdnn: 40))
        try late.save()
        worker.recordedSamplesDidChange(at: start.addingTimeInterval(750))
        await worker.request().value
        let updated = try XCTUnwrap(try ModelContext(store).fetch(FetchDescriptor<ActivityLog>()).first)
        XCTAssertEqual(updated.afterHR, 80)

        // Cloud restore does not replay the BLE callback, so it has its own
        // explicit invalidation, including historical settled entries.
        late.insert(HRVSample(anchorTestTimestamp: start.addingTimeInterval(-60), meanBPM: 80,
                              rmssd: 30, sdnn: 40))
        try late.save()
        await worker.request(refreshHealthWindows: true).value
        let restored = try XCTUnwrap(try ModelContext(store).fetch(FetchDescriptor<ActivityLog>()).first)
        XCTAssertEqual(restored.beforeHR, 70)
    }

    func testOpenDetailIsNotifiedOfNewRecoveryDataBeforeWindowSettles() async throws {
        let store = try container(), now = Date()
        let workout = HealthWorkout(id: UUID(), activityCode: 52, activityName: "Hiking",
            startedAt: now.addingTimeInterval(-660), endedAt: now.addingTimeInterval(-60), activeDurationSeconds: 600,
            source: HealthSourceInfo(bundleIdentifier: "watch", name: "Watch"), timezone: "UTC")
        let context = ModelContext(store)
        context.insert(HRVSample(anchorTestTimestamp: now.addingTimeInterval(-300), meanBPM: 100, rmssd: 30, sdnn: 40))
        try context.save()
        let worker = ActivityWindowMaintenance(container: store) { container in
            let ctx = ModelContext(container)
            for row in try ctx.fetch(FetchDescriptor<ActivityLog>()) where row.needsWindowRefresh() {
                row.computeHRVWindows(context: ctx)
            }
            try ctx.save()
        }
        try await worker.projectHealthActivities([HealthEntry(workout: workout, activityId: UUID())])
        await worker.request().value
        let previous = worker.revision
        let refreshed = expectation(description: "Open chart observes finished maintenance")
        withObservationTracking { _ = worker.revision } onChange: { refreshed.fulfill() }
        worker.setForeground(false)
        context.insert(HRVSample(anchorTestTimestamp: now.addingTimeInterval(-20), meanBPM: 70, rmssd: 30, sdnn: 40))
        try context.save()
        worker.recordedSamplesDidChange(at: now.addingTimeInterval(-20))
        await worker.request().value
        XCTAssertEqual(worker.revision, previous)
        worker.setForeground(true)
        await worker.request().value
        await fulfillment(of: [refreshed], timeout: 0.2)
        XCTAssertGreaterThan(worker.revision, previous)
        let row = try XCTUnwrap(try ModelContext(store).fetch(FetchDescriptor<ActivityLog>()).first)
        XCTAssertEqual(row.afterHR, 70)
        XCTAssertNil(row.settledAt, "Charts must refresh before the ten-minute window finishes")
    }

    func testRestoreInvalidationWaitsForHealthSnapshotToLoad() async throws {
        let store = try container(), context = ModelContext(store)
        let start = Date(timeIntervalSince1970: 10000)
        let workout = HealthWorkout(id: UUID(), activityCode: 52, activityName: "Hiking", startedAt: start,
            endedAt: start.addingTimeInterval(600), activeDurationSeconds: 600,
            source: HealthSourceInfo(bundleIdentifier: "watch", name: "Watch"), timezone: "UTC")
        let row = ActivityLog(activityType: "Exercise", startedAt: start, endedAt: workout.endedAt)
        row.origin = "apple_health"; row.externalWorkoutID = workout.id.uuidString
        row.duringHR = 60; row.settledAt = Date()
        let id = row.id
        context.insert(row)
        context.insert(HRVSample(anchorTestTimestamp: start, meanBPM: 100, rmssd: 30, sdnn: 40))
        try context.save()
        let worker = ActivityWindowMaintenance(container: store) { container in
            let ctx = ModelContext(container)
            for row in try ctx.fetch(FetchDescriptor<ActivityLog>()) where row.needsWindowRefresh() {
                row.computeHRVWindows(context: ctx)
            }
            try ctx.save()
        }
        await worker.request(refreshHealthWindows: true).value
        try await worker.projectHealthActivities([HealthEntry(workout: workout, activityId: id)])
        await worker.request().value
        let saved = try XCTUnwrap(try ModelContext(store).fetch(FetchDescriptor<ActivityLog>()).first)
        XCTAssertEqual(saved.duringHR, 100, "Restored metrics must not leave summaries from before restore")
    }

    func testFailedMigrationSliceDoesNotAdvanceCursorAndRetryCompletesRemainingRows() throws {
        let defaults = UserDefaults.standard
        let keys = ["activityBackfillVersion", "activityBackfillCursor"]
        let old = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, old) {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        } }
        defaults.set(0, forKey: keys[0]); defaults.removeObject(forKey: keys[1])
        let store = try container()
        // Use one real persisted store for both the failing writer and fresh readers.
        let writer = ModelContext(store); writer.autosaveEnabled = false
        let original = Date(timeIntervalSince1970: 500)
        for i in 0..<13 {
            let start = Date(timeIntervalSince1970: 1000 + Double(i) * 3600)
            let row = ActivityLog(activityType: "Exercise", startedAt: start, endedAt: start.addingTimeInterval(600))
            row.settledAt = original
            writer.insert(row)
        }
        try writer.save()
        var saves = 0
        ActivityLog.migrate(context: writer) { ctx in
            saves += 1
            if saves == 2 { throw CocoaError(.fileWriteOutOfSpace) }
            try ctx.save()
        }
        XCTAssertEqual(saves, 2)
        XCTAssertEqual(defaults.integer(forKey: keys[0]), 0)
        XCTAssertEqual(defaults.object(forKey: keys[1]) as? Date, Date(timeIntervalSince1970: 1000 + 5 * 3600))
        let read = ModelContext(store)
        let partial = try read.fetch(FetchDescriptor<ActivityLog>())
        XCTAssertEqual(partial.filter { $0.settledAt == original }.count, 7)
        writer.rollback()
        ActivityLog.migrate(context: ModelContext(store))
        XCTAssertEqual(defaults.integer(forKey: keys[0]), ActivityLog.currentBackfillVersion)
        XCTAssertNil(defaults.object(forKey: keys[1]))
        let complete = try ModelContext(store).fetch(FetchDescriptor<ActivityLog>())
        XCTAssertTrue(complete.allSatisfy { $0.settledAt != original })
    }

    func testUploadAndInsightWaitForRecoveredInitialActivityValues() async throws {
        let defaults = UserDefaults.standard
        let keys = [ActivityUploadWatermark.key, "activityBackfillVersion"]
        let old = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, old) {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        } }
        defaults.removeObject(forKey: ActivityUploadWatermark.key)
        defaults.set(ActivityLog.currentBackfillVersion, forKey: keys[1])

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let schema = Schema([ActivityLog.self, HRVSample.self, HRVSession.self])
        let configuration = ModelConfiguration(schema: schema, url: directory.appendingPathComponent("activities.store"),
                                               cloudKitDatabase: .none)
        let store = try ModelContainer(for: schema, configurations: configuration)
        let writer = store.mainContext
        let start = Date.now.addingTimeInterval(-300)
        let first = ActivityLog(activityType: "Meditation", startedAt: start.addingTimeInterval(-300),
                                endedAt: start, isManual: true)
        let finished = ActivityLog(activityType: "Meditation", startedAt: start, isManual: false)
        writer.insert(first)
        writer.insert(finished)
        writer.insert(HRVSample(anchorTestTimestamp: start.addingTimeInterval(30),
                                meanBPM: 72, rmssd: 30, sdnn: 40))
        try writer.save()
        ActivityLogging.end(finished, context: writer, client: nil)
        let end = try XCTUnwrap(finished.endedAt)
        let tied = ActivityLog(activityType: "Meditation", startedAt: start, endedAt: end, isManual: true)
        let later = ActivityLog(activityType: "Meditation", startedAt: start,
                                endedAt: end.addingTimeInterval(120), isManual: true)
        writer.insert(tied)
        writer.insert(later)
        try writer.save()

        var sent: [ActivityUploadPayload] = []
        let uploader = ActivityUploader { sent.append($0) }
        await uploader.flushPending(context: writer)
        XCTAssertEqual(sent.map(\.id), [first.id.uuidString])
        XCTAssertEqual(ActivityUploadWatermark.value, first.endedAt)
        XCTAssertFalse(InsightGenerator.pendingActivities(context: writer).contains { $0.id == finished.id })
        XCTAssertTrue(InsightGenerator.pendingActivities(context: writer).contains { $0.id == later.id })

        // Reopening the durable store has no in-memory Finish job.
        let reopened = try ModelContainer(for: schema, configurations: configuration)
        let repair = ModelContext(reopened)
        let before = try XCTUnwrap(try repair.fetch(FetchDescriptor<ActivityLog>()).first { $0.id == finished.id })
        XCTAssertEqual(before.initialWindowsPending, true)
        ActivityLog.backfillMissingWindows(context: repair)
        let read = ModelContext(reopened)
        let after = try XCTUnwrap(try read.fetch(FetchDescriptor<ActivityLog>()).first { $0.id == finished.id })
        XCTAssertEqual(after.initialWindowsPending, false)
        XCTAssertTrue(InsightGenerator.pendingActivities(context: read).contains { $0.id == finished.id })
        await uploader.flushPending(context: read)
        XCTAssertEqual(Set(sent.dropFirst().map(\.id)), [finished.id.uuidString, tied.id.uuidString, later.id.uuidString])
        XCTAssertEqual(sent.first { $0.id == finished.id.uuidString }?.duringHR, 72)
        XCTAssertEqual(ActivityUploadWatermark.value, later.endedAt)
    }

    func testUploadInFlightDoesNotSkipAnActivityEditedToAnEarlierEnd() async throws {
        let defaults = UserDefaults.standard
        let keys = [ActivityUploadWatermark.key, "activities.uploadWatermarkRevision"]
        let old = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, old) {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        } }

        let store = try container()
        let writer = store.mainContext
        let start = Date(timeIntervalSince1970: 10_000)
        ActivityUploadWatermark.advance(to: start)
        let ready = ActivityLog(activityType: "Meditation", startedAt: start,
                                endedAt: start.addingTimeInterval(90), isManual: true)
        let edited = ActivityLog(activityType: "Meditation", startedAt: start,
                                 endedAt: start.addingTimeInterval(100), isManual: true)
        edited.initialWindowsPending = true
        writer.insert(ready)
        writer.insert(edited)
        try writer.save()

        let entered = expectation(description: "Upload is suspended after selecting its rows")
        var resumeUpload: CheckedContinuation<Void, Never>?
        var sent: [String] = []
        let uploader = ActivityUploader { payload in
            sent.append(payload.id)
            if sent.count == 1 {
                await withCheckedContinuation {
                    resumeUpload = $0
                    entered.fulfill()
                }
            }
        }
        let first = Task { await uploader.flushPending(context: writer) }
        await fulfillment(of: [entered], timeout: 5)
        defer { resumeUpload?.resume() }

        let earlierEnd = start.addingTimeInterval(20)
        ActivityUploadWatermark.rewind(before: earlierEnd)
        edited.endedAt = earlierEnd
        try writer.save()
        resumeUpload?.resume()
        resumeUpload = nil
        await first.value

        XCTAssertEqual(sent, [ready.id.uuidString])
        XCTAssertLessThan(ActivityUploadWatermark.value, earlierEnd)

        edited.initialWindowsPending = false
        try writer.save()
        await uploader.flushPending(context: writer)
        XCTAssertTrue(sent.contains(edited.id.uuidString), "The edited activity remains eligible for upload after repair")
        XCTAssertEqual(ActivityUploadWatermark.value, ready.endedAt)
    }

    func testFinishSavesEndBeforeDerivingActivityWindows() async throws {
        let store = try container()
        let writer = store.mainContext
        let start = Date.now.addingTimeInterval(-300)
        let row = ActivityLog(activityType: "Meditation", startedAt: start, isManual: false)
        writer.insert(row)
        writer.insert(HRVSample(anchorTestTimestamp: start.addingTimeInterval(60),
                                meanBPM: 72, rmssd: 30, sdnn: 40))
        try writer.save()

        let maintenance = ActivityWindowMaintenance(container: store) { _ in
            XCTFail("Finishing one activity uses the targeted preparation")
        }
        let completion = ActivityLogging.end(row, context: writer, client: nil, maintenance: maintenance)
        let saved = try XCTUnwrap(try ModelContext(store).fetch(FetchDescriptor<ActivityLog>()).first)
        XCTAssertNotNil(saved.endedAt)
        XCTAssertFalse(row.isActive)
        XCTAssertNil(saved.duringHR, "Finish must save the end before reading and deriving the window")
        XCTAssertEqual(saved.initialWindowsPending, true)

        await completion?.value
        let prepared = try XCTUnwrap(try ModelContext(store).fetch(FetchDescriptor<ActivityLog>()).first)
        XCTAssertEqual(row.duringHR, 72, "The open view receives the prepared values")
        XCTAssertEqual(prepared.duringHR, 72, "The recovered values survive a new context")
        XCTAssertEqual(prepared.endedAt, saved.endedAt)
        XCTAssertEqual(prepared.initialWindowsPending, false)
    }

    func testFinishReadFailureRetriesWithoutClearingTheDurableMarker() async throws {
        let store = try container()
        let writer = store.mainContext
        let start = Date.now.addingTimeInterval(-300)
        let row = ActivityLog(activityType: "Meditation", startedAt: start, isManual: false)
        writer.insert(row)
        writer.insert(HRVSample(anchorTestTimestamp: start.addingTimeInterval(60),
                                meanBPM: 73, rmssd: 30, sdnn: 40))
        try writer.save()

        let reads = Gate()
        let maintenance = ActivityWindowMaintenance(container: store, readFinished: { container, targets, now, cache in
            if reads.next() == 1 { throw CocoaError(.fileReadCorruptFile) }
            return try ActivityRecoveryRefresh.read(container: container, targets: targets,
                                                   now: now, references: cache)
        })
        let completion = try XCTUnwrap(ActivityLogging.end(row, context: writer, client: nil, maintenance: maintenance))
        await completion.value
        let pending = try XCTUnwrap(try ModelContext(store).fetch(FetchDescriptor<ActivityLog>()).first)
        XCTAssertEqual(reads.count, 1)
        XCTAssertEqual(pending.initialWindowsPending, true)
        XCTAssertNil(pending.duringHR)

        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while row.initialWindowsPending == true, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let prepared = try XCTUnwrap(try ModelContext(store).fetch(FetchDescriptor<ActivityLog>()).first)
        XCTAssertEqual(reads.count, 2)
        XCTAssertEqual(prepared.initialWindowsPending, false)
        XCTAssertEqual(prepared.duringHR, 73)
    }

    func testCancelledMigrationRollsBackTheUncommittedSlice() async throws {
        let defaults = UserDefaults.standard
        let versionKey = "activityBackfillVersion", cursorKey = "activityBackfillCursor"
        let keys = [versionKey, cursorKey]
        let old = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, old) {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        } }

        defaults.set(0, forKey: versionKey)
        let original = Date(timeIntervalSince1970: 500)
        let committedStart = Date(timeIntervalSince1970: 1000)
        defaults.set(committedStart, forKey: cursorKey)
        let store = try container()
        let writer = store.mainContext
        for offset in 0..<3 {
            let start = committedStart.addingTimeInterval(Double(offset) * 3600)
            let row = ActivityLog(activityType: "Meditation", startedAt: start,
                                  endedAt: start.addingTimeInterval(600))
            row.settledAt = original
            writer.insert(row)
        }
        try writer.save()

        let worker = Task.detached {
            let context = ModelContext(store)
            context.autosaveEnabled = false
            let rows = try context.fetch(FetchDescriptor<ActivityLog>(sortBy: [SortDescriptor(\.startedAt)]))
            // The first pending activity has already started calculating when
            // foreground work is cancelled, before the slice can commit.
            withObservationTracking { _ = rows[1].settledAt } onChange: {
                withUnsafeCurrentTask { $0?.cancel() }
            }
            ActivityLog.migrate(context: context)
            XCTAssertTrue(Task.isCancelled)
            XCTAssertFalse(context.hasChanges)
        }
        try await worker.value

        let partial = try ModelContext(store).fetch(FetchDescriptor<ActivityLog>())
        XCTAssertTrue(partial.allSatisfy { $0.settledAt == original })
        XCTAssertEqual(defaults.object(forKey: cursorKey) as? Date, committedStart)
        XCTAssertEqual(defaults.integer(forKey: versionKey), 0)

        ActivityLog.migrate(context: ModelContext(store))
        let complete = try ModelContext(store).fetch(FetchDescriptor<ActivityLog>(
            sortBy: [SortDescriptor(\.startedAt)]))
        XCTAssertEqual(complete[0].settledAt, original)
        XCTAssertTrue(complete.dropFirst().allSatisfy { $0.settledAt != original })
        XCTAssertEqual(defaults.integer(forKey: versionKey), ActivityLog.currentBackfillVersion)
    }

    func testEditWaitsForOldWindowWriterThenKeepsEditedIntervalAndMetrics() async throws {
        let store = try container()
        let writer = ModelContext(store)
        let start = Date(timeIntervalSince1970: 1000)
        let row = ActivityLog(activityType: "Exercise", startedAt: start, endedAt: start.addingTimeInterval(600))
        writer.insert(row); try writer.save()
        let id = row.id, gate = Gate()
        let worker = ActivityWindowMaintenance(container: store) { container in
            let ctx = ModelContext(container)
            let entry = try XCTUnwrap(try ctx.fetch(FetchDescriptor<ActivityLog>()).first { $0.id == id })
            let oldStart = entry.startedAt
            gate.entered.signal()
            _ = gate.release.wait(timeout: .now() + 3)
            entry.duringHR = oldStart == start ? 60 : 90
            entry.settledAt = Date()
            try ctx.save()
        }
        let pending = worker.request()
        let entered = await Task.detached { gate.entered.wait(timeout: .now() + 3) == .success }.value
        XCTAssertTrue(entered)
        var edited = false
        let editing = Task {
            await worker.performEdit {
                row.startedAt = start.addingTimeInterval(3600)
                row.endedAt = start.addingTimeInterval(4200)
                row.duringHR = 90
                try! writer.save()
                edited = true
            }
        }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(edited, "A stale writer must finish before an edit changes its input window")
        gate.release.signal()
        await editing.value; await pending.value
        let saved = try XCTUnwrap(try ModelContext(store).fetch(FetchDescriptor<ActivityLog>()).first)
        XCTAssertEqual(saved.startedAt, start.addingTimeInterval(3600))
        XCTAssertEqual(saved.endedAt, start.addingTimeInterval(4200))
        XCTAssertEqual(saved.duringHR, 90)
    }

}
