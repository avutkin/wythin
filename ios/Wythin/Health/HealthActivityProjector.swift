import Foundation
import SwiftData

/// Metadata projection owns a serial background queue and creates its context there.
/// Admission shares a batched recording scan; derived calculations stay in maintenance.
final class HealthActivityProjector: @unchecked Sendable {
    private let container: ModelContainer
    private let queue = DispatchQueue(label: "wythin.health.activity-projection", qos: .utility)

    init(modelContainer: ModelContainer) { container = modelContainer }

    // Enqueue synchronously on the caller's main actor to preserve snapshot
    // ordering. All persistence still runs on the explicit background queue.
    @MainActor @discardableResult
    func project(_ entries: [HealthEntry], refreshingWindows: Set<UUID> = []) async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result { try autoreleasepool { try persist(entries, refreshingWindows: refreshingWindows) } })
            }
        }
    }

    private func persist(_ entries: [HealthEntry], refreshingWindows: Set<UUID>) throws -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        let context = ModelContext(container)
        context.autosaveEnabled = false
        var needsRepair = false
        let imported = try context.fetch(FetchDescriptor<ActivityLog>()).filter(\.isHealthImported)
        let byExternal = Dictionary(imported.compactMap { row in row.externalWorkoutID.map { ($0, row) } }, uniquingKeysWith: { a, _ in a })
        // Evaluate before mutating: a read failure must not erase the journal.
        // Health samples live in a different store and can never qualify here.
        let recorded = try recordedWorkoutIDs(in: entries, context: context)
        let eligible = entries.filter { !$0.deleted && recorded.contains($0.workout.id) }
        let present = Set(eligible.map { $0.workout.id.uuidString })
        for row in imported where !present.contains(row.externalWorkoutID ?? "") { context.delete(row) }
        for entry in eligible {
            let workout = entry.workout, key = entry.workout.id.uuidString
            let existing = byExternal[key]
            let row = existing ?? ActivityLog(activityType: ActivityType.exercise.rawValue, activitySubtype: workout.activityName,
                                              startedAt: workout.startedAt, endedAt: workout.endedAt, isManual: true, timezone: workout.timezone)
            if existing == nil { row.id = entry.activityId; row.origin = "apple_health"; row.externalWorkoutID = key; context.insert(row) }
            row.id = entry.activityId
            let changedWindow = row.startedAt != workout.startedAt || row.endedAt != workout.endedAt
            row.startedAt = workout.startedAt; row.endedAt = workout.endedAt
            row.timezone = workout.timezone
            row.activitySubtype = entry.title ?? workout.activityName; row.notes = entry.notes
            // Existing fields still describe real Polar data only. Health analysis is a separate projection.
            if existing == nil || changedWindow || refreshingWindows.contains(workout.id) {
                row.settledAt = nil
                // Nil stress also makes an old changed interval eligible beyond
                // the normal after-window retry horizon.
                row.duringStress = nil
                needsRepair = true
            }
        }
        try context.save()
        return needsRepair
    }

    private enum ScanComplete: Error { case finished }

    private func recordedWorkoutIDs(in entries: [HealthEntry], context: ModelContext) throws -> Set<UUID> {
        let ordered = entries.filter { !$0.deleted && $0.workout.endedAt > $0.workout.startedAt }
            .sorted { $0.workout.startedAt < $1.workout.startedAt }
        guard let start = ordered.first?.workout.startedAt,
              let end = ordered.map({ $0.workout.endedAt }).max() else { return [] }
        // One ordered scan, not an unindexed full-table lookup for every old
        // Health workout. Enumerate releases batches; only timestamps are read.
        // This also works on the app's iOS 17 floor without a schema migration.
        var query = FetchDescriptor<HRVSample>(predicate: #Predicate {
            $0.timestamp >= start && $0.timestamp < end &&
            ($0.meanBPM ?? 0) >= 35 && ($0.meanBPM ?? 0) <= 210
        }, sortBy: [SortDescriptor(\.timestamp)])
        query.propertiesToFetch = [\.timestamp]
        query.includePendingChanges = false
        var next = 0, recorded = Set<UUID>()
        do {
            try context.enumerate(query, batchSize: 1_000) { sample in
                let date = sample.timestamp
                // The first sample at/after a workout's start decides admission:
                // if it is already at/after the end, no later sample can fit.
                while next < ordered.count && ordered[next].workout.startedAt <= date {
                    let workout = ordered[next].workout
                    if date < workout.endedAt { recorded.insert(workout.id) }
                    next += 1
                }
                if next == ordered.count { throw ScanComplete.finished }
            }
        } catch ScanComplete.finished { /* All workouts have an answer. */ }
        return recorded
    }
}
