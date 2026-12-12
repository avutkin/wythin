import XCTest
@testable import Wythin

private actor HealthReadGate {
    private var opened = false
    private var entered = false
    private var waiting: CheckedContinuation<Void, Never>?
    private var entering: CheckedContinuation<Void, Never>?
    func wait() async {
        entered = true; entering?.resume(); entering = nil
        if !opened { await withCheckedContinuation { waiting = $0 } }
    }
    func waitUntilEntered() async {
        if !entered { await withCheckedContinuation { entering = $0 } }
    }
    func release() { opened = true; waiting?.resume(); waiting = nil }
}

private final class HealthFakeSource: HealthSource, @unchecked Sendable {
    let available = true
    private let lock = NSLock()
    private var reads = 0
    private var authorizations = 0
    let pages: [[HealthWorkout]]
    var contextGate: HealthReadGate?
    var workoutDelay: Duration?
    private var metrics: [HealthMetric] = []
    var readMetrics: [HealthMetric] { lock.withLock { metrics } }
    let gate: HealthReadGate?
    init(pages: [[HealthWorkout]], gate: HealthReadGate? = nil) { self.pages = pages; self.gate = gate }
    var readCount: Int { lock.withLock { reads } }
    var authorizationCount: Int { lock.withLock { authorizations } }
    func requestAuthorization() async throws { lock.withLock { authorizations += 1 } }
    func workoutPage(anchor: Data?) async throws -> HealthWorkoutPage {
        let index = lock.withLock { let n = reads; reads += 1; return n }
        if let workoutDelay { try await Task.sleep(for: workoutDelay) }
        if let gate { await gate.wait() }
        return HealthWorkoutPage(workouts: index < pages.count ? pages[index] : [], deletedIDs: [], nextAnchor: Data([UInt8(index)]), hasMore: false)
    }
    func samplePage(metric: HealthMetric, anchor: Data?) async throws -> HealthSamplePage {
        lock.withLock { metrics.append(metric) }
        return HealthSamplePage(samples: [], deletedIDs: [], nextAnchor: Data([1]), hasMore: false)
    }
    func samples(metric: HealthMetric, start: Date, end: Date) async throws -> [HealthSample] {
        if let contextGate { await contextGate.wait() }
        return []
    }
    func startObserving(onChange: @escaping @Sendable () async -> Void) {}
    func stopObserving() {}
}

final class HealthSyncTests: XCTestCase {
    private func workout() -> HealthWorkout {
        HealthWorkout(id: UUID(), activityCode: 37, activityName: "Running", startedAt: Date(timeIntervalSince1970: 10000), endedAt: Date(timeIntervalSince1970: 10600), activeDurationSeconds: 600, source: HealthSourceInfo(bundleIdentifier: "test", name: "Watch"))
    }
    @MainActor func testAuthorizationIsExplicitAndDisconnectStopsReads() async throws {
        let old = UserDefaults.standard.object(forKey: "health.integrationEnabled")
        defer { UserDefaults.standard.set(old, forKey: "health.integrationEnabled") }
        let repo = try HealthRepository(inMemory: true), source = HealthFakeSource(pages: [[workout()]])
        let service = HealthSyncCoordinator(source: source, repository: repo)
        await service.synchronize()
        XCTAssertEqual(source.authorizationCount, 0); XCTAssertEqual(source.readCount, 0)
        service.isInForeground = true
        await service.connect()
        XCTAssertEqual(source.authorizationCount, 1); XCTAssertEqual(service.entries.count, 1)
        XCTAssertFalse(service.cloudEnabled)
        await service.disconnect(); let reads = source.readCount
        await service.synchronize()
        XCTAssertEqual(source.readCount, reads)
    }
    @MainActor func testOverlappingObserverWaitsForAnotherDeltaPass() async throws {
        let repo = try HealthRepository(inMemory: true), gate = HealthReadGate()
        try await repo.setEnabled(true)
        let source = HealthFakeSource(pages: [[workout()], [workout()]], gate: gate)
        let service = HealthSyncCoordinator(source: source, repository: repo)
        service.isInForeground = true
        let first = Task { await service.synchronize(importOnly: true) }
        await gate.waitUntilEntered()
        let second = Task { await service.synchronize(importOnly: true) }
        await Task.yield()
        await gate.release()
        await first.value; await second.value
        XCTAssertGreaterThanOrEqual(source.readCount, 2)
        let entries = try await repo.entries()
        XCTAssertEqual(entries.filter { !$0.deleted }.count, 2)
    }
    @MainActor func testBackgroundDeltaLeavesHistoricalAnalysisAndPresentationForForeground() async throws {
        let repo = try HealthRepository(inMemory: true), w = workout()
        try await repo.setEnabled(true)
        let source = HealthFakeSource(pages: [[w]])
        let service = HealthSyncCoordinator(source: source, repository: repo)
        await service.synchronize(importOnly: true)
        let savedValue = try await repo.entry(w.id)
        let saved = try XCTUnwrap(savedValue)
        let state = try await repo.state()
        XCTAssertEqual(state.anchors["workouts"], Data([0]), "A bounded source delta must land durably")
        XCTAssertTrue(saved.needsAnalysis, "Background recording must not compete with historical analysis")
        XCTAssertEqual(saved.contextPending, HealthMetric.allCases)
        XCTAssertNil(saved.analysis)
        XCTAssertTrue(service.entries.isEmpty, "A background wake does not need to rebuild every presentation row")
        service.isInForeground = true
        await service.synchronize()
        let completedValue = try await repo.entry(w.id)
        let completed = try XCTUnwrap(completedValue)
        XCTAssertFalse(completed.needsAnalysis)
        XCTAssertTrue(completed.contextPending.isEmpty)
        XCTAssertEqual(service.entries.map(\.workout.id), [w.id])
    }

    @MainActor func testBackgroundBurstDefersAnotherDeltaWithoutLosingItsForegroundImport() async throws {
        let repo = try HealthRepository(inMemory: true), first = workout(), second = workout()
        try await repo.setEnabled(true)
        let source = HealthFakeSource(pages: [[first], [second]])
        let service = HealthSyncCoordinator(source: source, repository: repo)
        await service.synchronize(importOnly: true)
        await service.synchronize(importOnly: true)
        let deferred = try await repo.entry(second.id)
        XCTAssertNil(deferred, "Burst observer callbacks must not keep background CPU continuously busy")
        service.isInForeground = true
        await service.synchronize()
        let imported = try await repo.entries()
        XCTAssertEqual(Set(imported.map(\.workout.id)), Set([first.id, second.id]))
    }

    @MainActor func testLeavingForegroundCancelsUncommittedHealthPage() async throws {
        let repo = try HealthRepository(inMemory: true), w = workout(), gate = HealthReadGate()
        try await repo.setEnabled(true)
        let source = HealthFakeSource(pages: [[w], [w]], gate: gate)
        let service = HealthSyncCoordinator(source: source, repository: repo)
        service.isInForeground = true
        let sync = Task { await service.synchronize() }
        await gate.waitUntilEntered()
        service.isInForeground = false
        await gate.release()
        await sync.value
        let state = try await repo.state(), entry = try await repo.entry(w.id)
        XCTAssertNil(state.anchors["workouts"], "Canceled work must not acknowledge an unfinished page")
        XCTAssertNil(entry)
        service.isInForeground = true
        await service.synchronize()
        // Rotation services the other types first, then retries this page.
        try await Task.sleep(for: .seconds(2))
        service.isInForeground = false
        let retried = try await repo.entry(w.id)
        XCTAssertNotNil(retried, "The source page remains available after cancellation")
    }

    @MainActor func testBackgroundDeadlineCancelsAnOutstandingSourceQuery() async throws {
        let repo = try HealthRepository(inMemory: true), source = HealthFakeSource(pages: [[workout()]])
        source.workoutDelay = .seconds(1)
        try await repo.setEnabled(true)
        let service = HealthSyncCoordinator(source: source, repository: repo, backgroundBudget: .milliseconds(50))
        let start = ContinuousClock.now
        await service.synchronize(importOnly: true)
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(500))
        let state = try await repo.state()
        XCTAssertNil(state.anchors["workouts"])
    }

    @MainActor func testSlowAtomicPageCompletesAndPersistedRotationPreventsStarvation() async throws {
        let repo = try HealthRepository(inMemory: true), w = workout()
        try await repo.setEnabled(true)
        let source = HealthFakeSource(pages: [[w]])
        source.workoutDelay = .milliseconds(150)
        let first = HealthSyncCoordinator(source: source, repository: repo, foregroundBudget: .milliseconds(50))
        first.isInForeground = true
        await first.synchronize(importOnly: true)
        first.isInForeground = false
        let saved = try await repo.entry(w.id)
        XCTAssertNotNil(saved, "One indivisible foreground page may finish past the scheduling budget")
        XCTAssertTrue(source.readMetrics.isEmpty, "Do not start further units after the budget")
        let restarted = HealthSyncCoordinator(source: source, repository: repo, foregroundBudget: .milliseconds(50))
        restarted.isInForeground = true
        await restarted.synchronize(importOnly: true)
        restarted.isInForeground = false
        XCTAssertEqual(Set(source.readMetrics), Set(HealthMetric.allCases), "The next launch resumes with later metrics, not the slow first type")
        XCTAssertEqual(source.readCount, 1)
    }

    @MainActor func testDisconnectDuringContextReadKeepsItsDurableRetryMarker() async throws {
        let repo = try HealthRepository(inMemory: true), w = workout(), gate = HealthReadGate()
        try await repo.setEnabled(true)
        let source = HealthFakeSource(pages: [[w]])
        source.contextGate = gate
        let service = HealthSyncCoordinator(source: source, repository: repo)
        service.isInForeground = true
        let sync = Task { await service.synchronize(importOnly: true) }
        await gate.waitUntilEntered()
        try await repo.setEnabled(false)
        await gate.release()
        await sync.value
        service.isInForeground = false
        let entry = try await repo.entry(w.id)
        XCTAssertEqual(entry?.contextPending, HealthMetric.allCases, "A skipped page must not retire its context job")
    }

    @MainActor func testMultipleExpiredRecoveryAnalysesContinueUntilFinal() async throws {
        let repo = try HealthRepository(inMemory: true)
        var first = workout(), second = workout()
        first.endedAt = Date.now.addingTimeInterval(-700)
        first.startedAt = first.endedAt.addingTimeInterval(-600)
        second.endedAt = first.endedAt; second.startedAt = first.startedAt
        try await repo.setEnabled(true)
        try await repo.applyWorkouts(.init(workouts: [first, second], deletedIDs: [], nextAnchor: nil, hasMore: false))
        try await repo.refreshAnalyses(now: first.endedAt.addingTimeInterval(1))
        let initial = try await repo.entries()
        XCTAssertTrue(initial.allSatisfy { $0.analysis?.status == "pending" && !$0.needsAnalysis })
        let service = HealthSyncCoordinator(source: HealthFakeSource(pages: []), repository: repo)
        service.isInForeground = true
        await service.synchronize(importOnly: true)
        try await Task.sleep(for: .seconds(2))
        service.isInForeground = false
        let final = try await repo.entries()
        XCTAssertTrue(final.allSatisfy { $0.analysis?.status != "pending" }, "All expired tails need a follow-up, including needsAnalysis=false")
    }

}
