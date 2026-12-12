import XCTest
import SwiftData
@testable import Wythin

@MainActor
final class ActivityDetailLoaderTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 2_000_000)

    private func container() throws -> ModelContainer {
        let schema = Schema([ActivityLog.self, HRVSample.self, HRVSession.self, DailyAnchor.self])
        return try ModelContainer(for: schema, configurations: [
            ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        ])
    }

    private func request(endedAt: Date?, isExercise: Bool) -> ActivityDetailRequest {
        ActivityDetailRequest(id: UUID(), activityType: isExercise ? "Exercise" : "Meditation",
                              startedAt: start, endedAt: endedAt, isActive: endedAt == nil,
                              isExercise: isExercise)
    }

    private func insert(_ context: ModelContext, at date: Date, bpm: Float,
                        sdnn: Float = 40) {
        context.insert(HRVSample(anchorTestTimestamp: date, meanBPM: bpm,
                                 rmssd: 30, sdnn: sdnn, dc: 12))
    }

    func testLiveDetailIncludesTheWholeSessionAndHasNoRecoveryBeforeItEnds() async throws {
        let store = try container()
        let context = store.mainContext
        insert(context, at: start.addingTimeInterval(-301), bpm: 50)
        insert(context, at: start.addingTimeInterval(-30), bpm: 60)
        insert(context, at: start.addingTimeInterval(120), bpm: 70)
        insert(context, at: start.addingTimeInterval(900), bpm: 90)
        insert(context, at: start.addingTimeInterval(1050), bpm: 150, sdnn: 1)
        insert(context, at: start.addingTimeInterval(1200), bpm: 110)
        try context.save()

        let loader = ActivityDetailLoader()
        let request = request(endedAt: nil, isExercise: false)
        let now = start.addingTimeInterval(1100)
        await loader.reload(container: store, request: request, now: now)
        let data = try XCTUnwrap(loader.data(for: request))
        let pulse = try XCTUnwrap(data.metrics.first { $0.id == "Pulse" })
        XCTAssertEqual(data.windowEnd, now)
        XCTAssertEqual(data.lastChartSampleAt, start.addingTimeInterval(900))
        XCTAssertEqual(pulse.stats.baseline, 60)
        XCTAssertEqual(pulse.stats.duringMean, 80)
        XCTAssertEqual(pulse.series.map(\.segment), [0, 1, 2],
                       "The chart must show both gaps without discarding either endpoint")
        XCTAssertNil(pulse.stats.afterMean)
    }

    func testRecoveryTailStaysAvailableWithoutWideningRawMetricWindow() async throws {
        let store = try container()
        let context = store.mainContext
        let end = start.addingTimeInterval(1800)
        insert(context, at: start.addingTimeInterval(-60), bpm: 65)
        for offset in stride(from: 0, through: 12000, by: 2) {
            insert(context, at: end.addingTimeInterval(Double(offset)), bpm: offset <= 3600 ? 100 : 70)
        }
        try context.save()

        let loader = ActivityDetailLoader()
        let request = request(endedAt: end, isExercise: true)
        await loader.reload(container: store, request: request, now: end.addingTimeInterval(12000))
        let data = try XCTUnwrap(loader.data(for: request))
        let pulse = try XCTUnwrap(data.metrics.first { $0.id == "Pulse" })
        XCTAssertEqual(data.lastChartSampleAt, end.addingTimeInterval(3600))
        XCTAssertEqual(data.lastRecoverySampleAt, end.addingTimeInterval(12000))
        XCTAssertEqual(pulse.stats.afterMean, 100)
    }

    private final class Gate: @unchecked Sendable {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
    }

    func testSlowReadLeavesMainActorResponsiveAndEditedIntervalWins() async throws {
        let store = try container()
        let old = request(endedAt: nil, isExercise: false)
        let new = ActivityDetailRequest(id: old.id, activityType: old.activityType,
                                        startedAt: start.addingTimeInterval(120),
                                        endedAt: start.addingTimeInterval(600), isActive: false,
                                        isExercise: false)
        let gate = Gate()
        let loader = ActivityDetailLoader { container, query, now, reference in
            XCTAssertFalse(Thread.isMainThread, "Opening reads must execute off the UI thread")
            if query == old {
                gate.entered.signal()
                XCTAssertEqual(gate.release.wait(timeout: .now() + 2), .success,
                               "Main actor must keep running while the detail read is busy")
            }
            return try PreparedActivityDetail.read(container: container, request: query,
                                                   now: now, reference: reference)
        }

        let first = Task { await loader.reload(container: store, request: old, now: start.addingTimeInterval(900)) }
        let entered = await Task.detached { gate.entered.wait(timeout: .now() + 3) == .success }.value
        XCTAssertTrue(entered)
        let replacement = Task {
            await loader.reload(container: store, request: new, now: start.addingTimeInterval(900))
        }
        await Task.yield()
        gate.release.signal()
        await first.value
        await replacement.value

        XCTAssertNil(loader.data(for: old))
        XCTAssertEqual(loader.data(for: new)?.windowEnd, new.endedAt)
    }

    func testRecoveryKeepsListeningWhileAReadIsBusy() async throws {
        let store = try container()
        let context = store.mainContext
        let end = start.addingTimeInterval(300)
        let row = ActivityLog(activityType: "Meditation", startedAt: start,
                              endedAt: end, isManual: false)
        insert(context, at: start.addingTimeInterval(-10), bpm: 65)
        insert(context, at: start.addingTimeInterval(10), bpm: 75)
        insert(context, at: end.addingTimeInterval(15), bpm: 95)
        context.insert(row)
        try context.save()

        let gate = Gate()
        let firstAt = end.addingTimeInterval(16)
        let refresher = ActivityRecoveryRefresh { container, targets, now, cache in
            XCTAssertFalse(Thread.isMainThread)
            let result = try ActivityRecoveryRefresh.read(container: container, targets: targets,
                                                          now: now, references: cache)
            if now == firstAt {
                gate.entered.signal()
                XCTAssertEqual(gate.release.wait(timeout: .now() + 2), .success)
            }
            return result
        }
        let first = refresher.request(entries: [row], context: context, now: firstAt, historyRevision: 0)
        let entered = await Task.detached { gate.entered.wait(timeout: .now() + 3) == .success }.value
        XCTAssertTrue(entered)
        XCTAssertNil(row.afterHR)

        insert(context, at: end.addingTimeInterval(25), bpm: 75)
        try context.save()
        _ = refresher.request(entries: [row], context: context,
                              now: end.addingTimeInterval(26), historyRevision: 0)
        gate.release.signal()
        await first?.value
        XCTAssertEqual(row.beforeHR, 65)
        XCTAssertEqual(row.duringHR, 75)
        XCTAssertEqual(row.afterHR, 85)
    }
}
