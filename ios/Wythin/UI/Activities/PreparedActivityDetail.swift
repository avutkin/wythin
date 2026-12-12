import Foundation
import Observation
import SwiftData

struct ActivityDetailRequest: Equatable, Sendable {
    let id: UUID
    let activityType: String
    let startedAt: Date
    let endedAt: Date?
    let isActive: Bool
    let isExercise: Bool
    var beforeHR: Float? = nil
    var beforeDC: Float? = nil
    var duringHRPeak: Float? = nil
    var duringDCTrough: Float? = nil

    var afterSeconds: TimeInterval {
        isExercise ? ActivityLog.recoveryWindowSeconds : ActivityLog.afterWindowSeconds
    }

    var recoverySeconds: TimeInterval {
        isExercise ? ActivityLog.recoveryScoringWindowSeconds : afterSeconds
    }

    var growingUntil: Date {
        if isActive { return .distantFuture }
        guard let endedAt else { return .distantPast }
        return endedAt.addingTimeInterval(recoverySeconds)
    }
}

extension ActivityDetailRequest {
    init(entry: ActivityLog, isExercise: Bool) {
        self.init(id: entry.id, activityType: entry.activityType, startedAt: entry.startedAt,
                  endedAt: entry.endedAt, isActive: entry.isActive, isExercise: isExercise,
                  beforeHR: entry.beforeHR, beforeDC: entry.beforeDC,
                  duringHRPeak: entry.duringHRPeak, duringDCTrough: entry.duringDCTrough)
    }
}

struct ActivityDetailLoadID: Equatable {
    let request: ActivityDetailRequest
    let settledAt: Date?
    let historyRevision: Int
    let maintenanceRevision: UInt64
    let foreground: Bool
    let retry: Int
}

struct PreparedActivityDetail: Sendable {
    struct Reference: Sendable {
        let reserve: ReserveSpan
        let twoMonthAverages: [String: Double]
    }

    struct Metric: Sendable {
        struct Point: Identifiable, Sendable {
            let id: Int
            let date: Date
            let val: Double
            let segment: Int
            let isolated: Bool
        }

        private struct Bucket {
            let index: Int
            let segment: Int
            let start: Date
            var end: Date
            var sum: Double
            var count: Int
        }

        let id: String
        let stats: ActivityMetricStats
        let series: [Point]

        init(def: ActivityMetricDef, points: [MetricsHistoryPoint],
             startedAt: Date, endedAt: Date, chartEnd: Date) {
            id = def.id
            let values = points.compactMap { point in
                def.extract(point).map { (date: point.timestamp, value: $0) }
            }
            stats = ActivityMetricStats(values: values, direction: def.direction,
                                        startedAt: startedAt, endedAt: endedAt)
            let lower = startedAt.addingTimeInterval(-300)
            let seconds = max(chartEnd.timeIntervalSince(lower) / 120, 1)
            var buckets: [Bucket] = []
            var segment = 0
            for value in values {
                let index = Int(value.date.timeIntervalSince(lower) / seconds)
                if let last = buckets.last {
                    if value.date.timeIntervalSince(last.end) > ExerciseIntensity.maxGapSeconds {
                        segment += 1
                    } else if last.index == index {
                        let i = buckets.count - 1
                        buckets[i].end = value.date
                        buckets[i].sum += value.value
                        buckets[i].count += 1
                        continue
                    }
                }
                buckets.append(Bucket(index: index, segment: segment, start: value.date,
                                      end: value.date, sum: value.value, count: 1))
            }
            series = buckets.enumerated().map { id, bucket in
                let center = lower.addingTimeInterval((Double(bucket.index) + 0.5) * seconds)
                let date = min(max(center, bucket.start), bucket.end)
                let previousSegment = id > 0 ? buckets[id - 1].segment : nil
                let nextSegment = id + 1 < buckets.count ? buckets[id + 1].segment : nil
                return Point(id: id, date: date, val: bucket.sum / Double(bucket.count),
                             segment: bucket.segment,
                             isolated: previousSegment != bucket.segment && nextSegment != bucket.segment)
            }
        }
    }

    let windowEnd: Date
    let metricChartEnd: Date
    let lastChartSampleAt: Date?
    let lastRecoverySampleAt: Date?
    let metrics: [Metric]
    let reference: Reference
    let timeline: [TimelinePoint]
    let hrCost: CostScatterChart.Plot?
    let motionCost: CostScatterChart.Plot?
    let heartRateCurve: RecoveryCurveChart.Plot?
    let vagalCurve: RecoveryCurveChart.Plot?
    let heartRateHome: RecoveryTiming.Outcome
    let vagalHome: RecoveryTiming.Outcome

    private enum ReadError: Error { case oversizedWindow }

    static func read(container: ModelContainer, request: ActivityDetailRequest,
                     now: Date, reference reusedReference: Reference?) throws -> Self {
        try autoreleasepool {
            let context = ModelContext(container)
            context.autosaveEnabled = false
            let start = request.startedAt
            let end = request.endedAt ?? (request.isActive ? max(now, start) : start)
            let lower = start.addingTimeInterval(-300)
            let afterSeconds = request.endedAt != nil ? request.afterSeconds : 0
            let recovery = request.endedAt != nil ? request.recoverySeconds : 0
            let shortEnd = min(now, end.addingTimeInterval(afterSeconds))
            let longEnd = min(now, end.addingTimeInterval(recovery))
            let metricChartEnd = end.addingTimeInterval(request.isActive ? 0 : ActivityLog.afterWindowSeconds)
            let includeBoundary = !request.isActive
            var descriptor = FetchDescriptor<HRVSample>(
                predicate: #Predicate {
                    $0.timestamp >= lower &&
                    ($0.timestamp < longEnd || (includeBoundary && $0.timestamp == longEnd))
                },
                sortBy: [SortDescriptor(\.timestamp)])
            descriptor.includePendingChanges = false
            var chartPoints: [MetricsHistoryPoint] = []
            var recoveryPoints: [MetricsHistoryPoint] = []
            var count = 0
            try Task.checkCancellation()
            try context.enumerate(descriptor, batchSize: 1_000) { sample in
                try Task.checkCancellation()
                guard count < ActivityLog.windowFetchCeiling else { throw ReadError.oversizedWindow }
                count += 1
                let point = MetricsHistoryPoint(from: sample)
                guard MetricsQualityFilter.isValid(point) else { return }
                if point.timestamp <= shortEnd { chartPoints.append(point) }
                if request.isExercise && !request.isActive { recoveryPoints.append(point) }
            }

            let reference = try reusedReference ?? Self.reference(for: request, now: now, context: context)
            let metrics = try activityMetricDefs.map { def in
                try Task.checkCancellation()
                return Metric(def: def, points: chartPoints, startedAt: start,
                              endedAt: end, chartEnd: metricChartEnd)
            }

            let reserve = reference.reserve
            let timeline = request.isExercise ? SessionTimelineSeries.build(
                samples: chartPoints.map { (date: $0.timestamp, hr: $0.meanBPM, dc: $0.dc) },
                startedAt: start, endedAt: end, restingHR: reserve.restingHR, ceiling: reserve.ceiling,
                dcPre: request.beforeDC ?? (request.isActive ? metrics.first { $0.id == metricDef(.dc).id }?.stats.baseline.map(Float.init) : nil)
            ) : []

            var hrCost: [(x: Double, y: Double)] = []
            var motionCost: [(x: Double, y: Double)] = []
            if request.isExercise {
                for point in chartPoints where point.timestamp >= start && point.timestamp < end {
                    try Task.checkCancellation()
                    guard let dc = point.dc, dc > 0,
                          point.dfa1.map({ ExerciseIntensity.domain(dfa1: Double($0)) != .severe }) ?? true
                    else { continue }
                    let vagal = log(Double(dc))
                    if let hr = point.meanBPM {
                        let hrr = ExerciseIntensity.hrReserve(
                            hr: hr, restingHR: reserve.restingHR, ceiling: reserve.ceiling) * 100
                        hrCost.append((hrr, vagal))
                    }
                    if let motion = point.motion { motionCost.append((Double(motion), vagal)) }
                }
            }

            func after(_ value: KeyPath<MetricsHistoryPoint, Float?>) -> [(minutes: Double, value: Double)] {
                recoveryPoints.compactMap { point in
                    guard point.timestamp > end, let measured = point[keyPath: value] else { return nil }
                    return (point.timestamp.timeIntervalSince(end) / 60, Double(measured))
                }
            }
            let heartRateHome = RecoveryTiming.returnToResting(
                after(\.meanBPM), pre: request.beforeHR.map(Double.init),
                extreme: request.duringHRPeak.map(Double.init), direction: .downward)
            let vagalHome = RecoveryTiming.returnToResting(
                after(\.dc), pre: request.beforeDC.map(Double.init),
                extreme: request.duringDCTrough.map(Double.init), direction: .upward)

            try Task.checkCancellation()
            let heartRateCurve = RecoveryCurveChart.prepare(
                points: recoveryPoints, startedAt: start, endedAt: end, channel: .heartRate,
                returned: heartRateHome, pre: request.beforeHR, extreme: request.duringHRPeak)
            let vagalCurve = RecoveryCurveChart.prepare(
                points: recoveryPoints, startedAt: start, endedAt: end, channel: .vagalBrake,
                returned: vagalHome, pre: request.beforeDC, extreme: request.duringDCTrough)

            return Self(windowEnd: end, metricChartEnd: metricChartEnd,
                        lastChartSampleAt: chartPoints.last?.timestamp,
                        lastRecoverySampleAt: recoveryPoints.last?.timestamp,
                        metrics: metrics, reference: reference, timeline: timeline,
                        hrCost: CostScatterChart.Plot(points: hrCost),
                        motionCost: CostScatterChart.Plot(points: motionCost),
                        heartRateCurve: heartRateCurve, vagalCurve: vagalCurve,
                        heartRateHome: heartRateHome, vagalHome: vagalHome)
        }
    }

    private static func reference(for request: ActivityDetailRequest, now: Date,
                                  context: ModelContext) throws -> Reference {
        if request.isExercise {
            return Reference(reserve: try ReserveSpan.read(context: context, endingAt: request.endedAt ?? now),
                             twoMonthAverages: [:])
        }

        let cutoff = Calendar.current.date(byAdding: .day, value: -60, to: now) ?? .distantPast
        let id = request.id, type = request.activityType
        var descriptor = FetchDescriptor<ActivityLog>(predicate: #Predicate {
            $0.activityType == type && $0.startedAt >= cutoff && $0.endedAt != nil && $0.id != id
        })
        descriptor.includePendingChanges = false
        var totals: [String: (sum: Double, count: Int)] = [:]
        try context.enumerate(descriptor, batchSize: 512) { row in
            try Task.checkCancellation()
            for metric in activityMetricDefs {
                if let value = row[keyPath: metric.duringKey] {
                    totals[metric.id, default: (0, 0)].sum += Double(value)
                    totals[metric.id, default: (0, 0)].count += 1
                }
            }
        }
        return Reference(reserve: .fallback, twoMonthAverages: totals.mapValues { $0.sum / Double($0.count) })
    }
}

@MainActor @Observable
final class ActivityDetailLoader {
    typealias Reader = @Sendable (ModelContainer, ActivityDetailRequest, Date, PreparedActivityDetail.Reference?) throws -> PreparedActivityDetail

    private let reader: Reader
    @ObservationIgnored private var worker: Task<PreparedActivityDetail, Error>?
    @ObservationIgnored private var generation = 0
    private var current: (request: ActivityDetailRequest, data: PreparedActivityDetail)?
    private(set) var failed = false

    init(reader: @escaping Reader = { try PreparedActivityDetail.read(container: $0, request: $1, now: $2, reference: $3) }) {
        self.reader = reader
    }

    func data(for request: ActivityDetailRequest) -> PreparedActivityDetail? {
        current?.request == request ? current?.data : nil
    }

    func follow(container: ModelContainer, request: ActivityDetailRequest,
                latestTick: @MainActor () -> Date?) async {
        var displayedTick = latestTick()
        let wasGrowing = Date.now < request.growingUntil
        await reload(container: container, request: request, now: .now)

        while !Task.isCancelled && Date.now < request.growingUntil {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            let now = Date.now
            guard now < request.growingUntil else { break }
            let tick = latestTick()
            guard tick != displayedTick else { continue }
            displayedTick = tick
            guard let tick, tick >= request.startedAt.addingTimeInterval(-300),
                  tick <= request.growingUntil else { continue }
            await reload(container: container, request: request, now: now, reuseReference: true)
        }
        if wasGrowing && !request.isActive && !Task.isCancelled {
            await reload(container: container, request: request, now: .now, reuseReference: true)
        }
    }

    func reload(container: ModelContainer, request: ActivityDetailRequest,
                now: Date, reuseReference: Bool = false) async {
        guard !Task.isCancelled else { return }
        generation += 1
        let requested = generation
        if let worker {
            worker.cancel()
            // A query already inside SQLite can finish its batch before it
            // observes cancellation. Drain it before opening another context.
            _ = await worker.result
        }
        guard generation == requested, !Task.isCancelled else { return }

        failed = false
        let reference = reuseReference ? data(for: request)?.reference : nil
        let reader = self.reader
        let worker = Task.detached(priority: reuseReference ? .utility : .userInitiated) {
            try reader(container, request, now, reference)
        }
        self.worker = worker
        let result = await withTaskCancellationHandler {
            await worker.result
        } onCancel: {
            worker.cancel()
        }
        guard generation == requested else { return }
        self.worker = nil
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let data): current = (request, data)
        case .failure(let error):
            failed = true
            BLEDiag.log("ACTIVITY detail load failed code=\((error as NSError).code)")
        }
    }
}
