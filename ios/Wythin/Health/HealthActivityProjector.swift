import Foundation
import SwiftData

/// Metadata projection owns a serial background queue and creates its context there.
/// Derived calculations stay in maintenance.
final class HealthActivityProjector: @unchecked Sendable {
    private let container: ModelContainer
    private let queue = DispatchQueue(label: "wythin.health.activity-projection", qos: .utility)
    private let savedSamples = SavedSamples()
    private var saveObserver: NSObjectProtocol?
    @MainActor private var pendingProjections: [UUID: ProjectionCancellation] = [:]
    // Accessed only on queue. A nil witness is a checked workout with no valid sample.
    private var admissions: [UUID: Admission] = [:]

    init(modelContainer: ModelContainer) {
        container = modelContainer
        saveObserver = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: nil) {
            [weak self] notification in
            guard let self, let context = notification.object as? ModelContext,
                  context.container === self.container else { return }
            self.savedSamples.record(notification)
        }
    }

    deinit {
        if let saveObserver { NotificationCenter.default.removeObserver(saveObserver) }
    }

    @MainActor func cancelPendingProjects() {
        pendingProjections.values.forEach { $0.cancel() }
    }

    // Enqueue synchronously on the caller's main actor to preserve snapshot
    // ordering. All persistence still runs on the explicit background queue.
    @MainActor @discardableResult
    func project(_ entries: [HealthEntry], refreshingWindows: Set<UUID> = []) async throws -> Bool {
        let id = UUID(), cancellation = ProjectionCancellation()
        pendingProjections[id] = cancellation
        defer { pendingProjections.removeValue(forKey: id) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    continuation.resume(with: Result {
                        try autoreleasepool {
                            try persist(entries, refreshingWindows: refreshingWindows, cancellation: cancellation)
                        }
                    })
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func persist(_ entries: [HealthEntry], refreshingWindows: Set<UUID>,
                         cancellation: ProjectionCancellation) throws -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        try cancellation.check()
        let context = ModelContext(container)
        context.autosaveEnabled = false
        var needsRepair = false
        let imported = try context.fetch(FetchDescriptor<ActivityLog>(predicate: #Predicate { $0.origin == "apple_health" }))
        let byExternal = Dictionary(imported.compactMap { row in row.externalWorkoutID.map { ($0, row) } }, uniquingKeysWith: { a, _ in a })
        // Complete admission before mutating so a read failure or interrupted
        // scan never removes an existing journal entry.
        let recorded = try recordedWorkoutIDs(in: entries, context: context, cancellation: cancellation)
        let eligible = entries.filter { !$0.deleted && recorded.contains($0.workout.id) }
        let present = Set(eligible.map { $0.workout.id.uuidString })
        try cancellation.check()
        for row in imported where !present.contains(row.externalWorkoutID ?? "") { context.delete(row) }
        for entry in eligible {
            let workout = entry.workout, key = entry.workout.id.uuidString
            let existing = byExternal[key]
            let row = existing ?? ActivityLog(activityType: ActivityType.exercise.rawValue, activitySubtype: workout.activityName,
                                              startedAt: workout.startedAt, endedAt: workout.endedAt, isManual: true, timezone: workout.timezone)
            if existing == nil { row.origin = "apple_health"; row.externalWorkoutID = key; context.insert(row) }
            let changedWindow = row.startedAt != workout.startedAt || row.endedAt != workout.endedAt
            if row.id != entry.activityId { row.id = entry.activityId }
            if row.startedAt != workout.startedAt { row.startedAt = workout.startedAt }
            if row.endedAt != workout.endedAt { row.endedAt = workout.endedAt }
            if row.timezone != workout.timezone { row.timezone = workout.timezone }
            let title = entry.title ?? workout.activityName
            if row.activitySubtype != title { row.activitySubtype = title }
            if row.notes != entry.notes { row.notes = entry.notes }
            // Keep user titles distinct from canonical, localizable activity names.
            if row.customName != entry.title { row.customName = entry.title }
            // Existing fields still describe real Polar data only. Health analysis is a separate projection.
            if existing == nil || changedWindow || refreshingWindows.contains(workout.id) {
                row.settledAt = nil
                // Nil stress also makes an old changed interval eligible beyond
                // the normal after-window retry horizon.
                row.duringStress = nil
                needsRepair = true
            }
        }
        try cancellation.check()
        if context.hasChanges { try context.save() }
        return needsRepair
    }

    private struct Admission {
        let interval: Range<Date>
        let witness: PersistentIdentifier?
    }

    private func recordedWorkoutIDs(in entries: [HealthEntry], context: ModelContext,
                                    cancellation: ProjectionCancellation) throws -> Set<UUID> {
        try reconcileSavedSamples(context: context)
        let candidates = entries.lazy.filter { !$0.deleted && $0.workout.endedAt > $0.workout.startedAt }.map(\.workout)
        let unmatched = candidates.filter { self.admissions[$0.id]?.interval != ($0.startedAt..<$0.endedAt) }
            .sorted { $0.startedAt < $1.startedAt }
        // Limit predicate size without doing an unindexed table scan per workout.
        // Each query returns only rows inside the actual workout intervals.
        for start in stride(from: 0, to: unmatched.count, by: 128) {
            try cancellation.check()
            let workouts = unmatched[start..<min(start + 128, unmatched.count)]
            let witnesses = try findWitnesses(for: workouts, context: context, cancellation: cancellation)
            for workout in workouts {
                admissions[workout.id] = Admission(interval: workout.startedAt..<workout.endedAt, witness: witnesses[workout.id])
            }
        }
        let currentIDs = Set(candidates.map(\.id))
        admissions = admissions.filter { currentIDs.contains($0.key) }
        return Set(admissions.compactMap { $0.value.witness == nil ? nil : $0.key })
    }

    private func reconcileSavedSamples(context: ModelContext) throws {
        guard let ids = savedSamples.take() else {
            admissions.removeAll()
            return
        }
        guard !ids.isEmpty, !admissions.isEmpty else { return }
        let sampleIDs = Array(ids)
        var query = FetchDescriptor<HRVSample>(predicate: #Predicate { sampleIDs.contains($0.persistentModelID) })
        query.propertiesToFetch = [\.timestamp, \.meanBPM]
        query.includePendingChanges = false
        let validSamples: [PersistentIdentifier: Date]
        do {
            validSamples = try Dictionary(uniqueKeysWithValues: context.fetch(query).compactMap { sample in
                guard let bpm = sample.meanBPM, (35...210).contains(bpm) else { return nil }
                return (sample.persistentModelID, sample.timestamp)
            })
        } catch {
            // If a changed-sample read fails, the next pass must make fresh
            // decisions. Keep the persisted journal intact on this pass.
            admissions.removeAll()
            throw error
        }
        admissions = admissions.filter { _, admission in
            if let witness = admission.witness {
                return !ids.contains(witness) || validSamples[witness].map(admission.interval.contains) == true
            }
            return !validSamples.values.contains(where: admission.interval.contains)
        }
    }

    private enum ScanComplete: Error { case finished }

    private func findWitnesses(for workouts: ArraySlice<HealthWorkout>, context: ModelContext,
                               cancellation: ProjectionCancellation) throws -> [UUID: PersistentIdentifier] {
        var intervals: [Range<Date>] = []
        for workout in workouts {
            if let last = intervals.last, workout.startedAt <= last.upperBound {
                intervals[intervals.count - 1] = last.lowerBound..<max(last.upperBound, workout.endedAt)
            } else {
                intervals.append(workout.startedAt..<workout.endedAt)
            }
        }
        let bounds = intervals[0].lowerBound..<intervals[intervals.count - 1].upperBound
        let predicate = Predicate<HRVSample> { sample in
            validPulse(in: Self.intervalUnion(intervals[...], for: sample), bounds: bounds, for: sample)
        }
        var query = FetchDescriptor(predicate: predicate, sortBy: [SortDescriptor(\.timestamp)])
        query.propertiesToFetch = [\.timestamp]
        query.includePendingChanges = false
        if let workout = workouts.first, workouts.count == 1 {
            query.fetchLimit = 1
            return try context.fetch(query).first.map { [workout.id: $0.persistentModelID] } ?? [:]
        }
        var next = workouts.startIndex
        var witnesses: [UUID: PersistentIdentifier] = [:]
        do {
            try context.enumerate(query, batchSize: 256) { sample in
                try cancellation.check()
                let date = sample.timestamp
                // If the first valid sample at/after the start falls outside the
                // workout, no later sample can qualify. This also handles overlaps.
                while next < workouts.endIndex && workouts[next].startedAt <= date {
                    let workout = workouts[next]
                    if date < workout.endedAt { witnesses[workout.id] = sample.persistentModelID }
                    next += 1
                }
                if next == workouts.endIndex { throw ScanComplete.finished }
            }
        } catch ScanComplete.finished { /* All workouts have an answer. */ }
        return witnesses
    }

    // Use standard Foundation predicate expressions so SQLite filters gaps
    // before SwiftData materializes any samples, including on iOS 17 stores.
    private static func intervalUnion(_ intervals: ArraySlice<Range<Date>>, for sample: PredicateExpressions.Variable<HRVSample>)
        -> any StandardPredicateExpression<Bool> {
        if intervals.count == 1, let interval = intervals.first {
            return intervalCondition(interval, for: sample)
        }
        let middle = intervals.index(intervals.startIndex, offsetBy: intervals.count / 2)
        return union(intervalUnion(intervals[..<middle], for: sample), intervalUnion(intervals[middle...], for: sample))
    }

    private static func union<L: StandardPredicateExpression<Bool>, R: StandardPredicateExpression<Bool>>(_ left: L, _ right: R)
        -> any StandardPredicateExpression<Bool> {
        PredicateExpressions.build_Disjunction(lhs: left, rhs: right)
    }

    private static func intervalCondition(_ interval: Range<Date>, for sample: PredicateExpressions.Variable<HRVSample>)
        -> some StandardPredicateExpression<Bool> {
        let timestamp = PredicateExpressions.build_KeyPath(root: sample, keyPath: \HRVSample.timestamp)
        return PredicateExpressions.build_Conjunction(
            lhs: PredicateExpressions.build_Comparison(lhs: timestamp, rhs: PredicateExpressions.Value(interval.lowerBound), op: .greaterThanOrEqual),
            rhs: PredicateExpressions.build_Comparison(lhs: timestamp, rhs: PredicateExpressions.Value(interval.upperBound), op: .lessThan)
        )
    }

    private func validPulse(in interval: some StandardPredicateExpression<Bool>, bounds: Range<Date>,
                            for sample: PredicateExpressions.Variable<HRVSample>)
        -> any StandardPredicateExpression<Bool> {
        let key = PredicateExpressions.build_KeyPath(root: sample, keyPath: \HRVSample.meanBPM)
        let bpm = PredicateExpressions.build_NilCoalesce(lhs: key, rhs: PredicateExpressions.Value(Float(0)))
        let valid = PredicateExpressions.build_Conjunction(
            lhs: PredicateExpressions.build_Comparison(lhs: bpm, rhs: PredicateExpressions.Value(Float(35)), op: .greaterThanOrEqual),
            rhs: PredicateExpressions.build_Comparison(lhs: bpm, rhs: PredicateExpressions.Value(Float(210)), op: .lessThanOrEqual)
        )
        return PredicateExpressions.build_Conjunction(
            lhs: Self.intervalCondition(bounds, for: sample),
            rhs: PredicateExpressions.build_Conjunction(lhs: interval, rhs: valid)
        )
    }

    /// Save notifications run on writers' queues. Keep only durable IDs, cap
    /// how many accumulate between projections, and read the rows on our queue.
    private final class SavedSamples: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: Set<PersistentIdentifier>?

        func record(_ notification: Notification) {
            typealias Key = ModelContext.NotificationKey
            let info = notification.userInfo ?? [:]
            let keys: [Key] = [.insertedIdentifiers, .updatedIdentifiers, .deletedIdentifiers]
            let changed = keys.compactMap { info[$0.rawValue] as? [PersistentIdentifier] }
            lock.withLock {
                guard ids != nil else { return }
                if changed.isEmpty || info[Key.invalidatedAllIdentifiers.rawValue] != nil {
                    ids = nil
                    return
                }
                for batch in changed {
                    for id in batch where id.entityName == "HRVSample" {
                        ids?.insert(id)
                        if let ids, ids.count > 512 {
                            self.ids = nil
                            return
                        }
                    }
                }
            }
        }

        func take() -> Set<PersistentIdentifier>? {
            lock.withLock {
                let changes = ids
                ids = []
                return changes
            }
        }
    }

    private final class ProjectionCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() { lock.withLock { cancelled = true } }
        func check() throws {
            if lock.withLock({ cancelled }) { throw CancellationError() }
        }
    }
}
