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
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var pending = false
    @ObservationIgnored private var editsWaiting = 0
    @ObservationIgnored private var projectionRevision: UInt64 = 0
    @ObservationIgnored private var healthEntries: [HealthEntry]?
    @ObservationIgnored private var healthWindowsToRefresh = Set<UUID>()
    @ObservationIgnored private var refreshAllHealthWindows = false
    @ObservationIgnored private var sampleRefreshTask: Task<Void, Never>?

    init(container: ModelContainer, work: @escaping Work = { container in
        let context = ModelContext(container)
        context.autosaveEnabled = false
        ActivityLog.migrate(context: context)
        ActivityLog.backfillMissingWindows(context: context)
    }) {
        self.container = container
        self.projector = HealthActivityProjector(modelContainer: container)
        self.work = work
    }

    /// A user edit must follow the worker that read the old interval. Awaiting
    /// it keeps the UI responsive; pause follow-up passes until edits finish.
    func performEdit(_ edit: @MainActor () async -> Void) async {
        editsWaiting += 1
        if let task { await task.value }
        await edit()
        editsWaiting -= 1
        if editsWaiting == 0 && pending { request() }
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
            if editsWaiting == 0 && pending { request() }
        }
        if let task { await task.value }
        // Awaiters of the same task need not resume in request order. Only
        // the newest waiting snapshot may enqueue after the worker finishes.
        guard revision == projectionRevision else { return }
        if refreshAllHealthWindows { pending = true }
        if try await projector.project(entries) { pending = true }
    }

    /// Only durable Wythin samples trigger this. Batch frequent ticks, but keep
    /// their affected workouts so the final tick is not lost when recording stops.
    func recordedSamplesDidChange(at timestamp: Date) {
        let affected = (healthEntries ?? []).filter {
            !$0.deleted && timestamp >= $0.workout.startedAt.addingTimeInterval(-300) &&
            timestamp <= $0.workout.endedAt.addingTimeInterval(ActivityLog.recoveryScoringWindowSeconds)
        }.map { $0.workout.id }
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

    @discardableResult
    func request(refreshHealthWindows: Bool = false) -> Task<Void, Never> {
        if refreshHealthWindows {
            refreshAllHealthWindows = true
        }
        sampleRefreshTask?.cancel(); sampleRefreshTask = nil
        pending = true
        if let task { return task }
        guard editsWaiting == 0 else { return Task {} }
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.task = nil }
            while self.pending && self.editsWaiting == 0 {
                self.pending = false
                var refreshing = self.healthWindowsToRefresh
                // A workout can arrive before its recording (including cloud
                // restore). Reconcile from the saved snapshot without HealthKit
                // access or resetting its incremental import anchors.
                if let entries = self.healthEntries {
                    if self.refreshAllHealthWindows {
                        refreshing.formUnion(entries.map { $0.workout.id })
                        self.refreshAllHealthWindows = false
                    }
                    self.healthWindowsToRefresh.removeAll()
                    do { try await self.projector.project(entries, refreshingWindows: refreshing) }
                    catch {
                        self.healthWindowsToRefresh.formUnion(refreshing)
                        BLEDiag.log("ACTIVITY Health projection failed; retry on next request")
                        continue
                    }
                }
                let container = self.container, work = self.work
                let result = await Task.detached(priority: .utility) {
                    Result { try autoreleasepool { try work(container) } }
                }.value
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
