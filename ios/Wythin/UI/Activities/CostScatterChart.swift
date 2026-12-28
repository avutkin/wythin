import Charts
import SwiftUI

/// Vagal tone against work — the cost relationship, plotted.
///
/// Each dot is a moment of the session: how hard you were working (x) and how
/// much vagal tone was left (y). The line through them is the session's cost
/// rate. **A steeper downward line means you spent more vagal tone to do the
/// same work.** That slope is the number on the card.
///
/// Suppression plots this against heart rate; Efficiency plots the identical
/// relationship against physical movement. The substitution of one x-axis for
/// the other is the entire difference between the two axes, which is why they
/// share a chart.
struct CostScatterChart: View {
    @Environment(\.locale) private var appLocale
    let plot: Plot
    let xLabel: String
    let tint: Color
    /// Drawn faintly behind, when there is enough history to have one.
    var baselineSlope: Double? = nil

    struct Dot: Identifiable, Sendable { let id: Int; let x: Double; let y: Double }
    struct Fit: Sendable { let slope: Double; let intercept: Double }

    struct Plot: Sendable {
        let dots: [Dot]
        let fit: Fit
        let range: ClosedRange<Double>

        /// Fit the entire observed series before it reaches Swift Charts.
        init?(points: [(x: Double, y: Double)]) {
            guard points.count >= 4,
                  let lo = points.map(\.x).min(), let hi = points.map(\.x).max(), hi > lo
            else { return nil }
            let n = Double(points.count)
            let mx = points.reduce(0) { $0 + $1.x } / n
            let my = points.reduce(0) { $0 + $1.y } / n
            var numerator = 0.0, denominator = 0.0
            for point in points {
                numerator += (point.x - mx) * (point.y - my)
                denominator += (point.x - mx) * (point.x - mx)
            }
            guard denominator > 0 else { return nil }
            let slope = numerator / denominator
            fit = Fit(slope: slope, intercept: my - slope * mx)
            dots = points.enumerated().map { Dot(id: $0.offset, x: $0.element.x, y: $0.element.y) }
            range = lo...hi
        }
    }

    var body: some View {
        let _ = appLocale
        let range = plot.range
        let fit = plot.fit
        VStack(alignment: .leading, spacing: 7) {
            Chart {
                scatter

                if let base = baselineSlope {
                    let mid = (range.lowerBound + range.upperBound) / 2
                    let c   = fit.intercept + fit.slope * mid - base * mid
                    ForEach([range.lowerBound, range.upperBound], id: \.self) { x in
                        LineMark(x: .value(xLabel, x),
                                 y: .value("Vagal tone", base * x + c),
                                 series: .value("s", "baseline"))
                            .foregroundStyle(Theme.dim)
                            .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    }
                }

                ForEach([range.lowerBound, range.upperBound], id: \.self) { x in
                    LineMark(x: .value(xLabel, x),
                             y: .value("Vagal tone", fit.intercept + fit.slope * x),
                             series: .value("s", "session"))
                        .foregroundStyle(tint)
                        .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round))
                }
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                    AxisGridLine().foregroundStyle(Theme.border.opacity(0.5))
                    AxisValueLabel()
                        .font(.system(size: 8, design: .monospaced))
                        .foregroundStyle(Theme.dim)
                }
            }
            .chartYAxis {
                AxisMarks { _ in
                    AxisGridLine().foregroundStyle(Theme.border.opacity(0.5))
                }
            }
            .frame(height: 116)

            HStack {
                Text("← \(L10n.text(xLabel)) →")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(Theme.dim)
                Spacer()
                if baselineSlope != nil {
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 1).fill(Theme.dim)
                            .frame(width: 9, height: 2)
                        Text("your usual")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(Theme.dim)
                    }
                }
            }
            Text(L10n.text(fit.slope > 0
                 ? "Each dot is one moment. Vagal tone runs up the side, work runs across. Here the line rises: your vagal tone went up as you worked, which is what a genuinely restorative session looks like."
                 : "Each dot is one moment. Vagal tone runs up the side, work runs across. A steeper fall means more vagal tone spent for the same work."))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
    private var scatter: AnyChartContent {
        if #available(iOS 18.0, *) {
            return AnyChartContent(PointPlot(plot.dots, x: .value(xLabel, \.x), y: .value("Vagal tone", \.y))
                .foregroundStyle(tint.opacity(0.35))
                .symbolSize(18))
        }
        return AnyChartContent(ForEach(plot.dots) { dot in
            PointMark(x: .value(xLabel, dot.x), y: .value("Vagal tone", dot.y))
                .foregroundStyle(tint.opacity(0.35))
                .symbolSize(18)
        })
    }

}
