import Foundation

/// One plotted point of the session timeline.
struct TimelinePoint: Identifiable, Equatable, Sendable {
    let id: Int
    let date: Date
    /// % of heart-rate reserve in use.
    let hrr: Double
    /// % of pre-session vagal tone withdrawn. `nil` where DC is unavailable.
    let withdrawn: Double?
    let segment: Int
    let vagalSegment: Int?
    let isolatedHR: Bool
    let isolatedVagal: Bool
}

/// Builds the chart's series without filling holes in either recording.
enum SessionTimelineSeries {
    static let targetBuckets = 120
    static var maxGapSeconds: TimeInterval { ExerciseIntensity.maxGapSeconds }

    private struct Average {
        var sum: Double = 0
        var count = 0

        var mean: Double? { count > 0 ? sum / Double(count) : nil }

        mutating func add(_ value: Double) {
            sum += value
            count += 1
        }

        mutating func merge(_ other: Average) {
            sum += other.sum
            count += other.count
        }
    }

    private struct Bucket {
        let index: Int
        let start: Date
        var end: Date
        let hrSegment: Int
        let vagalSegment: Int
        var hrr = Average()
        var dc = Average()
    }

    /// Input observations may be in any order. A missing or invalid baseline
    /// disables the vagal series without affecting the heart-rate trace.
    static func build(samples: [(date: Date, hr: Float?, dc: Float?)],
                      startedAt: Date,
                      endedAt: Date,
                      restingHR: Float,
                      ceiling: Float,
                      dcPre: Float?) -> [TimelinePoint] {
        let span = endedAt.timeIntervalSince(startedAt)
        guard span > 0 else { return [] }
        let width = max(span / Double(targetBuckets), 1)
        let baseline = dcPre.flatMap { $0 > 0 ? Double($0) : nil }
        let ordered = samples.filter { $0.date >= startedAt && $0.date < endedAt }
            .sorted { $0.date < $1.date }
        var buckets: [Bucket] = []
        var lastHR: Date?, lastDC: Date?
        var hrSegment = 0, vagalSegment = 0
        var next = 0

        while next < ordered.count {
            let date = ordered[next].date
            var hrr = Average(), dc = Average()
            // Coalesce duplicate timestamps before testing either channel.
            repeat {
                let sample = ordered[next]
                if let hr = sample.hr {
                    hrr.add(ExerciseIntensity.hrReserve(hr: hr, restingHR: restingHR, ceiling: ceiling) * 100)
                }
                if baseline != nil, let value = sample.dc { dc.add(Double(value)) }
                next += 1
            } while next < ordered.count && ordered[next].date == date
            guard hrr.count > 0 || dc.count > 0 else { continue }

            let hrGap = hrr.count > 0 && lastHR.map { date.timeIntervalSince($0) > maxGapSeconds } == true
            let dcGap = dc.count > 0 && lastDC.map { date.timeIntervalSince($0) > maxGapSeconds } == true
            if hrr.count > 0 { lastHR = date }
            if dc.count > 0 { lastDC = date }
            if hrGap { hrSegment += 1 }
            if hrGap || dcGap { vagalSegment += 1 }

            // Split before averaging, even when both sides occupy one chart
            // bucket. A DC-only break leaves the heart-rate trace continuous.
            let index = Int(date.timeIntervalSince(startedAt) / width)
            if buckets.last?.index != index || hrGap || dcGap {
                buckets.append(Bucket(index: index, start: date, end: date,
                                      hrSegment: hrSegment, vagalSegment: vagalSegment))
            }
            let current = buckets.count - 1
            buckets[current].end = date
            buckets[current].hrr.merge(hrr)
            buckets[current].dc.merge(dc)
        }

        // The chart is anchored by measured HR. Buckets with only DC do not
        // have an effort point to place the vagal reading alongside.
        let plotted = buckets.filter { $0.hrr.count > 0 }
        var hrCounts: [Int: Int] = [:], vagalCounts: [Int: Int] = [:]
        for bucket in plotted {
            hrCounts[bucket.hrSegment, default: 0] += 1
            if bucket.dc.count > 0 { vagalCounts[bucket.vagalSegment, default: 0] += 1 }
        }
        return plotted.enumerated().compactMap { id, bucket in
            guard let hrr = bucket.hrr.mean else { return nil }
            let center = startedAt.addingTimeInterval((Double(bucket.index) + 0.5) * width)
            let date = min(max(center, bucket.start), bucket.end)
            let withdrawn = baseline.flatMap { pre in
                bucket.dc.mean.map { min(max((1 - $0 / pre) * 100, 0), 100) }
            }
            return TimelinePoint(id: id, date: date, hrr: hrr, withdrawn: withdrawn,
                                 segment: bucket.hrSegment,
                                 vagalSegment: withdrawn == nil ? nil : bucket.vagalSegment,
                                 isolatedHR: hrCounts[bucket.hrSegment] == 1,
                                 isolatedVagal: withdrawn != nil && vagalCounts[bucket.vagalSegment] == 1)
        }
    }
}
