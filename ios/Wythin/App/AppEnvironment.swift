import Foundation
import SwiftData
import Combine
import UIKit

/// Gates expensive computation by actual sensor arrivals, not a background
/// timer that iOS may suspend while the strap is still transmitting.
struct MetricTriggerPolicy {
    let minInterval: TimeInterval
    private(set) var lastAcceptedAt: Date?
    private var lastAcceptedClock: TimeInterval?

    init(minInterval: TimeInterval) { self.minInterval = minInterval }

    mutating func acceptSensorFrame(at now: Date, hasRR: Bool,
                                   uptime: TimeInterval? = nil) -> Bool {
        guard hasRR else { return false }
        let clock = uptime ?? now.timeIntervalSinceReferenceDate
        if let lastAcceptedClock, clock >= lastAcceptedClock,
           clock - lastAcceptedClock < minInterval {
            return false
        }
        lastAcceptedAt = now
        lastAcceptedClock = clock
        return true
    }

    mutating func reset() { lastAcceptedAt = nil; lastAcceptedClock = nil }
}

// MARK: - WaveformDisplay
//
// Separate @Observable so 30-fps waveform updates don't invalidate views
// that only care about 2-s metric ticks (charts, rings, etc.).

@Observable
final class WaveformDisplay {
    var ecg: [Float] = []
    var acc: [Float] = []
    var rr:  [Float] = []
}

// MARK: - AppEnvironment
//
// Single dependency container injected at the root.
// All services are long-lived and share state.

/// Whether the app counts as on screen at the moment `AppEnvironment` is built.
///
/// The flag used to default to `true` and change only on a scene phase change.
/// A Bluetooth state-restoration relaunch starts in `.background` and never
/// changes phase, so the app ran its on-screen workload in the background:
/// a full metrics pass every 2 s instead of 30, the 10 fps waveform loop, and
/// the live WebSocket stream. iOS throttled and then stopped it, and the
/// server saw 37-second bursts of 2-second points, then silence.
/// A tap-to-open cold launch is still `.inactive` while `init` runs.
enum LaunchForeground {
    static func isForeground(_ state: UIApplication.State) -> Bool {
        state != .background
    }
}

@MainActor
@Observable
final class AppEnvironment {

    // MARK: Services

    let ble        = BLEService()
    let dataBuffer = DataBuffer()
    let sync:        SyncService
    let metricSync:  MetricSyncService
    let diagnosticSync: RecordingDiagnosticSync
    private(set) var diagnosticReporter: RecordingDiagnosticReporter?
    private(set) var rawSync: RawChunkSyncService?
    var recordingError: String?

    // MARK: Waveform display (updated at ~30 fps, isolated so chart views stay at 2 s)

    let waveform = WaveformDisplay()

    // MARK: Session state (updated at ~2 s)

    var currentSession:  HRVSession?
    var latestTick:      MetricsTick?

    // MARK: Cross-tab navigation

    /// Set by any tab to request ContentView switch the selected tab.
    /// ContentView observes this and resets it to nil after acting on it.
    var pendingTabRequest: AppTab? = nil

    /// Lightweight scalar-only history for charts. Capped at 24 h of 2-s ticks.
    /// Uses a ring-buffer trim strategy (batch removal every trimBatch ticks)
    /// to avoid O(n) removeFirst on every append once the buffer is full.
    var tickHistory: [MetricsHistoryPoint] = []

    /// Bumped when `tickHistory` is bulk-(re)loaded — the initial async load and
    /// the foreground merge — but NOT on live 2-s appends. Lets the today charts
    /// refresh exactly when history lands, without re-rendering all 9 charts every
    /// tick (which the 15 s snapshot cadence deliberately avoids).
    var historyRevision: Int = 0

    // Usage telemetry: foreground interval start + a poll task watching the
    // strap connection for ECG-recording (connect→disconnect) intervals.
    private var foregroundStart: Date? = Date()
    private var usageRecordingTask: Task<Void, Never>?

    var isInForeground: Bool = true {
        didSet {
            if oldValue != isInForeground {
                BLEDiag.log("PHASE foreground=\(isInForeground) ble=\(ble.state)")
                ble.captureAudit?.recordPhase(isInForeground ? "foreground" : "background")
                ble.checkRecordingRecovery()
            }
            ble.setAppInForeground(isInForeground)
            dayPotential.setForeground(isInForeground)
            activityWindowMaintenance.setForeground(isInForeground)
            if !isInForeground {
                foregroundPreparation.setForeground(false)
                foregroundDisplay.setForeground(false)
                metricSync.applicationDidEnterBackground()
                // Record the just-ended foreground interval as a usage event.
                if let start = foregroundStart {
                    logUsageEvent(type: "foreground", start: start)
                    foregroundStart = nil
                }
            } else {
                foregroundStart = Date()
                // Returning to foreground — merge any samples saved during background
                // into tickHistory so intraday charts show the full picture.
                startForegroundWork()
                retryPendingInsights()
                // Make sure the paired strap is (re)armed for seamless auto-connect.
                ble.ensureAutoConnect()
                surfacePendingFocusWindow()
                checkIns.appDidBecomeActive()
                // tickHistory is kept current in the background now, so refresh the
                // charts from it immediately on open (no fetch/refill wait).
                historyRevision += 1
                Task { await rawSync?.syncIfEnabled() }
                Task { await metricSync.syncIfEnabled() }
            }
        }
    }

    // MARK: Config (persisted)

    var serverURL: URL {
        get {
            let s = UserDefaults.standard.string(forKey: "serverURL") ?? "https://api.77.42.73.250.sslip.io"
            return URL(string: s) ?? URL(string: "https://api.77.42.73.250.sslip.io")!
        }
        set { UserDefaults.standard.set(newValue.absoluteString, forKey: "serverURL") }
    }

    var userID: String { AppEnvironment.currentUserID() }

    /// Static so it can be read during `init`, before `self` is fully formed
    /// (the `userID` computed property can't be called that early).
    /// Delegates to `DeviceIdentity` so this and the insight calls, which read
    /// the id directly, can never mint or read different ones.
    fileprivate static func currentUserID() -> String {
        DeviceIdentity.current
    }

    // MARK: Private

    // MARK: Nudges (SP6 Phase 1 — shadow mode)

    /// Evaluates state shifts on the live stream and records what would have
    /// fired. Nothing is delivered: no notifications, no UI, no permission
    /// prompt. Phase 2 turns delivery on once the thresholds are tuned.
    let nudges = NudgeEngine()

    /// Delivery is opt-in and **off by default**: the thresholds are still
    /// first guesses, so being interrupted has to be something the user
    /// chooses rather than something that starts happening.
    var nudgesEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "nudgesEnabled") }
        set { UserDefaults.standard.set(newValue, forKey: "nudgesEnabled") }
    }

    /// Options the user has switched off — removed from every menu.
    var disabledInterventions: Set<NudgeInterventionID> {
        get {
            let raw = UserDefaults.standard.stringArray(forKey: "nudgeDisabledOptions") ?? []
            return Set(raw.compactMap(NudgeInterventionID.init(rawValue:)))
        }
        set {
            UserDefaults.standard.set(newValue.map(\.rawValue), forKey: "nudgeDisabledOptions")
            notifications.refreshCategories(disabled: newValue, pacerHoldsAvailable: false)
        }
    }

    /// Shown as a card while the app is open, instead of a banner.
    var pendingInAppNudge: InAppNudge?
    /// Set by a notification tap; consumed by ContentView.
    var pendingNudgeAction: NudgeAction?
    /// Most recent focus window, surfaced in the past tense on next open.
    var lastFocusWindowAt: Date?
    /// Why nothing fired, for the settings row.
    private(set) var lastNudgeSuppression: NudgeSuppressionReason?

    let notifications: NudgeDelivering = NudgeNotificationService()
    /// The two self check-ins — when to ask, the sheet, the saved row. See
    /// docs/superpowers/specs/2026-09-13-self-checkin-design.md.
    let checkIns: CheckInCoordinator

    private var nudgeBaseline: AnchorBaseline?
    private var nudgeBaselineAt: Date?
    private var lastNudgeEvalAt = Date.distantPast

    /// Anchors change once a day at most, so rebuilding hourly is generous.
    private let nudgeBaselineTTL: TimeInterval = 3600

    private func evaluateNudgesIfDue(now: Date) {
        guard now.timeIntervalSince(lastNudgeEvalAt) >= NudgeEngine.evaluationInterval else { return }
        lastNudgeEvalAt = now
        refreshNudgeBaselineIfStale(now: now)

        let context = modelContainer.mainContext
        let activeActivity = (try? context.fetch(FetchDescriptor<ActivityLog>()))?
            .contains(where: \.isActive) ?? false

        let evaluation = nudges.evaluate(baseline: nudgeBaseline,
                                         bleStandby: false,   // standby short-circuits the tick loop
                                         activityInProgress: activeActivity,
                                         now: now)

        guard let evaluation else { return }
        lastNudgeSuppression = evaluation.suppression
        guard let selected = evaluation.selected else { return }
        deliver(selected, at: now)
    }

    /// Freezes today's anchor as soon as a qualifying rest exists, without
    /// waiting for the Live tab to be opened — a morning recorded and never
    /// looked at is still a morning.
    ///
    /// Cheap because it exits on the day check in the overwhelming common case:
    /// once today's anchor exists, this is one fetch every five minutes.
    /// Records last night, once it is over.
    ///
    /// Shares the anchor's five-minute throttle: both are cheap, both are
    /// idempotent, and neither needs to be prompt. `SleepRecorder` decides for
    /// itself whether a night is finished, so calling this at 03:00 is a no-op
    /// rather than a truncated record.
    private func recordSleepIfDue(now: Date) {
        // Throttled, because this sits in the tick loop and the loop runs every
        // two seconds in the foreground. `detectAnchorIfDue` throttles itself
        // internally, so placing this beside it looked right and was not: the
        // whole sleep pipeline — fetch, segment, classify, score — ran thirty
        // times a minute on the main thread. That is the lag.
        guard now.timeIntervalSince(lastSleepCheckAt) >= sleepCheckInterval else { return }
        lastSleepCheckAt = now
        recordSleepInBackground(now: now)
    }

    /// The sleep pass, followed by an activity upload when it wrote anything.
    ///
    /// The upload at launch and the first record pass start together, and the
    /// upload is usually done before the rebuilt nights exist — after an
    /// algorithm bump every night is rewritten under a new id, the recorder
    /// rewinds the upload mark for them, and then nothing sent them until the
    /// next cold start. This is the flush that follows the rewrite.
    func recordSleepInBackground(now: Date = .now) {
        let container = modelContainer, client = sync.client, userID = userID
        SleepRecorder.recordInBackground(container: container, now: now) { _ in
            Task { @MainActor in
                await ActivityUploader(client: client, userID: userID)
                    .flushPending(context: container.mainContext)
            }
        }
    }

    private func detectAnchorIfDue(now: Date) {
        guard now.timeIntervalSince(lastAnchorCheckAt) >= anchorCheckInterval else { return }
        lastAnchorCheckAt = now

        let today   = Calendar.current.startOfDay(for: now)
        let context = modelContainer.mainContext
        let stored: [DailyAnchor]
        do {
            stored = try context.fetch(FetchDescriptor<DailyAnchor>())
        } catch {
            // A fetch that threw is not "no anchor today". Reading it as one
            // and inserting would leave a second row for a day that already has
            // one — `DailyAnchor` has no unique constraint on `day` and nothing
            // dedupes, so both would feed `AnchorBaseline.build` from then on.
            // `lastAnchorCheckAt` has already moved, so this retries in five
            // minutes. Same rule as `AnchorBackfill.replay`.
            print("❌ detectAnchorIfDue: anchor fetch — \(error)")
            return
        }
        guard !stored.contains(where: { $0.day == today }) else { return }

        let points = MetricsQualityFilter.filter(tickHistory.filter { $0.timestamp >= today })
        guard let reading = AnchorDetector.detect(points) else { return }

        // Asymmetric on purpose. This path polls every five minutes with nobody
        // watching, so whichever poll first catches a rest past `minSec` would
        // freeze it — landing `durationSec` roughly uniformly in [180, 480) and
        // dropping DC on the short half. The day's anchor would then routinely
        // be a different kind of measurement from the baseline it is scored
        // against. Waiting for `preferredMinSec` costs at most one more poll.
        //
        // `DayPotentialStore.refresh` keeps the 180 s floor: a user who pulled
        // to refresh has asked for whatever this morning actually gave.
        guard reading.durationSec >= AnchorThresholds.preferredMinSec else { return }

        context.insert(DailyAnchor(from: reading))
        try? context.save()
    }

    /// The focus window never pushes — a notification would interrupt the exact
    /// absorbed state it is reporting. Everything else takes a banner when
    /// backgrounded and an in-app card when not.
    private func deliver(_ trigger: NudgeTriggerID, at now: Date) {
        guard nudgesEnabled else { return }

        if trigger == .focusWindow {
            lastFocusWindowAt = now
            return
        }

        let options = NudgeInterventionLibrary.menu(for: trigger,
                                                    disabled: disabledInterventions,
                                                    pacerHoldsAvailable: false)
        guard !options.isEmpty else { return }
        let content = NudgeCopy.render(trigger, options: options)

        if isInForeground {
            pendingInAppNudge = InAppNudge(trigger: trigger, content: content)
        } else {
            Task { await notifications.deliver(content, trigger: trigger) }
        }
    }

    /// Fires a real nudge on demand, to prove the delivery path end to end:
    /// permission, banner, the menu as action buttons, and tap routing.
    ///
    /// Always goes out as a notification with a short delay, so the app can be
    /// backgrounded first — that is the path worth testing, and the one that is
    /// impossible to see while looking at the screen.
    func sendTestNudge(after delay: TimeInterval = 5) async {
        let trigger = NudgeTriggerID.stuckStill
        let options = NudgeInterventionLibrary.menu(for: trigger,
                                                    disabled: disabledInterventions,
                                                    pacerHoldsAvailable: false)
        let base = NudgeCopy.render(trigger, options: options)
        let content = NudgeContent(title: base.title,
                                   body: "\(base.body) (test)",
                                   options: options)
        await notifications.deliver(content, trigger: trigger, after: delay)
    }

    /// Called when the user acts on a nudge, from a notification or the card.
    func actOnNudge(_ action: NudgeAction) {
        pendingInAppNudge = nil
        pendingNudgeAction = action
    }

    /// A focus window is never pushed — a notification would interrupt the very
    /// state it is reporting — so it waits and is shown in the past tense the
    /// next time the app is opened.
    private func surfacePendingFocusWindow() {
        guard nudgesEnabled, let at = lastFocusWindowAt else { return }
        lastFocusWindowAt = nil
        let content = NudgeCopy.render(.focusWindow, options: [])
        let when = Self.focusTimeFormatter.string(from: at)
        pendingInAppNudge = InAppNudge(
            trigger: .focusWindow,
            content: NudgeContent(title: "\(content.title) · \(when)",
                                  body: content.body,
                                  options: []))
    }

    private static let focusTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private func refreshNudgeBaselineIfStale(now: Date) {
        if let at = nudgeBaselineAt, now.timeIntervalSince(at) < nudgeBaselineTTL { return }
        nudgeBaselineAt = now

        let context = modelContainer.mainContext
        guard let anchors = try? context.fetch(FetchDescriptor<DailyAnchor>()) else { return }

        // Today is excluded so the baseline is what came *before* now, matching
        // how the day-potential score builds it.
        let today = Calendar.current.startOfDay(for: now)
        let history = anchors.map(\.reading).filter { $0.day < today }
        let hour = Double(Calendar.current.component(.hour, from: now))
        nudgeBaseline = AnchorBaseline.build(history: history, todayHour: hour, now: now)
    }

    /// Internal rather than private so callers that must do bulk work off the
    /// main actor can open their own `ModelContext` on it — see
    /// `AnchorBackfill`. The container is `Sendable`; a context is not.
    let modelContainer: ModelContainer

    /// Today's capacity read. App-owned rather than view-owned so it is
    /// computed once at launch and survives tab switches — the score must be
    /// on the moment the Live tab appears, not computed when it does.
    let dayPotential = DayPotentialStore()

    /// Mirror of the on-disk rollup cache, for `LiveStateStore` to build the
    /// user's baseline from. The Track tab owns its own separate
    /// `TrackCache()` instance (`TrackView.cache`) and remains the only thing
    /// that fetches raw samples for the full 90-day window Track's charts
    /// need; whatever Track has written — this session or a previous one —
    /// is on disk and reachable from here via `load()` + the pure
    /// `rollups(in:)` read.
    ///
    /// This instance also makes one narrow write of its own: `init` calls
    /// `warmLiveBaseline()`, a bounded 14-day launch warm-up, so the Live tab
    /// has a baseline without waiting for the user to ever open Track — see
    /// that method's doc for why. That makes two independent `TrackCache`
    /// instances writing the same file, which is a real hazard: `save()` is
    /// atomic per write but writes each instance's *entire* in-memory
    /// snapshot, so a stale snapshot saved after the other instance wrote
    /// would clobber it. `TrackCache.mergeComputed` (what the warm-up calls
    /// instead of `refresh`) reloads from disk immediately before merging and
    /// saving, and — because both it and `refresh` are synchronous
    /// `@MainActor` methods with no suspension point inside them — nothing
    /// can interleave between that reload and that save. If Track has never
    /// been opened and the warm-up hasn't landed yet either, there is simply
    /// nothing to load, and `LiveBaseline.build` returning nil for an empty
    /// rollup list is the documented cold-start fallback, not an error.
    let trackCache = TrackCache()

    /// Main-actor context for stores that own their own persistence
    /// (e.g. `DayPotentialStore` reading and writing `DailyAnchor`).
    var modelContext: ModelContext { modelContainer.mainContext }
    private var cancellables = Set<AnyCancellable>()
    private var metricsTask:  Task<Void, Never>?
    private let metricSignals = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var metricSchedule = MetricTriggerPolicy(minInterval: 2)
    private var lastMetricDelayLogUptime: TimeInterval?
    private let recordingStartedUptime = ProcessInfo.processInfo.systemUptime

    @ObservationIgnored private(set) lazy var activityWindowMaintenance = ActivityWindowMaintenance(container: modelContainer)

    func refreshActivityWindows() { activityWindowMaintenance.request() }

    func performActivityEdit(_ edit: @MainActor () async -> Void) async {
        await activityWindowMaintenance.performEdit(edit)
    }

    @ObservationIgnored private lazy var historyLoader = RecentHistoryLoader(
        limit: maxTickHistory,
        read: { [container = modelContainer] after, limit in
            try RecentHistoryLoader.read(container: container, after: after, limit: limit)
        },
        current: { [weak self] in self?.tickHistory ?? [] },
        publish: { [weak self] points in
            guard let self else { return }
            self.tickHistory = points
            self.hasLoadedHistory = true
            self.historyRevision += 1
        })

    @ObservationIgnored private var hasLoadedHistory = false
    @ObservationIgnored private lazy var foregroundPreparation = ForegroundPreparation { [weak self] in
        guard let self else { return }
        await self.historyLoader.waitUntilIdle()
        guard !Task.isCancelled, self.isInForeground else { return }
        self.trackCache.load()
        await self.warmLiveBaseline()
        guard !Task.isCancelled, self.isInForeground else { return }
        await self.prewarmDashboards()
    }
    @ObservationIgnored private lazy var foregroundDisplay = ForegroundPreparation { [weak self] in
        await self?.runWaveformDisplay()
    }

    private let maxTickHistory  = 43_200   // 24 h at 2 s/tick
    private let trimBatch       = 600      // trim this many entries at once (amortises O(n) shift)
    private var lastSleepCheckAt: Date = .distantPast
    /// Same cadence as the anchor. A night is written once and never changes,
    /// so there is nothing to gain from looking more often.
    private let sleepCheckInterval: TimeInterval = 300

    private var lastAnchorCheckAt: Date = .distantPast     // throttles anchor detection to ~5 min
    /// Anchors are frozen once a day, so checking every five minutes is generous.
    private let anchorCheckInterval: TimeInterval = 300
    /// Guards `warmLiveBaseline()` to at most once per launch — see its doc.
    private var didWarmLiveBaseline = false
    /// Temporal filter over the per-tick breathing estimates — see
    /// `BreathRateTracker`. Lives here because the metrics engine is pure.
    private var breathTracker = BreathRateTracker()
    /// Accumulates QT across ticks so QTVI has enough beats to mean anything.
    /// Stateful for the same reason `breathTracker` is: the engine is a pure
    /// per-snapshot function, and one ECG window holds ~11 beats where
    /// Berger's index wants hundreds.
    private let qtTracker = QTTracker()
    private var lastBreathTickAt: Date?
    /// Every computed tick, foreground or background — see the off-body check.
    private var lastComputedTick: MetricsTick?
    /// Background ticks since launch, for the diagnostic heartbeat.
    private var backgroundTickCount = 0
    private var lifecycleObservers: [NSObjectProtocol] = []

    // MARK: Init

    init(modelContainer: ModelContainer) {
        self.modelContainer = modelContainer
        self.sync = SyncService(serverURL: UserDefaults.standard.string(forKey: "serverURL")
            .flatMap(URL.init) ?? URL(string: "https://api.77.42.73.250.sslip.io")!)
        self.metricSync = MetricSyncService(client: sync.client, userID: AppEnvironment.currentUserID(),
                                             container: modelContainer)
        self.diagnosticSync = RecordingDiagnosticSync(client: sync.client, userID: AppEnvironment.currentUserID())
        self.checkIns = CheckInCoordinator(container: modelContainer,
                                           notifier: CheckInNotificationService(),
                                           client: sync.client,
                                           userID: AppEnvironment.currentUserID())
        self.rawSync = ble.packetJournal.map {
            RawChunkSyncService(client: sync.client, userID: AppEnvironment.currentUserID(),
                                journal: $0)
        }
        metricSync.start()

        // Before any loop starts: a restoration relaunch is a background launch
        // and no scene phase change will ever say so. See `LaunchForeground`.
        let launchState = UIApplication.shared.applicationState
        if !LaunchForeground.isForeground(launchState) {
            foregroundStart = nil   // no on-screen interval to log
            isInForeground = false
        }
        BLEDiag.log("LAUNCH state=\(launchState.rawValue) foreground=\(isInForeground)")
        dayPotential.setForeground(isInForeground)
        activityWindowMaintenance.setForeground(isInForeground)
        let transport = diagnosticSync
        diagnosticReporter = RecordingDiagnosticReporter(
            installationID: transport.installationID, launchID: transport.launchID,
            launchSequence: transport.launchSequence,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            appBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            osVersion: UIDevice.current.systemVersion,
            enabled: { transport.canCollect },
            nextSequence: { transport.nextSequence() }, droppedReports: { transport.droppedReports },
            sensor: { [weak ble] in ble?.diagnosticSensor ?? .init() },
            delivery: { [weak metricSync] in metricSync?.recordingDiagnosticDelivery ?? .init() },
            submit: { transport.submit(event: $0) },
            identity: { (transport.installationID, transport.launchID, transport.launchSequence) })
        metricSync.onDiagnosticChange = { [weak self] in self?.diagnosticReporter?.request(.state) }
        diagnosticSync.onReady = { [weak self] in self?.diagnosticReporter?.request(.launch) }
        diagnosticSync.onCollectionStateChanged = { [weak self] in self?.diagnosticReporter?.consentChanged() }
        diagnosticSync.start()
        diagnosticReporter?.start(phase: launchState == .background ? .background :
            (launchState == .active ? .foreground : .inactive))
        observeLifecycleForDiagnostics()

        bindBLE()
        // Anchor detection also consumes this bounded history in background.
        loadHistory()
        startUsageTracking()
        if isInForeground {
            foregroundPreparation.setForeground(true)
            foregroundDisplay.setForeground(true)
        }
        // Register the notification categories up front: without them a nudge
        // arrives with no menu buttons on it.
        notifications.refreshCategories(disabled: disabledInterventions,
                                        pacerHoldsAvailable: false)
        // Self-reports are small and must not wait behind a sensor backlog.
        checkIns.requestSync()
        Task {
            await rawSync?.syncIfEnabled()
            await metricSync.syncIfEnabled()
            let context = modelContainer.mainContext
            let uploader = SessionUploader(client: sync.client, userID: userID)
            await uploader.flushPending(context: context)
            let activityUploader = ActivityUploader(client: sync.client, userID: userID)
            await activityUploader.flushPending(context: context)
            let usageUploader = UsageUploader(client: sync.client, userID: userID)
            await usageUploader.flushPending(context: context)
        }
    }

    // MARK: Session control

    func setRecordingDiagnosticSyncEnabled(_ value: Bool) {
        diagnosticSync.setEnabled(value)
    }

    func recordingDiagnostics() throws -> URL {
        let stamp: (Date?) -> String = { date in
            date.map { ISO8601DateFormatter().string(from: $0) } ?? "none"
        }
        var metadata = [
            "app.version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            "app.build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            "device.model": UIDevice.current.model,
            "device.os": UIDevice.current.systemVersion,
            "app.foreground": String(isInForeground),
            "bluetooth.state": ble.cbStateDescription,
            "recording.state": String(describing: ble.state),
            "recording.generation": String(ble.recordingGeneration),
            "recording.lastECG": stamp(ble.lastECGSampleAt),
            "recording.lastACC": stamp(ble.lastACCSampleAt),
            "recording.lastValidRR": stamp(ble.lastRRIntervalAt),
            "recording.error": recordingError ?? "none",
            "rawArchive.enabled": String(RawArchiveFeature.isAvailable)
        ]
        metadata.merge(RecordingDiagnostics.runtimeMetadata(
            deviceUptime: ProcessInfo.processInfo.systemUptime,
            recordingStartedUptime: recordingStartedUptime)) { _, actual in actual }
        for (key, value) in metricSync.diagnosticsSummary { metadata["upload.\(key)"] = value }
        var capture: String?
        var captureError: String?
        do {
            if let audit = ble.captureAudit {
                capture = String(decoding: try audit.exportSnapshot(), as: UTF8.self)
            } else { captureError = "capture log could not be initialized" }
        } catch { captureError = error.localizedDescription }
        let bluetooth: String
        do { bluetooth = try RecordingDiagnostics.readTail(BLEDiag.url) }
        catch { bluetooth = "Bluetooth log unavailable: \(error.localizedDescription)" }
        return try RecordingDiagnostics.write(directory:
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Diagnostics", isDirectory: true),
            metadata: metadata, bluetooth: bluetooth, capture: capture, captureError: captureError)
    }

    func startSession(context: ModelContext) {
        let session = HRVSession()
        context.insert(session)
        currentSession = session
        sync.beginSession(userID: userID)
    }

    func endSession(context: ModelContext) {
        guard let session = currentSession else { return }
        session.endedAt = Date()
        // Summarise
        let samples = session.samples
        if !samples.isEmpty {
            session.avgRSAms     = samples.compactMap(\.rsaMs).average()
            session.avgCoherence = samples.compactMap(\.coherence).average()
        }
        do {
            try context.save()
        } catch {
            print("❌ Failed to save session: \(error)")
        }
        currentSession = nil
        Task {
            do {
                try await sync.uploadSession(session)
            } catch {
                print("❌ Failed to upload session: \(error)")
            }
        }
    }

    // MARK: Private — History loading

    /// Warms everything the tabs read, while the splash is still up, so the
    /// first tap on any of them lands on ready data rather than a cold fetch.
    ///
    /// Ordered deliberately: history first (Today's Potential needs the tick
    /// history to find a rested window), then the anchor pipeline, then the
    /// row sets the Activities and Track tabs open on.
    private func prewarmDashboards() async {
        guard !Task.isCancelled, isInForeground else { return }
        await dayPotential.refresh(env: self)
        guard !Task.isCancelled, isInForeground else { return }
        let context = modelContainer.mainContext
        _ = try? context.fetch(FetchDescriptor<ActivityLog>())
        _ = try? context.fetch(FetchDescriptor<DailyAnchor>())
        var sessions = FetchDescriptor<HRVSession>(sortBy: [SortDescriptor(\.startedAt, order: .reverse)])
        sessions.fetchLimit = 60
        _ = try? context.fetch(sessions)
    }

    /// One-shot, bounded warm-up so the Live tab's Current State engine has a
    /// baseline without depending on the user ever having opened Track.
    /// `TrackCache.refresh` is the only thing that has ever turned raw
    /// samples into rollups, and its one caller is `TrackView.swift:142` — so
    /// a user who never visits Track, or whose cache was just discarded by a
    /// `rollupComputeVersion` bump, gets `LiveBaseline.build` returning nil
    /// forever and the Live widget silently falling back to its old
    /// LLM-only rendering with nothing on screen to say anything changed.
    ///
    /// Warms the most recent 14 *closed* days (yesterday back 13 more),
    /// deliberately not the full `AnchorBaseline.windowDays` (60):
    /// `LiveBaseline` is prior-blended and already produces a usable — if
    /// `provisional`, see `LivePrior.firmDays` (7) — baseline from a handful
    /// of days, so there is no reason to pay for sixty days of up-to-60,000-
    /// row fetches just to unblock the Live tab at launch. `today` is
    /// excluded on purpose: it is still accumulating, `refresh` is what keeps
    /// it current on every Track appear, and excluding it means this warm-up
    /// never has to decide whether to (permanently, incorrectly) record an
    /// in-progress day as `noDataDays`. Track's own visits keep extending
    /// coverage toward the fuller 90-day window over time, exactly as before
    /// this warm-up existed.
    ///
    /// The SwiftData fetch AND the `DailyRollupCompute` pass (`TrackCache.
    /// computeRollups`) both run inside `Task.detached` on a background
    /// `ModelContext(container)` — `loadHistory()`'s own pattern — because
    /// `TrackCache.refresh` normally does both of those synchronously on
    /// `@MainActor`, and up to 60,000 `HRVSample` rows a day for two weeks on
    /// the main thread at launch is watchdog-kill territory. Only the
    /// finished rollups are published back to the main actor, via
    /// `TrackCache.mergeComputed` (see `trackCache`'s doc for why that method
    /// exists instead of `refresh`).
    /// After a cloud restore or timezone change, derived daily verdicts may
    /// describe a wiped store or the previous local-day boundaries. Drop them
    /// and run the launch warm-up again as if this were a fresh start. The
    /// `historyRevision` bump tells open views their fetches are stale.
    func rewarmAfterRestore() {
        activityWindowMaintenance.request(refreshHealthWindows: true)
        historyLoader.invalidate()
        hasLoadedHistory = false
        tickHistory = []
        trackCache.resetDerived()
        didWarmLiveBaseline = false
        loadHistory()
        foregroundPreparation.invalidate()
        historyRevision += 1
    }

    private func warmLiveBaseline() async {
        guard !didWarmLiveBaseline else { return }

        let cal      = Calendar.current
        let warmTimezone = cal.timeZone.identifier
        let today    = cal.startOfDay(for: Date())
        let warmDays = 14
        guard let windowStart = cal.date(byAdding: .day, value: -warmDays, to: today) else { return }
        // Half-open range: excludes `today`, per the doc above.
        let days = TrackRangeBuilder.dayStarts(from: windowStart, to: today, calendar: cal)

        // `trackCache.load()` already ran in `init`, so this is a cheap,
        // synchronous, in-memory check. It skips the background fetch
        // entirely once these days are already cached — the common case on
        // every relaunch after the first, and whenever Track has already
        // been opened this session.
        let pending = trackCache.uncachedDays(days, today: today)
        guard !pending.isEmpty else { didWarmLiveBaseline = true; return }

        // Each day's end computed up front, on the main actor, so the
        // closure handed to `Task.detached` only has to capture plain
        // `Date`s — not a `Calendar` — across the actor boundary.
        var orderedDays: [Date] = []
        var dayEnds: [Date: Date] = [:]
        for day in pending {
            guard let end = cal.dateInterval(of: .day, for: day)?.end else { continue }
            orderedDays.append(day)
            dayEnds[day] = end
        }
        guard !orderedDays.isEmpty else { return }

        let container = modelContainer
        let worker = Task.detached(priority: .utility) {
            return TrackCache.computeRollups(days: orderedDays) { day in
                try Task.checkCancellation()
                guard let end = dayEnds[day] else { return [] }
                return try HistoricalDayReader.read(container: container, from: day, until: end)
            }
        }
        let (rollups, emptyDays) = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        // A flight can change the day boundaries while this fetch runs.
        // Do not reintroduce the old zone's rollups after invalidation.
        guard !Task.isCancelled, isInForeground,
              TimeZone.autoupdatingCurrent.identifier == warmTimezone else { return }
        didWarmLiveBaseline = true
        trackCache.mergeComputed(rollups: rollups, emptyDays: emptyDays)
    }

    private func startForegroundWork() {
        // A background process can have a live tail without having loaded the
        // earlier hours. Never use that tail as the first history-read cursor.
        if hasLoadedHistory { reloadRecentHistory() }
        else { loadHistory() }
        foregroundPreparation.setForeground(true)
        foregroundDisplay.setForeground(true)
    }

    private func loadHistory() {
        historyLoader.request(after: Date().addingTimeInterval(-86_400))
    }

    /// Launch and foreground share the same background reader. A main-context
    /// fetch here used to duplicate the initial 43k-row load before first frame.
    private func reloadRecentHistory() {
        let after = tickHistory.last?.timestamp ?? Date().addingTimeInterval(-86_400)
        historyLoader.request(after: after)
    }

    /// Retry any activities that finished without a generated insight,
    /// e.g. because the device was offline when the activity ended.
    private func retryPendingInsights() {
        Task { [weak self] in
            guard let self, self.isInForeground else { return }
            let previous = self.activityWindowMaintenance.revision
            await self.activityWindowMaintenance.request().value
            guard self.isInForeground, self.activityWindowMaintenance.revision != previous else { return }
            let context = ModelContext(self.modelContainer)
            await InsightGenerator(client: self.sync.client).flushPending(context: context)
        }
    }

    // MARK: BLE → DataBuffer → MetricsEngine pipeline

    // Off-body detector: timestamp when sustained bad/absent signal began.
    private var standbyEntryGate = StandbyEntryGate()
    private var lastOffBodyEvaluationUptime: TimeInterval?

    // Accelerometer motion: worn straps always jitter a little (breathing,
    // ballistocardiogram, posture); a strap set down is dead-still. Rolling
    // window of recent per-axis samples → mean per-axis stddev = motion level.
    private var accWindow: [SIMD3<Float>] = []
    private let accWindowMax = 200
    /// Live motion level (mean per-axis stddev of recent ACC). Surfaced in the
    /// BLE sheet for calibration. nil until enough samples.
    var accMotion: Float? = nil
    /// Below this, the sensor is treated as physically still. Calibrated against
    /// the live readout: off-body on a table measures ~1.8–1.9, so 3.0 sits above
    /// that with margin and below normal worn motion.
    private let accStillnessThreshold: Float = 3.0

    // ── Off-body detection → low-power standby ────────────────────────────
    // HR, ECG and ACC callbacks advance the same dwell even without a metric
    // tick or foreground UI. Raw ECG noise must not veto a missing heartbeat
    // plus explicit off-body contact. Negative contact overrides numeric noise.
    private func evaluateOffBodyStandby(uptime: TimeInterval) {
        accMotion = computeAccMotion()
        let connected: Bool
        if case .connected = ble.state { connected = true } else { connected = false }
        let ecgLive = ble.ecgStreamLive || ble.hasFreshECGDelivery
        let rrLive = ble.rrIntervalsLive || ble.hasFreshRRDelivery
        let score = StandbyPolicy.offBodyScore(
            contact: ble.sensorContact, ecgPoor: !ecgLive, rrBad: !rrLive,
            still: accMotion.map { $0 < self.accStillnessThreshold } ?? false,
            rrLive: rrLive, ecgLive: ecgLive,
            heartbeatLive: ble.heartbeatLive || ble.hasFreshHeartbeatDelivery)
        if standbyEntryGate.shouldEnterStandby(score: score, connected: connected,
            generation: ble.recordingGeneration, uptime: uptime) {
            ble.enterStandby()
        }
    }

    private func evaluateOffBodyIfDue() {
        let uptime = ProcessInfo.processInfo.systemUptime
        if let last = lastOffBodyEvaluationUptime, uptime - last < 1 { return }
        lastOffBodyEvaluationUptime = uptime
        evaluateOffBodyStandby(uptime: uptime)
    }

    /// Mean per-axis standard deviation of the rolling ACC window — the live
    /// motion level. nil until enough samples have accumulated.
    private func computeAccMotion() -> Float? {
        let w = accWindow
        guard w.count >= 30 else { return nil }
        func std(_ vals: [Float]) -> Float {
            let m = vals.reduce(0, +) / Float(vals.count)
            let v = vals.reduce(Float(0)) { $0 + ($1 - m) * ($1 - m) } / Float(vals.count)
            return v.squareRoot()
        }
        return (std(w.map(\.x)) + std(w.map(\.y)) + std(w.map(\.z))) / 3
    }

    // MARK: - Lifecycle diagnostics

    /// Memory pressure and termination are the two ways iOS ends a background
    /// recording without the app ever seeing a disconnect. Neither was logged,
    /// so a silent night could not be told apart from a dropped strap.
    private func observeLifecycleForDiagnostics() {
        let center = NotificationCenter.default
        lifecycleObservers.append(center.addObserver(
            forName: NSNotification.Name.NSSystemTimeZoneDidChange,
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.rewarmAfterRestore()
                    self.nudgeBaseline = nil
                    self.nudgeBaselineAt = nil
                    await self.metricSync.syncIfEnabled()
                }
            })
        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main) { [weak self] _ in
                BLEDiag.log("MEMORY WARNING")
                MainActor.assumeIsolated {
                    self?.foregroundPreparation.suspendUntilNextForeground()
                    self?.dayPotential.suspendUntilNextForeground()
                    self?.diagnosticReporter?.request(.memoryWarning)
                }
            })
        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil, queue: .main) { [weak self] _ in
                BLEDiag.log("WILL TERMINATE")
                MainActor.assumeIsolated { self?.diagnosticReporter?.request(.termination) }
            })
    }

    // MARK: - Usage telemetry

    /// Buffer a usage event (foreground interval / ECG-recording wear) locally
    /// and kick an upload. No-op when cloud sync is off or the interval is empty.
    func logUsageEvent(type: String, start: Date) {
        let syncOn = UserDefaults.standard.object(forKey: "cloudSyncEnabled") as? Bool ?? true
        guard syncOn else { return }
        let durationMs = Int(Date().timeIntervalSince(start) * 1000)
        guard durationMs > 0 else { return }
        let ctx = modelContainer.mainContext
        ctx.insert(UsageEventLog(eventType: type, ts: start, durationMs: durationMs))
        try? ctx.save()
        let uploader = UsageUploader(client: sync.client, userID: userID)
        Task { await uploader.flushPending(context: ctx) }
    }

    /// Poll the strap connection ~every 5 s to record ECG-recording
    /// (connect→disconnect) intervals as usage events.
    private func startUsageTracking() {
        usageRecordingTask?.cancel()
        usageRecordingTask = Task { @MainActor [weak self] in
            var recordingStart: Date? = nil
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self else { return }
                let connected: Bool
                if case .connected = self.ble.state { connected = true } else { connected = false }
                if connected, recordingStart == nil {
                    recordingStart = Date()
                } else if !connected, let start = recordingStart {
                    self.logUsageEvent(type: "ecg_recording", start: start)
                    recordingStart = nil
                }
                // The check-in rides the same wear clock: a moment is asked
                // 10–15 minutes into a wear, and cancelled if the strap comes
                // off first.
                self.checkIns.strapPolled(connected: connected, wornSince: recordingStart,
                                          now: Date(), isForeground: self.isInForeground)
                self.evaluateOffBodyIfDue()
            }
        }
    }

    private func bindBLE() {
        ble.wearEvidenceSubject
            .sink { [weak self] in self?.evaluateOffBodyIfDue() }
            .store(in: &cancellables)
        ble.diagnosticStateSubject
            .sink { [weak self] in self?.diagnosticReporter?.sensorStateChanged() }
            .store(in: &cancellables)
        ble.diagnosticRRSubject
            .sink { [weak self] receipt in
                self?.diagnosticReporter?.receivedRR(uptime: receipt.uptime, generation: receipt.generation)
            }
            .store(in: &cancellables)
        ble.rawChunkReadySubject
            .sink { [weak self] in
                guard let self else { return }
                Task { await self.rawSync?.syncIfEnabled() }
            }
            .store(in: &cancellables)

        // Forward ECG frames to buffer
        ble.ecgSubject
            .sink { [weak self] samples in
                guard let self else { return }
                self.evaluateOffBodyIfDue()
                guard self.ble.canRecordMeasurements else { return }
                let generation = self.ble.recordingGeneration
                let uptime = self.ble.lastECGSampleUptime ?? ProcessInfo.processInfo.systemUptime
                Task { await self.dataBuffer.appendECG(samples, generation: generation, uptime: uptime) }
            }
            .store(in: &cancellables)

        // Forward ACC frames (+ keep a rolling window for off-body motion detection)
        ble.accSubject
            .sink { [weak self] xyz in
                guard let self else { return }
                self.accWindow.append(contentsOf: xyz.map {
                    SIMD3<Float>(Float($0.x), Float($0.y), Float($0.z))
                })
                if self.accWindow.count > self.accWindowMax {
                    self.accWindow.removeFirst(self.accWindow.count - self.accWindowMax)
                }
                self.evaluateOffBodyIfDue()
                guard self.ble.canRecordMeasurements else { return }
                let generation = self.ble.recordingGeneration
                let uptime = self.ble.lastACCSampleUptime ?? ProcessInfo.processInfo.systemUptime
                Task { await self.dataBuffer.appendACC(xyz: xyz, generation: generation, uptime: uptime) }
            }
            .store(in: &cancellables)

        // Forward RR intervals + BPM
        ble.hrSubject
            .sink { [weak self] frame in
                guard let self else { return }
                self.evaluateOffBodyIfDue()
                guard self.ble.canRecordMeasurements else { return }
                let generation = self.ble.recordingGeneration
                let capturedAt = self.ble.lastRRIntervalAt ?? Date()
                let uptime = self.ble.lastRRIntervalUptime ?? ProcessInfo.processInfo.systemUptime
                // HR notifications can wake the cadence even without a valid RR receipt.
                self.diagnosticReporter?.poll()
                Task {
                    let accepted = await self.dataBuffer.appendRR(frame.rrIntervalsMs,
                        generation: generation, at: capturedAt, uptime: uptime)
                    await self.dataBuffer.appendBPM(Float(frame.bpm), generation: generation)
                    if accepted, self.ble.recordingGeneration == generation {
                        self.metricSignals.continuation.yield(())
                    }
                }
            }
            .store(in: &cancellables)

        // A connection gap (unexpected drop, silent watchdog-detected drop, or BT
        // power cycling) invalidates every buffered signal: RR/ECG/ACC around the
        // gap don't represent a continuous recording, and the first RR interval(s)
        // delivered after resuming can reflect elapsed time across the gap rather
        // than a real beat-to-beat interval. Drop everything rather than let a
        // few bad samples sit in the 1200-beat HRV window for up to ~20 minutes.
        ble.connectionGapSubject
            .sink { [weak self] in
                guard let self else { return }
                self.metricSchedule.reset()
                self.diagnosticReporter?.resetRR()
                self.diagnosticReporter?.request(.state)
                self.breathTracker.reset()
                // The beats either side of a gap are not consecutive, so the
                // QT series cannot span it any more than the RR buffer can.
                self.qtTracker.reset()
                self.nudges.interrupt()
                self.lastComputedTick = nil
                let generation = self.ble.recordingGeneration
                Task { await self.dataBuffer.clear(generation: generation) }
            }
            .store(in: &cancellables)

        // ── Metrics tick ─────────────────────────────────────────────────────
        // RR notifications wake the computation path in either app state.
        // A suspended Task.sleep timer cannot create a point after iOS wakes us
        // for a Bluetooth notification; this stream can.
        metricsTask = Task { [weak self] in
            guard let self else { return }
            for await _ in self.metricSignals.stream {
                guard !Task.isCancelled else { break }
                guard self.ble.canRecordMeasurements else { continue }
                guard self.metricSchedule.acceptSensorFrame(at: Date(),
                    hasRR: self.ble.rrIntervalsLive,
                    uptime: ProcessInfo.processInfo.systemUptime) else { continue }

                let inForeground = self.isInForeground
                let generation = self.ble.recordingGeneration

                let snapshot = await self.dataBuffer.snapshot(
                    ecgLive: self.ble.ecgStreamLive,
                    accLive: self.ble.accStreamLive)
                let admittedUptime = ProcessInfo.processInfo.systemUptime
                let recordingTimezone = TimeZone.autoupdatingCurrent.identifier
                guard generation == self.ble.recordingGeneration,
                      snapshot.isUsable(recordingGeneration: generation, uptime: admittedUptime) else { continue }

                // Use lower CPU priority in background so BLE callbacks stay responsive.
                let priority: TaskPriority = inForeground ? .userInitiated : .utility
                var tick = await Task.detached(priority: priority) {
                    MetricsEngine.compute(from: snapshot)
                }.value
                let completedUptime = ProcessInfo.processInfo.systemUptime
                let connected = self.ble.canRecordMeasurements
                let disposition = MetricCompletionDisposition.decide(snapshot: snapshot,
                    generation: self.ble.recordingGeneration, connected: connected,
                    admittedUptime: admittedUptime, completedUptime: completedUptime)
                if disposition != .live,
                   self.lastMetricDelayLogUptime.map({ completedUptime - $0 >= 30 }) ?? true {
                    self.lastMetricDelayLogUptime = completedUptime
                    BLEDiag.log("METRIC_COMPUTE result=\(disposition) elapsed_seconds=\(Int(completedUptime - admittedUptime))")
                }
                guard disposition.shouldPersist else { continue }
                self.diagnosticReporter?.computed(sampleAt: tick.timestamp)

                if disposition.shouldPublishLive {
                    // The spectral pick is an observation, not the answer: track it
                    // over time so the chart shows breathing, not estimator noise.
                    // Held here rather than inside the engine because the engine is
                    // a pure per-snapshot function with no memory of the last tick.
                    let dt = Float(max(0, tick.timestamp.timeIntervalSince(self.lastBreathTickAt ?? tick.timestamp)))
                    self.lastBreathTickAt = tick.timestamp
                    tick.breathBPM = self.breathTracker.update(
                        tick.breathBPM.map { [.init(bpm: $0, confidence: tick.breathConfidence ?? 3)] } ?? [],
                        dt: dt)

                    // QT needs the waveform, not the tachogram, and more beats
                    // than one window holds — so it accumulates here rather than
                    // in the engine. Skipped when the ECG stream is dead, since
                    // delineating silence just burns CPU.
                    if !snapshot.ecg.isEmpty {
                        tick.qtvi = self.qtTracker.update(
                            ecg: snapshot.ecg,
                            fs: Float(PolarH10Profile.ecgSampleRate),
                            windowEnd: tick.timestamp)
                    } else {
                        self.qtTracker.reset()
                    }
                } else {
                    // Do not bridge live estimators across an unprocessed interval.
                    self.breathTracker.reset()
                    self.qtTracker.reset()
                    self.lastBreathTickAt = nil
                }

                MetricDelivery.deliver(tick, disposition: {
                    MetricCompletionDisposition.decide(snapshot: snapshot,
                        generation: self.ble.recordingGeneration, connected: self.ble.canRecordMeasurements,
                        admittedUptime: admittedUptime, completedUptime: ProcessInfo.processInfo.systemUptime)
                }, persist: { tick in
                    try self.persistComputedMetric(tick, timezone: recordingTimezone)
                }, saveFailed: { error in
                    self.ble.captureAudit?.recordMetricSave(success: false)
                    self.diagnosticReporter?.saveFailed(error)
                    self.recordingError = "Metric recording failed: \(error.localizedDescription)"
                }, recordHistory: { tick in
                    self.appendMetricHistory(tick, timezone: recordingTimezone)
                }, publishLive: { tick in
                    self.publishLiveMetric(tick, timezone: recordingTimezone)
                })

            }
        }

    }

    private func persistComputedMetric(_ tick: MetricsTick, timezone: String) throws {
        try MetricSampleStore.persist(HRVSample(from: tick, timezone: timezone),
            session: currentSession, context: modelContainer.mainContext)
        ble.captureAudit?.recordMetricSave(success: true)
        diagnosticReporter?.saved(sampleAt: tick.timestamp)
        metricSync.savedMetricsDidChange()
        activityWindowMaintenance.recordedSamplesDidChange(at: tick.timestamp)
        recordingError = nil
    }

    private func appendMetricHistory(_ tick: MetricsTick, timezone recordingTimezone: String) {
        // Keep the chart history current in BOTH foreground and background
        // so the charts are already up-to-date the instant the app is
        // opened — no post-foreground fetch/refill delay.
        let point = MetricsHistoryPoint(from: tick, timezone: recordingTimezone)
        self.tickHistory.append(point)
        if self.tickHistory.count > self.maxTickHistory + self.trimBatch {
            self.tickHistory.removeFirst(self.trimBatch)
        }
    }

    private func publishLiveMetric(_ tick: MetricsTick, timezone recordingTimezone: String) {
        let point = MetricsHistoryPoint(from: tick, timezone: recordingTimezone)
        // ── Live Activity: lock screen and Dynamic Island ─────────────
        // Throttled inside the controller, so this can fire every tick.
        if let hr = tick.meanBPM {
            LiveSessionController.shared.update(
                heartRate: Int(hr.rounded()),
                hrReserve: nil, zone: nil, strapLost: false)
        }

        // ── Always: shadow nudge engine (SP6 Phase 1) ─────────────────
        // Records what *would* have fired so the thresholds can be tuned
        // against real wear. Delivers nothing to the user.
        self.nudges.ingest(point, now: point.timestamp)
        self.evaluateNudgesIfDue(now: point.timestamp)
        self.detectAnchorIfDue(now: point.timestamp)
        self.recordSleepIfDue(now: point.timestamp)

        // The off-body check needs signal quality in the background
        // too. `latestTick` is foreground-only, so it used to freeze at
        // the last on-screen value the moment the app left the screen.
        self.lastComputedTick = tick
        self.backgroundTickCount += self.isInForeground ? 0 : 1
        if !self.isInForeground, self.backgroundTickCount % 10 == 1 {
            // One line every ten computed background ticks: proves the
            // loop is alive and shows exactly when it stopped.
            BLEDiag.log("BG TICK n=\(self.backgroundTickCount) ble=\(self.ble.state)")
        }

        // ── Foreground-only: live table + live cloud stream ───────────
        if self.isInForeground {
            self.latestTick = tick
            self.sync.sendTick(tick, userID: self.userID)
        }
    }

    private func runWaveformDisplay() async {
        // ── Waveform display at ~10 fps ───────────────────────────────────────
        // 100 ms (10 fps) is imperceptible for waveform scrolling and cuts
        // MainActor wakeups by 67% vs the previous 33 ms (30 fps).
        // The TimelineView inside ECG/ACC views drives its own Canvas redraws
        // independently; only the data buffer refresh rate changes here.
        // Writes go to `waveform` (separate @Observable) so invalidation is
        // scoped only to TodayLiveSection, not DayScrollView or charts.
        while !Task.isCancelled, isInForeground {
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return }
            guard !Task.isCancelled, isInForeground else { return }
            let ecg = await dataBuffer.ecgDisplay(samples: 650)
            let acc = await dataBuffer.accDisplay(samples: 600)
            let rr  = await dataBuffer.rrDisplay()
            guard !Task.isCancelled, isInForeground else { return }
            // Three synchronous assignments on MainActor — coalesced into one
            // SwiftUI render pass by the observation system.
            waveform.ecg = ecg
            waveform.acc = acc
            waveform.rr  = rr
        }
    }
}

// MARK: - Helpers

private extension Array where Element == Float {
    func average() -> Float? {
        guard !isEmpty else { return nil }
        return reduce(0, +) / Float(count)
    }
}
