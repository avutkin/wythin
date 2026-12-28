import Charts
import SwiftUI

/// The whole arc of the vagal brake across the three windows the app measures:
/// the five minutes before, the session itself, and the observed recovery.
///
/// The x-axis is anchored to the session, not to the clock: 0 is when you
/// started, so the session occupies 0 → duration and recovery runs on from
/// there. Signed minutes counted back from the end made "−40m" mean a point
/// before the session began, which read as an error even when it was not.
struct RecoveryCurveChart: View {
    @Environment(\.locale) private var appLocale

    /// What this curve is a curve OF.
    ///
    /// One component rather than two near-identical ones, because the arc is
    /// the same question asked of two signals that answer it at different
    /// speeds — and the gap between those speeds is the finding the recovery
    /// section exists to show.
    enum Channel: Sendable {
        /// Deceleration Capacity, the vagal brake. Recovery is a climb.
        case vagalBrake
        /// Heart rate. Recovery is a fall.
        case heartRate

        var recoversUpward: Bool { self == .vagalBrake }

        var seriesName: String {
            switch self {
            case .vagalBrake: return "Vagal brake (DC)"
            case .heartRate:  return "Heart rate"
            }
        }

        var restingLabel: String {
            switch self {
            case .vagalBrake: return "your resting level"
            case .heartRate:  return "your resting heart rate"
            }
        }

        /// What the caption underneath calls the thing that came back.
        var subject: String {
            switch self {
            case .vagalBrake: return "your vagal brake"
            case .heartRate:  return "your heart rate"
            }
        }

        /// The measurement and its unit, printed on the chart itself.
        ///
        /// The y-axis used to be labelled in per cent of the resting level, so
        /// the whole chart read "107 %, 142 %" with nothing naming what was
        /// 142 % OF — and the reader was left to guess from the caption whether
        /// "vagal" meant RMSSD, DC or something else. The axis now carries the
        /// values themselves and this names them.
        var axisTitle: String {
            switch self {
            case .vagalBrake: return "Deceleration Capacity (DC) \u{00B7} ms"
            case .heartRate:  return "Heart rate \u{00B7} bpm"
            }
        }

        var unit: String {
            switch self {
            case .vagalBrake: return "ms"
            case .heartRate:  return "bpm"
            }
        }

        /// DC lives around 5-20 ms and moves in tenths; heart rate is whole
        /// beats and a decimal on it is false precision.
        func format(_ v: Double) -> String {
            switch self {
            case .vagalBrake: return String(format: "%.1f", locale: L10n.locale, v)
            case .heartRate:  return String(format: "%.0f", locale: L10n.locale, v)
            }
        }

        func formatted(_ v: Double) -> String { "\(format(v)) \(L10n.text(unit))" }
    }

    let plot: Plot
    let channel: Channel
    let returned: RecoveryTiming.Outcome

    enum Phase: String, Sendable { case before, during, after }

    struct Dot: Identifiable, Sendable {
        let id: Int
        let minutes: Double
        let value: Double
        let series: Int
    }

    struct Run: Identifiable, Sendable {
        let id: Int
        let phase: Phase
        var points: [Dot]
    }

    struct Plot: Sendable {
        let pre: Double
        let halfway: Double?
        let sessionMinutes: Double
        let lastAfter: Double
        let firstMinute: Double
        let domain: ClosedRange<Double>
        let runs: [Run]
    }

    /// Minutes past the return the curve keeps drawing, so the landing reads
    /// as a landing rather than as the edge of the frame. A quarter of the
    /// return time, and never less than two minutes.
    nonisolated static let landingMargin: Double = 0.25
    nonisolated static let minimumLandingMinutes: Double = 2

    /// The last minute (from session start) the curve is drawn to.
    ///
    /// - Parameter lastAfter: minutes of recording after the session ended.
    nonisolated static func visibleEnd(sessionMinutes: Double,
                           returned: RecoveryTiming.Outcome,
                           lastAfter: Double) -> Double {
        let full = sessionMinutes + max(lastAfter, 1)
        guard case let .reached(minutes) = returned else { return full }
        let margin = max(minutes * landingMargin, minimumLandingMinutes)
        return min(sessionMinutes + minutes + margin, full)
    }

    /// Compute the visible range and segments on the preparation worker. Every
    /// observed point remains, including each side of a break in recording.
    nonisolated static func prepare(points: [MetricsHistoryPoint], startedAt: Date,
                                    endedAt: Date, channel: Channel,
                                    returned: RecoveryTiming.Outcome,
                                    pre: Float?, extreme: Float?) -> Plot? {
        guard let pre, pre > 0, let extreme else { return nil }
        let direction: RecoveryTiming.Direction = channel == .heartRate ? .downward : .upward
        let sessionMinutes = endedAt.timeIntervalSince(startedAt) / 60
        let key: KeyPath<MetricsHistoryPoint, Float?> = channel == .heartRate ? \.meanBPM : \.dc
        let measured = points.compactMap { point -> (minutes: Double, value: Double)? in
            guard let value = point[keyPath: key] else { return nil }
            return (point.timestamp.timeIntervalSince(startedAt) / 60, Double(value))
        }
        let recorded = max(0, (measured.last?.minutes ?? sessionMinutes) - sessionMinutes)
        let visible = visibleEnd(sessionMinutes: sessionMinutes, returned: returned, lastAfter: recorded)
        let dots = measured.prefix { $0.minutes <= visible + 0.001 }
        guard dots.count >= 3 else { return nil }

        let baseline = Double(pre)
        let halfway = direction.target(pre: baseline, extreme: Double(extreme))
        var lo = min(baseline, halfway ?? baseline)
        var hi = max(baseline, halfway ?? baseline)
        var runs: [Run] = []
        var previous: Dot?
        for (index, dot) in dots.enumerated() {
            let phase: Phase = dot.minutes < 0 ? .before : (dot.minutes <= sessionMinutes ? .during : .after)
            let gap = previous.map { (dot.minutes - $0.minutes) * 60 > ExerciseIntensity.maxGapSeconds } ?? false
            if runs.last?.phase != phase || gap {
                // Join a phase boundary only if there was continuous coverage.
                let runID = runs.count
                let bridge = gap ? [] : previous.map {
                    [Dot(id: $0.id, minutes: $0.minutes, value: $0.value, series: runID)]
                } ?? []
                runs.append(Run(id: runID, phase: phase, points: bridge))
            }
            let point = Dot(id: index, minutes: dot.minutes, value: dot.value, series: runs.count - 1)
            runs[runs.count - 1].points.append(point)
            previous = point
            lo = min(lo, point.value)
            hi = max(hi, point.value)
        }

        let pad = max((hi - lo) * 0.15, abs(hi) * 0.03, 0.001)
        return Plot(pre: baseline, halfway: halfway, sessionMinutes: sessionMinutes,
                    lastAfter: max(0, (dots.last?.minutes ?? sessionMinutes) - sessionMinutes),
                    firstMinute: dots.first?.minutes ?? 0, domain: (lo - pad)...(hi + pad),
                    runs: runs)
    }

    var body: some View {
        let _ = appLocale
        let pre = plot.pre
        let bar = plot.halfway
        let sessionMinutes = plot.sessionMinutes
        let lastAfter = plot.lastAfter
        let firstMinute = plot.firstMinute
        let home: Double? = {
            if case let .reached(minutes) = returned { return minutes }
            return nil
        }()

        VStack(alignment: .leading, spacing: 7) {
            Text(L10n.text(channel.axisTitle))
                .font(.system(size: 8.5, design: .monospaced))
                .foregroundStyle(Theme.dim)

            Chart {
                RectangleMark(xStart: .value("s", 0), xEnd: .value("e", sessionMinutes))
                    .foregroundStyle(Theme.warn.opacity(0.07))

                if let bar {
                    RuleMark(y: .value("Halfway", bar))
                        .foregroundStyle(Theme.accent.opacity(0.45))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                        .annotation(position: .bottom, alignment: .trailing) {
                            // The level, not just the name. Two dashed lines
                            // a hair apart is precisely the picture that
                            // needs the reader to see how far apart.
                            Text("halfway \u{2014} what the score times \u{00B7} \(channel.formatted(bar))")
                                .font(.system(size: 8, design: .monospaced))
                                .foregroundStyle(Theme.accent.opacity(0.8))
                        }
                }

                RuleMark(y: .value("Resting", pre))
                    .foregroundStyle(Theme.dim)
                    .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    .annotation(position: .top, alignment: .leading) {
                        Text("\(L10n.text(channel.restingLabel)) \u{00B7} \(channel.formatted(pre))")
                            .font(.system(size: 8, design: .monospaced))
                            .foregroundStyle(Theme.dim)
                    }

                ForEach(plot.runs) { trace($0) }

                if let home {
                    // The moment the curve is drawn to: back inside the
                    // resting band. Labelled with the time, since the
                    // time is the number the card reports.
                    RuleMark(x: .value("Home", sessionMinutes + home))
                        .foregroundStyle(Theme.accent.opacity(0.7))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 2]))
                        .annotation(position: .top, alignment: .trailing) {
                            Text("home \u{00B7} +\(Int(home.rounded()))m")
                                .font(.system(size: 8, design: .monospaced))
                                .foregroundStyle(Theme.accent.opacity(0.8))
                        }
                }
            }
            .chartXAxis {
                // Start, end, and then real minutes across the recovery —
                // three marks over an hour of trace left the whole return
                // as one unlabelled stretch with no way to read WHEN
                // anything happened in it.
                AxisMarks(values: xTicks(sessionMinutes: sessionMinutes,
                                         lastAfter: lastAfter,
                                         firstMinute: firstMinute)) { value in
                    AxisGridLine().foregroundStyle(Theme.border.opacity(0.5))
                    AxisValueLabel {
                        if let m = value.as(Double.self) {
                            Text(xLabel(m, sessionMinutes: sessionMinutes))
                                .font(.system(size: 8, design: .monospaced))
                                .foregroundStyle(Theme.dim)
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing) { value in
                    AxisGridLine().foregroundStyle(Theme.border.opacity(0.5))
                    AxisValueLabel {
                        if let v = value.as(Double.self) {
                            Text(channel.format(v))
                                .font(.system(size: 8, design: .monospaced))
                                .foregroundStyle(Theme.dim)
                        }
                    }
                }
            }
            .chartXScale(domain: firstMinute...(sessionMinutes + max(lastAfter, 1)))
            .chartYScale(domain: plot.domain)
            .frame(height: 168)

            HStack(spacing: 14) {
                legend(Theme.breathe, "before")
                legend(Theme.warn, "during")
                legend(Theme.accent, "after")
            }

            // Says the same thing the score says. This line used to
            // announce "back within 10% of your resting level" — a third
            // definition of recovered, on a screen that already had two,
            // and the reason the caption could contradict the headline.
            //
            // `bar == nil` means the session never moved the signal far
            // enough to score, and that is a different sentence from "not
            // enough recording" — printing the recording one blamed the
            // strap for a session that simply did not tax anything.
            Text(bar == nil
                 ? RecoveryTiming.noExcursionNote(subject: channel.subject,
                                                  direction: channel.recoversUpward ? .upward : .downward)
                 : RecoveryTiming.returnSummary(returned, subject: channel.subject))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func trace(_ run: Run) -> AnyChartContent {
        let tint = color(run.phase)
        if run.points.count == 1, let point = run.points.first {
            return AnyChartContent(PointMark(x: .value("Minutes", point.minutes),
                                             y: .value(channel.seriesName, point.value))
                .foregroundStyle(tint).symbolSize(9))
        }
        if #available(iOS 18.0, *) {
            return AnyChartContent(LinePlot(run.points, x: .value("Minutes", \.minutes),
                                            y: .value(channel.seriesName, \.value),
                                            series: .value("Run", \.series))
                .foregroundStyle(tint)
                .lineStyle(StrokeStyle(lineWidth: 2, lineJoin: .round)))
        }
        return AnyChartContent(ForEach(run.points) { point in
            LineMark(x: .value("Minutes", point.minutes),
                     y: .value(channel.seriesName, point.value),
                     series: .value("Run", run.id))
                .foregroundStyle(tint)
                .lineStyle(StrokeStyle(lineWidth: 2, lineJoin: .round))
        })
    }

    /// Session boundaries plus a readable grid across the recovery.
    private func xTicks(sessionMinutes: Double,
                        lastAfter: Double,
                        firstMinute: Double) -> [Double] {
        var ticks: [Double] = [0, sessionMinutes]
        // The five minutes before are drawn, so they get a mark rather than
        // being an unlabelled stretch to the left of "start".
        if firstMinute < -1 { ticks.insert(firstMinute, at: 0) }
        let span = max(lastAfter, 1)
        // Whole minutes people count in, so a tick never lands on "+7m".
        let step = [5.0, 10, 15, 30, 60].first { span / $0 <= 4 } ?? 120
        var t = step
        while t < span - step * 0.4 {
            ticks.append(sessionMinutes + t)
            t += step
        }
        ticks.append(sessionMinutes + span)
        return ticks
    }

    private func xLabel(_ m: Double, sessionMinutes: Double) -> String {
        if abs(m) < 0.5 { return L10n.text("start") }
        if abs(m - sessionMinutes) < 0.5 { return L10n.text("end") }
        if m < 0 { return L10n.format("−%@m", String(describing: Int(-m.rounded()))) }
        return L10n.format("+%@m", String(describing: Int((m - sessionMinutes).rounded())))
    }

    private func color(_ p: Phase) -> Color {
        switch p {
        case .before: return Theme.breathe
        case .during: return Theme.warn
        case .after:  return Theme.accent
        }
    }

    private func legend(_ c: Color, _ label: String) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(c).frame(width: 9, height: 3)
            Text(L10n.text(label))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(Theme.dim)
        }
    }
}
