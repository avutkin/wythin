import SwiftUI
import SwiftData

// MARK: - ActivityDetailView

struct ActivityDetailView: View {
    @Environment(\.locale) private var appLocale
    @Environment(\.modelContext) var ctx
    @Environment(AppEnvironment.self) var env
    @Environment(\.dismiss) var dismiss
    @Bindable var entry: ActivityLog

    @State private var loader = ActivityDetailLoader()
    @State private var retry = 0

    private var timeStr: String {
        let fmt = DateFormatter()
        fmt.locale = L10n.locale
        fmt.timeZone = entry.recordedCalendar.timeZone
        fmt.dateStyle = .medium
        fmt.timeStyle = .short
        return fmt.string(from: entry.startedAt)
    }

    /// Renders the coach insight with its first line (the headline) emphasised
    /// and the rest — the read plus the "Next session:" line — in the body style.
    @ViewBuilder
    private func coachInsight(_ text: String) -> some View {
        let parts = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let headline = parts.first.map(String.init) ?? text
        let rest = parts.count > 1
            ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        VStack(alignment: .leading, spacing: 6) {
            Text(headline)
                .font(Theme.monoBody.weight(.semibold))
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            if !rest.isEmpty {
                Text(rest)
                    .font(Theme.monoBody)
                    .foregroundStyle(Theme.text.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        let _ = appLocale
        let request = ActivityDetailRequest(entry: entry, isExercise: false)
        let loadID = ActivityDetailLoadID(request: request, settledAt: entry.settledAt,
                                          historyRevision: env.historyRevision,
                                          maintenanceRevision: env.activityWindowMaintenance.revision,
                                          foreground: env.isInForeground, retry: retry)
        let detail = loader.data(for: request)
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 16) {

                    if entry.isActive {
                        StillRecordingCard(entry: entry) { finish() }
                    }

                    // Header
                    HStack(spacing: 10) {
                            ZStack {
                                Circle()
                                    .fill(entry.activityTypeEnum.color.opacity(0.15))
                                    .frame(width: 44, height: 44)
                                Image(systemName: entry.activityTypeEnum.icon)
                                    .font(.system(size: 20))
                                    .foregroundStyle(entry.activityTypeEnum.color)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.displayName)
                                    .font(Theme.mono(16))
                                    .foregroundStyle(Theme.text)
                                Text(timeStr + " · " + entry.durationString)
                                    .font(Theme.monoLabel)
                                    .foregroundStyle(Theme.dim)
                            }
                            Spacer()
                        }

                        if entry.isHealthImported { HealthActivitySourceButton(activity: entry) }

                        if let detail {
                            let metrics = zip(activityMetricDefs, detail.metrics).map {
                                (def: $0.0, stats: $0.1.stats, series: $0.1.series)
                            }
                            let twoMonthAvg = detail.reference.twoMonthAverages
                            // Overall practice impact — same value the row badge
                            // shows: the mean before→during benefit-signed delta,
                            // literally the average of the rows below.
                            let uplifts      = metrics.map { $0.stats.avgUpliftPct }
                            let afterUplifts = metrics.map { $0.stats.afterUpliftPct }
                            let counts       = RestorativeScore.improvedCount(uplifts: uplifts + afterUplifts)

                            if let score = RestorativeScore.score(during: uplifts,
                                                                  after: afterUplifts) {
                                VStack(spacing: 12) {
                                    Text("PRACTICE SCORE")
                                        .font(Theme.monoLabel)
                                        .foregroundStyle(Theme.dim)
                                    // The same dial exercise uses. A signed meter
                                    // centred on zero made a session that merely
                                    // held steady look mid-range; it is the bottom.
                                    ExerciseScoreGauge(score: score,
                                                       caption: RestorativeScore.caption(score),
                                                       crowned: score >= ExerciseOverallScore.crownThreshold)
                                    // The count alone read as though 9 of 9 should
                                    // mean 100. The score is the average *size* of
                                    // the improvements, so it says so and shows the
                                    // average it came from.
                                    VStack(spacing: 3) {
                                        if let mean = RestorativeScore.meanImprovement(during: uplifts,
                                                                                       after: afterUplifts) {
                                            Text(L10n.format("Average improvement %+.0f%% across both phases — full marks is +%.0f%% on a metric.",
                                                        mean, RestorativeScore.fullMarks))
                                                .foregroundStyle(Theme.text.opacity(0.75))
                                        }
                                        Text("\(counts.improved) of \(counts.measured) readings moved the right way, counting during and after separately.")
                                            .foregroundStyle(Theme.dim)
                                    }
                                    .font(.system(size: 10, design: .monospaced))
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                                }
                                .cardStyle()
                            }

                            // Summary and reflection sits above the detail, so the
                            // read comes before the evidence rather than after it.
                            RestorativeSummaryCard(
                                entry: entry,
                                uplifts: uplifts,
                                labels: metrics.map { $0.def.label },
                                vsAverage: metrics.map { m in
                                    // Raw, like the tiles: this is one metric's own
                                    // number, printed as prose, not an input to a
                                    // mean that a runaway value could swamp.
                                    m.def.rawBenefitDelta(current: m.stats.duringMean,
                                                          base: twoMonthAvg[m.def.id])
                                })

                            // Per-metric progressive disclosure — tap a row to open
                            // its before/during/after chart and why-it-matters note.

                            ForEach(metrics, id: \.def.id) { m in
                                MetricProgressRow(def: m.def,
                                                  stats: m.stats,
                                                  twoMonthValue: twoMonthAvg[m.def.id],
                                                  color: entry.activityTypeEnum.color,
                                                  series: m.series,
                                                  startedAt: entry.startedAt,
                                                  endedAt: detail.windowEnd,
                                                  chartEnd: detail.metricChartEnd)
                            }
                        } else {
                            ActivityDetailLoadingView(failed: loader.failed) { retry += 1 }
                        }

                        // Combined COACH card: the AI coach's read on top, then the
                        // one factual trend line below as supporting evidence.
                        let trend: String? = nil   // now carried by the summary card
                        if entry.insightText != nil || trend != nil {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("COACH")
                                    .font(Theme.monoLabel)
                                    .foregroundStyle(Theme.dim)

                                if let insight = entry.insightText {
                                    coachInsight(insight)
                                }

                                if entry.insightText != nil && trend != nil {
                                    Divider().overlay(Theme.border)
                                }

                                if let trend {
                                    HStack(alignment: .top, spacing: 8) {
                                        Image(systemName: "chart.line.uptrend.xyaxis")
                                            .font(.system(size: 12))
                                            .foregroundStyle(Theme.dim)
                                            .frame(width: 16)
                                        Text(trend)
                                            .font(Theme.monoBody)
                                            .foregroundStyle(Theme.text)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                            .cardStyle()
                        }
                    }
                    .padding(.horizontal)
                    .padding(.top, 16)
                    .padding(.bottom, 30)
                }
            }
            .environment(\.timeZone, entry.recordedCalendar.timeZone)
            .navigationTitle(entry.displayName.uppercased())
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Theme.bg, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        try? ctx.save()
                        dismiss()
                    }
                    .font(Theme.monoLabel)
                    .foregroundStyle(Theme.accent)
                }
            }
            .task(id: loadID) {
                guard loadID.foreground else { return }
                await loader.follow(container: ctx.container, request: request) {
                    env.latestTick?.timestamp
                }
            }
        }
    }

extension ActivityDetailView {
    /// Close an activity that is still recording, from the detail screen.
    func finish() {
        ActivityLogging.end(entry, context: ctx, client: env.sync.client,
                                maintenance: env.activityWindowMaintenance)
    }
}

struct ActivityDetailLoadingView: View {
    let failed: Bool
    let retry: () -> Void

    var body: some View {
        if failed {
            VStack(spacing: 8) {
                Text("Activity readings could not be loaded.")
                    .font(Theme.monoLabel)
                    .foregroundStyle(Theme.dim)
                Button("Try again", action: retry)
                    .font(Theme.monoLabel)
                    .foregroundStyle(Theme.accent)
            }
            .frame(maxWidth: .infinity)
            .cardStyle()
        } else {
            ProgressView("Loading activity readings")
                .font(Theme.monoLabel)
                .foregroundStyle(Theme.dim)
                .tint(Theme.accent)
                .padding()
        }
    }
}
