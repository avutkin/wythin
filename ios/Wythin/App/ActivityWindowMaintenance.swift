import Foundation
import SwiftData
import Observation

/// Launch and foreground events only enqueue work. A detached worker owns its
/// SwiftData context; migration and ongoing repair never overlap each other.
@MainActor @Observable
final class ActivityWindowMaintenance {
    private(set) var revision: UInt64 = 0
    typealias Work = @Sendable (ModelContainer) throws -> Void
    private let container: ModelContainer
    private let projector: HealthActivityProjector
    private let work: Work
    private let readFinished: ActivityRecoveryRefresh.Reader
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var pending = false
    @ObservationIgnored private var foreground = true
    @ObservationIgnored private var editsWaiting = 0
    @ObservationIgnored private var projectionRevision: UInt64 = 0
    @ObservationIgnored private var healthEntries: [HealthEntry]?
    @ObservationIgnored private var healthWindowsToRefresh = Set<UUID>()
    @ObservationIgnored private var refreshAllHealthWindows = false
    @ObservationIgnored private var backgroundSamples: ClosedRange<Date>?
    @ObservationIgnored private var sampleRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var finishPending = false
    @ObservationIgnored private var finishedActivities: [UUID: FinishedActivity] = [:]
    @ObservationIgnored private var finishRetry: Task<Void, Never>?
    @ObservationIgnored private var finishRetryAttempt = 0

    private struct FinishedActivity {
        let target: ActivityRecoveryRefresh.Target
        let row: ActivityLog
        let context: ModelContext
        let client: InsightAPIClient?
    }

    init(container: ModelContainer,
         readFinished: @escaping ActivityRecoveryRefresh.Reader = {
             try ActivityRecoveryRefresh.read(container: $0, targets: $1, now: $2, references: $3)
         }, work: @escaping Work = { container in
        let context = ModelContext(container)
        context.autosaveEnabled = false
        ActivityLog.migrate(context: context)
        try Task.checkCancellation()
        ActivityLog.backfillMissingWindows(context: context)
    }) {
        self.container = container
        self.projector = HealthActivityProjector(modelContainer: container)
        self.work = work
        self.readFinished = readFinished
    }

    /// Background recording only accumulates invalidations. Admission and
    /// window repair resume when the app can present their results.
    func setForeground(_ enabled: Bool) {
        guard foreground != enabled else { return }
        foreground = enabled
        if enabled {
            if !finishedActivities.isEmpty { finishPending = true }
            startIfNeeded()
        } else {
            finishRetry?.cancel()
            finishRetry = nil
            projector.cancelPendingProjects()
            if let sampleRefreshTask {
                pending = true
                sampleRefreshTask.cancel()
                self.sampleRefreshTask = nil
            }
            if let task {
                pending = true
                task.cancel()
            }
        }
    }

    /// A user edit must follow the worker that read the old interval. Awaiting
    /// it keeps the UI responsive; pause follow-up passes until edits finish.
    func performEdit(_ edit: @MainActor () async -> Void) async {
        editsWaiting += 1
        if let task { await task.value }
        await edit()
        editsWaiting -= 1
        startIfNeeded()
    }

    /// Imported interval changes must not race a worker using their old dates.
    /// Projection saves metadata first; the shared worker then derives Polar values.
    func projectHealthActivities(_ entries: [HealthEntry]) async throws {
        projectionRevision &+= 1
        healthEntries = entries
        let revision = projectionRevision
        editsWaiting += 1
        defer {
            editsWaiting -= 1
            startIfNeeded()
        }
        if let task { await task.value }
        // Awaiters of the same task need not resume in request order. Only
        // the newest waiting snapshot may enqueue after the worker finishes.
        guard revision == projectionRevision else { return }
        guard foreground else { pending = true; return }
        if refreshAllHealthWindows || backgroundSamples != nil { pending = true }
        do {
            if try await projector.project(entries) { pending = true }
        } catch is CancellationError {
            pending = true
            throw CancellationError()
        }
    }

    /// Only durable Wythin samples trigger this. Batch frequent ticks, but keep
    /// their affected workouts so the final tick is not lost when recording stops.
    func recordedSamplesDidChange(at timestamp: Date) {
        guard foreground else {
            let lower = min(backgroundSamples?.lowerBound ?? timestamp, timestamp)
            let upper = max(backgroundSamples?.upperBound ?? timestamp, timestamp)
            backgroundSamples = lower...upper
            pending = true
            return
        }
        let affected = affectedWorkouts(in: healthEntries ?? [], by: timestamp...timestamp)
        guard !affected.isEmpty else { return }
        healthWindowsToRefresh.formUnion(affected)
        guard sampleRefreshTask == nil else { return }
        sampleRefreshTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            guard let self else { return }
            self.sampleRefreshTask = nil
            self.request()
        }
    }

    private func affectedWorkouts(in entries: [HealthEntry], by samples: ClosedRange<Date>) -> [UUID] {
        entries.compactMap {
            guard !$0.deleted,
                  samples.upperBound >= $0.workout.startedAt.addingTimeInterval(-300),
                  samples.lowerBound <= $0.workout.endedAt.addingTimeInterval(ActivityLog.recoveryScoringWindowSeconds)
            else { return nil }
            return $0.workout.id
        }
    }

    @discardableResult
    func activityDidFinish(_ row: ActivityLog, context: ModelContext,
                           client: InsightAPIClient?) -> Task<Void, Never> {
        let target = ActivityRecoveryRefresh.Target(row)
        finishedActivities[row.id] = FinishedActivity(target: target, row: row,
                                                       context: context, client: client)
        finishPending = true
        return startIfNeeded()
    }

    private func prepareFinishedActivities() async {
        let targets = finishedActivities.values.map(\.target)
        guard !targets.isEmpty else { return }
        defer { scheduleFinishRetryIfNeeded() }
        let container = self.container
        let read = self.readFinished
        let worker = Task.detached(priority: .userInitiated) {
            try read(container, targets, .now, [:])
        }
        let result = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
        guard !Task.isCancelled else { return }
        guard case .success(let snapshot) = result else {
            if case .failure(let error) = result {
                BLEDiag.log("ACTIVITY finish preparation failed code=\((error as NSError).code)")
            }
            return
        }
        var saved = false
        for target in targets {
            guard let finish = finishedActivities[target.id], finish.target == target else { continue }
            guard finish.row.modelContext != nil, !finish.row.isDeleted,
                  ActivityRecoveryRefresh.Target(finish.row) == target else {
                finishedActivities.removeValue(forKey: target.id)
                continue
            }
            guard let values = snapshot.windows[target.id] else { continue }
            values.apply(to: finish.row)
            finish.row.initialWindowsPending = false
            do { try finish.context.save() }
            catch {
                finish.row.initialWindowsPending = true
                BLEDiag.log("ACTIVITY finish values save failed code=\((error as NSError).code)")
                continue
            }
            finishedActivities.removeValue(forKey: target.id)
            saved = true
            if let client = finish.client {
                Task {
                    guard self.foreground, !finish.row.isDeleted,
                          ActivityRecoveryRefresh.Target(finish.row) == target else { return }
                    await InsightGenerator(client: client).generate(for: finish.row, context: finish.context)
                }
            }
        }
        if saved { revision &+= 1 }
    }

    private func scheduleFinishRetryIfNeeded() {
        guard !finishedActivities.isEmpty else {
            finishRetry?.cancel()
            finishRetry = nil
            finishRetryAttempt = 0
            return
        }
        guard foreground, finishRetry == nil, !Task.isCancelled else { return }
        let delay = min(2 << finishRetryAttempt, 60)
        finishRetryAttempt = min(finishRetryAttempt + 1, 5)
        finishRetry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self else { return }
            self.finishRetry = nil
            self.finishPending = true
            self.startIfNeeded()
        }
    }

    @discardableResult
    func request(refreshHealthWindows: Bool = false) -> Task<Void, Never> {
        if refreshHealthWindows {
            refreshAllHealthWindows = true
        }
        sampleRefreshTask?.cancel(); sampleRefreshTask = nil
        pending = true
        return startIfNeeded()
    }

    @discardableResult
    private func startIfNeeded() -> Task<Void, Never> {
        if let task { return task }
        guard foreground, editsWaiting == 0, pending || finishPending else { return Task {} }
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.task = nil
                if self.pending || self.finishPending { self.startIfNeeded() }
            }
            while (self.pending || self.finishPending) && self.foreground &&
                    !Task.isCancelled && self.editsWaiting == 0 {
                let repairRequested = self.pending
                let finishRequested = self.finishPending
                self.pending = false
                self.finishPending = false
                if finishRequested || self.finishRetry == nil {
                    await self.prepareFinishedActivities()
                }
                guard !Task.isCancelled else { return }
                guard repairRequested else { continue }
                var refreshing = self.healthWindowsToRefresh
                // A workout can arrive before its recording (including cloud
                // restore). Reconcile from the saved snapshot without HealthKit
                // access or resetting its incremental import anchors.
                if let entries = self.healthEntries {
                    if let backgroundSamples = self.backgroundSamples {
                        refreshing.formUnion(self.affectedWorkouts(in: entries, by: backgroundSamples))
                        self.backgroundSamples = nil
                    }
                    if self.refreshAllHealthWindows {
                        refreshing.formUnion(entries.map { $0.workout.id })
                        self.refreshAllHealthWindows = false
                    }
                    self.healthWindowsToRefresh.removeAll()
                    do { try await self.projector.project(entries, refreshingWindows: refreshing) }
                    catch {
                        self.healthWindowsToRefresh.formUnion(refreshing)
                        if error is CancellationError { return }
                        BLEDiag.log("ACTIVITY Health projection failed; retry on next request")
                        continue
                    }
                }
                guard !Task.isCancelled else { return }
                let container = self.container, work = self.work
                let repair = Task.detached(priority: .utility) {
                    Result {
                        try Task.checkCancellation()
                        try autoreleasepool { try work(container) }
                    }
                }
                let result = await withTaskCancellationHandler { await repair.value } onCancel: { repair.cancel() }
                guard !Task.isCancelled else { return }
                if case .failure(let error) = result {
                    BLEDiag.log("ACTIVITY maintenance failed code=\((error as NSError).code); retry on next request")
                } else {
                    // Completion, not settlement: recovery can still be filling.
                    self.revision &+= 1
                }
            }
        }
        self.task = task
        return task
    }
}
