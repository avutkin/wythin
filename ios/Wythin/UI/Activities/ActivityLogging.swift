import Foundation
import SwiftData

// MARK: - ActivityLogging
//
// Single source of truth for creating/finishing ActivityLog records, shared by
// the Activities tab and the Practices hub. Behaviour matches the original
// ActivitiesView.beginActivity / endActivity / logPast exactly.

/// Seed values for prefilling the "Log it" sheet from a Practice.
struct ActivityPrefill {
    let type:         ActivityType
    let subtype:      String?
    let durationMins: Double?
}

enum ActivityLogging {

    /// Start a live activity (isManual = false, endedAt = nil → active).
    ///
    /// At most one activity records at a time, so anything already running is
    /// closed first. Enforced here rather than in the UI because the Activities
    /// tab is not the only caller — the nudge "walk" action starts an activity
    /// too, and when it did so on top of a running one the older entry ended up
    /// unreachable: never stamped with an end, hidden from the history list
    /// (which filters active entries out) and absent from the banner (which
    /// showed only the newest).
    @discardableResult
    static func begin(type: ActivityType, subtype: String?, customName: String?,
                      targetMinutes: Int?, context: ModelContext,
                      client: InsightAPIClient? = nil,
                      maintenance: ActivityWindowMaintenance? = nil) -> ActivityLog {
        finishAnyActive(context: context, client: client, maintenance: maintenance)

        let entry = ActivityLog(
            activityType:    type.rawValue,
            activitySubtype: subtype,
            customName:      customName,
            startedAt:       .now,
            isManual:        false,
            targetMinutes:   targetMinutes
        )
        context.insert(entry)
        try? context.save()
        // Hopped to the main actor rather than making the whole logging path
        // isolated: ActivityKit is main-actor bound, the callers are not, and
        // the lock screen is not on the critical path of saving the entry.
        let name = entry.displayName, icon = type.icon, began = entry.startedAt
        Task { @MainActor in
            LiveSessionController.shared.start(name: name, icon: icon,
                                               startedAt: began,
                                               targetMinutes: targetMinutes)
        }
        return entry
    }

    /// Close every activity still recording. Also the repair path for databases
    /// written before the single-active invariant existed, which can already
    /// hold several.
    static func finishAnyActive(context: ModelContext, client: InsightAPIClient?,
                                maintenance: ActivityWindowMaintenance? = nil) {
        let running = ((try? context.fetch(FetchDescriptor<ActivityLog>())) ?? []).filter(\.isActive)
        for entry in running {
            end(entry, context: context, client: client, maintenance: maintenance)
        }
    }

    /// Every unfinished activity, oldest first — so a stale orphan surfaces above
    /// whatever is running now instead of behind it.
    static func activeEntries(in entries: [ActivityLog]) -> [ActivityLog] {
        entries.filter(\.isActive).sorted { $0.startedAt < $1.startedAt }
    }

    /// Recording sessions have their own live section, never a finished-score row.
    static func historyEntries(in entries: [ActivityLog]) -> [ActivityLog] {
        entries.filter { !$0.isActive }
    }

    /// The entries whose numbers are still moving: every one recording now,
    /// and every one that stopped inside its after-window. The Activities list
    /// recomputes these on each strap tick; everything older is settled and
    /// left alone.
    static func liveRefreshCandidates(in entries: [ActivityLog],
                                      now: Date = .now) -> [ActivityLog] {
        entries.filter { ActivityLivePhase.of(startedAt: $0.startedAt,
                                              endedAt: $0.endedAt,
                                              now: now,
                                              isManual: $0.isManual) != nil }
    }

    /// Recompute every live candidate from the samples in store.
    static func refreshLive(entries: [ActivityLog], context: ModelContext, now: Date = .now) {
        let live = liveRefreshCandidates(in: entries, now: now)
        guard !live.isEmpty else { return }
        for entry in live { entry.refreshLive(context: context, now: now) }
    }

    /// Close the running activity durably before scheduling its derived data.
    /// An unfinished calculation remains eligible for repair after a relaunch.
    @discardableResult
    static func end(_ entry: ActivityLog, context: ModelContext, client: InsightAPIClient?,
                    maintenance: ActivityWindowMaintenance? = nil) -> Task<Void, Never>? {
        guard entry.isActive else { return nil }
        let priorPending = entry.initialWindowsPending, priorSettlement = entry.settledAt
        entry.endedAt = .now
        entry.initialWindowsPending = true
        entry.settledAt = nil
        do { try context.save() }
        catch {
            entry.endedAt = nil
            entry.initialWindowsPending = priorPending
            entry.settledAt = priorSettlement
            BLEDiag.log("ACTIVITY finish save failed code=\((error as NSError).code)")
            return nil
        }

        return Task { @MainActor in
            LiveSessionController.shared.end()
            if let maintenance {
                await maintenance.activityDidFinish(entry, context: context, client: client).value
            }
        }
    }

    /// Log a past/retrospective activity (isManual = true) with explicit window.
    static func logPast(type: ActivityType, subtype: String?, customName: String?,
                        start: Date, end: Date,
                        context: ModelContext, client: InsightAPIClient) {
        let entry = ActivityLog(
            activityType:    type.rawValue,
            activitySubtype: subtype,
            customName:      customName,
            startedAt:       start,
            endedAt:         end,
            isManual:        true,
            // The date picker supplies UTC instants, not evidence of the zone
            // the phone was in at that past time.
            timezone:        nil
        )
        context.insert(entry)
        entry.computeHRVWindows(context: context)
        entry.computeExerciseResponse(context: context)
        try? context.save()
        Task { await InsightGenerator(client: client).generate(for: entry, context: context) }
    }
}

/// Presentation values for an ongoing activity. The clock comes from its saved
/// start time, so changing tabs, backgrounding or relaunching cannot reset it.
enum LiveActivityPresentation {
    static func elapsed(startedAt: Date, now: Date) -> TimeInterval {
        max(0, now.timeIntervalSince(startedAt))
    }

    static func clock(startedAt: Date, now: Date) -> String {
        let seconds = Int(elapsed(startedAt: startedAt, now: now))
        if seconds >= 3600 {
            return String(format: "%02d:%02d:%02d", locale: L10n.locale, seconds / 3600, (seconds / 60) % 60, seconds % 60)
        }
        return String(format: "%02d:%02d", locale: L10n.locale, seconds / 60, seconds % 60)
    }

    /// Do not present a pre-session or frozen foreground tick as a live reading.
    static func currentPoint(_ point: MetricsHistoryPoint?, startedAt: Date,
                             now: Date, signalAvailable: Bool) -> MetricsHistoryPoint? {
        guard signalAvailable, let point, point.timestamp >= startedAt,
              (0...6).contains(now.timeIntervalSince(point.timestamp)) else { return nil }
        return point
    }

    static func value(_ metric: LiveMetric, point: MetricsHistoryPoint?) -> Float? {
        guard let point, let value = metric.value(point), value.isFinite else { return nil }
        return value
    }
}

// MARK: - ActivityLivePhase

/// Where a session is in the arc the app measures: running, or stopped and
/// still inside the ten minutes its recovery is read over. Nil once that is
/// over — the row is then an ordinary finished entry.
///
/// The five minutes before the start are part of the same arc, but they are
/// already in the past when the session begins; the row names them rather
/// than counting them.
enum ActivityLivePhase: Equatable {
    /// Seconds since the session began.
    case live(elapsed: TimeInterval)
    /// Seconds of after-window still to come.
    case settling(remaining: TimeInterval)

    static func of(startedAt: Date, endedAt: Date?, now: Date = .now,
                   isManual: Bool = false) -> ActivityLivePhase? {
        guard !isManual else { return nil }
        guard let end = endedAt else {
            return .live(elapsed: max(0, now.timeIntervalSince(startedAt)))
        }
        let remaining = ActivityLog.afterWindowSeconds - now.timeIntervalSince(end)
        return remaining > 0 ? .settling(remaining: remaining) : nil
    }
}

// MARK: - Recovery refresh

/// Recovery can run while an activity detail is opening. Keep calculations on
/// a read-only worker, with at most one pending pass for the latest sample.
@MainActor
final class ActivityRecoveryRefresh {
    struct Target: Sendable, Equatable {
        let id: UUID
        let startedAt: Date
        let endedAt: Date?
        let type: String
        let subtype: String?
        let isManual: Bool

        init(_ row: ActivityLog) {
            id = row.id
            startedAt = row.startedAt
            endedAt = row.endedAt
            type = row.activityType
            subtype = row.activitySubtype
            isManual = row.isManual
        }
    }

    struct Result: Sendable {
        let windows: [UUID: ActivityLog.WindowValues]
        let references: [Date: ReserveSpan]
    }

    typealias Reader = @Sendable (ModelContainer, [Target], Date, [Date: ReserveSpan]) throws -> Result
    private let reader: Reader
    private var work: Task<Void, Never>?
    private var references: [Date: ReserveSpan] = [:]
    private var referenceRevision: Int?
    private var pending: Job?

    private struct Job {
        let rows: [ActivityLog]
        let container: ModelContainer
        let time: Date
        let revision: Int
    }

    init(reader: @escaping Reader = { try read(container: $0, targets: $1, now: $2, references: $3) }) {
        self.reader = reader
    }

    @discardableResult
    func request(entries: [ActivityLog], context: ModelContext, now: Date = .now,
                 historyRevision: Int) -> Task<Void, Never>? {
        let rows = entries.filter { entry in
            guard let end = entry.endedAt, !entry.isManual, entry.initialWindowsPending != true else { return false }
            let elapsed = now.timeIntervalSince(end)
            // Allow the first tick across the boundary to give the ten-minute
            // average its complete window. Later repair handles missing ticks.
            return (0..<ActivityLog.afterWindowSeconds).contains(elapsed) ||
                (entry.settledAt == nil &&
                 (ActivityLog.afterWindowSeconds..<(ActivityLog.afterWindowSeconds + 30)).contains(elapsed))
        }
        guard !rows.isEmpty else {
            references.removeAll()
            pending = nil
            return work
        }
        pending = Job(rows: rows, container: context.container, time: now, revision: historyRevision)
        return startIfNeeded()
    }

    func suspend() {
        pending = nil
        work?.cancel()
    }

    private func startIfNeeded() -> Task<Void, Never>? {
        if let work { return work }
        guard pending != nil else { return nil }
        let work = Task { [weak self] in
            guard let self else { return }
            defer {
                self.work = nil
                _ = self.startIfNeeded()
            }
            while let job = self.pending, !Task.isCancelled {
                self.pending = nil
                let targets = job.rows.map(Target.init)
                let markers = job.rows.map(\.settledAt)
                let matchingDates = Set(targets.compactMap(\.endedAt))
                let cache = self.referenceRevision == job.revision
                    ? self.references.filter { matchingDates.contains($0.key) } : [:]
                let reader = self.reader
                let container = job.container
                let time = job.time
                let worker = Task.detached(priority: .utility) {
                    try reader(container, targets, time, cache)
                }
                let result = await withTaskCancellationHandler {
                    await worker.result
                } onCancel: {
                    worker.cancel()
                }
                guard !Task.isCancelled else { return }
                switch result {
                case .success(let snapshot):
                    self.referenceRevision = job.revision
                    self.references = snapshot.references
                    for (index, row) in job.rows.enumerated() {
                        let target = targets[index]
                        guard row.modelContext != nil, !row.isDeleted, Target(row) == target,
                              row.settledAt == markers[index] else { continue }
                        snapshot.windows[target.id]?.apply(to: row)
                    }
                case .failure(let error):
                    BLEDiag.log("ACTIVITY live recovery read failed code=\((error as NSError).code)")
                }
            }
        }
        self.work = work
        return work
    }

    /// These calculations mutate only the temporary context. The caller applies
    /// just their derived values if the live row still describes this interval.
    nonisolated static func read(container: ModelContainer, targets: [Target], now: Date,
                                  references: [Date: ReserveSpan]) throws -> Result {
        try autoreleasepool {
            let context = ModelContext(container)
            context.autosaveEnabled = false
            var cache = references
            var windows: [UUID: ActivityLog.WindowValues] = [:]
            for target in targets {
                try Task.checkCancellation()
                let id = target.id
                let query = FetchDescriptor<ActivityLog>(predicate: #Predicate { $0.id == id })
                guard let row = try context.fetch(query).first, Target(row) == target,
                      let end = row.endedAt else { continue }
                let computed = row.refreshLive(context: context, now: now) {
                    if let reused = cache[end] { return reused }
                    let value = try ReserveSpan.read(context: context, endingAt: end)
                    cache[end] = value
                    return value
                }
                try Task.checkCancellation()
                if computed { windows[id] = ActivityLog.WindowValues(row) }
            }
            return Result(windows: windows, references: cache)
        }
    }
}

extension ActivityLog {
    /// The scalar columns written by computeHRVWindows and
    /// computeExerciseResponse. Metadata and user edits stay in the UI context.
    struct WindowValues: Sendable {
        private static let floats: [ReferenceWritableKeyPath<ActivityLog, Float?>] = [
            \.beforeHR, \.duringHR, \.afterHR,
            \.beforeSDNN, \.duringSDNN, \.afterSDNN,
            \.beforeRSA, \.duringRSA, \.afterRSA,
            \.beforeVTI, \.duringVTI, \.afterVTI,
            \.beforeLFHF, \.duringLFHF, \.afterLFHF,
            \.beforeStress, \.duringStress, \.afterStress,
            \.beforeRMSSD, \.duringRMSSD, \.afterRMSSD,
            \.beforeRCMSE, \.duringRCMSE, \.afterRCMSE,
            \.beforePIP, \.duringPIP, \.afterPIP,
            \.beforeDC, \.duringDC, \.afterDC,
            \.beforeDFA1, \.duringDFA1, \.afterDFA1,
            \.beforeBreath, \.duringBreath, \.afterBreath,
            \.afterTailDC, \.duringDCTrough, \.duringHRPeak
        ]
        private static let doubles: [ReferenceWritableKeyPath<ActivityLog, Double?>] = [
            \.exerciseLoad, \.vsiSlopePer10, \.efficiencySlope,
            \.domainModerateSec, \.domainHeavySec, \.domainSevereSec,
            \.hrr60Bpm, \.t30Seconds, \.zone1Sec, \.zone2Sec, \.zone3Sec, \.zone4Sec, \.zone5Sec,
            \.halfRecoveryMinutes, \.recoveryObservedMinutes, \.hrReturnMinutes, \.hrReturnObservedMinutes
        ]
        private static let ints: [ReferenceWritableKeyPath<ActivityLog, Int?>] = [
            \.readinessScore, \.readinessPeerCount, \.t30Score,
            \.suppressionScore, \.efficiencyScore, \.scoreHistoryCount
        ]
        private let floats: [Float?]
        private let doubles: [Double?]
        private let ints: [Int?]
        private let hasExternalWorkSignal: Bool
        private let vagalRoseDuring: Bool
        private let settledAt: Date?

        init(_ row: ActivityLog) {
            floats = Self.floats.map { row[keyPath: $0] }
            doubles = Self.doubles.map { row[keyPath: $0] }
            ints = Self.ints.map { row[keyPath: $0] }
            hasExternalWorkSignal = row.hasExternalWorkSignal
            vagalRoseDuring = row.vagalRoseDuring
            settledAt = row.settledAt
        }

        func apply(to row: ActivityLog) {
            for (field, value) in zip(Self.floats, floats) where row[keyPath: field] != value {
                row[keyPath: field] = value
            }
            for (field, value) in zip(Self.doubles, doubles) where row[keyPath: field] != value {
                row[keyPath: field] = value
            }
            for (field, value) in zip(Self.ints, ints) where row[keyPath: field] != value {
                row[keyPath: field] = value
            }
            if row.hasExternalWorkSignal != hasExternalWorkSignal {
                row.hasExternalWorkSignal = hasExternalWorkSignal
            }
            if row.vagalRoseDuring != vagalRoseDuring { row.vagalRoseDuring = vagalRoseDuring }
            if row.settledAt != settledAt { row.settledAt = settledAt }
        }
    }
}
