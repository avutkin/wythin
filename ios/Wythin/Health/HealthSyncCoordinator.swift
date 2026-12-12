import Foundation
import Observation
import SwiftData

@MainActor @Observable final class HealthSyncCoordinator {
    static let shared = HealthSyncCoordinator()
    private(set) var enabled = false
    private(set) var cloudEnabled = false
    private(set) var isWorking = false
    private(set) var status = "Not connected"
    private(set) var lastError: String?
    private(set) var entries: [HealthEntry] = []
    private(set) var pendingCount = 0
    private(set) var lastSync: Date?
    private(set) var pendingDeletion = false
    var isInForeground = false {
        didSet {
            if oldValue && !isInForeground {
                cancelForegroundCloudWork()
                activeSync?.cancel()
                bootstrapTask?.cancel()
                presentationReads.values.forEach { $0.cancel() }
                followup?.cancel()
                cloudFollowup?.cancel()
            }
        }
    }
    var available: Bool { source.available }

    @ObservationIgnored private let foregroundBudget: Duration
    @ObservationIgnored private let backgroundBudget: Duration
    @ObservationIgnored private let source: any HealthSource
    @ObservationIgnored private var store: HealthRepository?
    @ObservationIgnored private var opening: Task<HealthRepository, Error>?
    @ObservationIgnored private var activityMaintenance: ActivityWindowMaintenance?
    @ObservationIgnored private var injectedCloud: (any HealthCloudTransport)?
    @ObservationIgnored private let credentials: any HealthCredentialStorage
    @ObservationIgnored private var cloudDrainTask: Task<Void, Never>?
    @ObservationIgnored private var sampleLoadTasks: [UUID: Task<[HealthSample], Never>] = [:]
    @ObservationIgnored private var followup: Task<Void, Never>?
    @ObservationIgnored private var observersStarted = false
    @ObservationIgnored private var loadingSamples = Set<UUID>()
    @ObservationIgnored private var syncWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var queuedImportOnly = true
    @ObservationIgnored private var cloudFollowup: Task<Void, Never>?
    @ObservationIgnored private var cloudRequested = false
    @ObservationIgnored private var activeSync: Task<Void, Never>?
    @ObservationIgnored private var bootstrapTask: Task<Void, Never>?
    @ObservationIgnored private var bootstrapped = false
    @ObservationIgnored private var presentationGeneration: UInt64 = 0
    @ObservationIgnored private var presentationReads: [UUID: Task<[HealthEntry], Error>] = [:]
    @ObservationIgnored private var lastBackgroundPass: ContinuousClock.Instant?


    init(source: any HealthSource = HealthKitSource(), repository: HealthRepository? = nil, cloud: (any HealthCloudTransport)? = nil, credentialStore: any HealthCredentialStorage = HealthCredentialStore(), foregroundBudget: Duration = .seconds(12), backgroundBudget: Duration = .seconds(2)) {
        self.foregroundBudget = foregroundBudget; self.backgroundBudget = backgroundBudget
        self.source = source; store = repository; injectedCloud = cloud; credentials = credentialStore
    }

    var serverURL: URL {
        URL(string: UserDefaults.standard.string(forKey: "serverURL") ?? "") ?? URL(string: "https://api.77.42.73.250.sslip.io")!
    }
    private func repository() async throws -> HealthRepository {
        if let store { return store }
        if opening == nil { opening = Task.detached { try HealthRepository() } }
        do {
            let result = try await opening!.value; store = result; opening = nil; return result
        } catch { opening = nil; throw error }
    }
    func attach(activityMaintenance: ActivityWindowMaintenance) {
        self.activityMaintenance = activityMaintenance
        scheduleBootstrap()
    }
    /// Called by didFinishLaunching, before any Settings view has appeared.
    func installObserversAtLaunch() {
        if UserDefaults.standard.bool(forKey: "health.integrationEnabled") { startObservers() }
        scheduleBootstrap()
    }
    private func startObservers() {
        guard !observersStarted else { return }; observersStarted = true
        source.startObserving { [weak self] in
            // Observer completion waits for durable local work, never for the network.
            await self?.synchronize(importOnly: true)
        }
    }
    private func scheduleBootstrap() {
        guard !bootstrapped, bootstrapTask == nil else { return }
        bootstrapTask = Task { [weak self] in
            guard let self else { return }
            defer { self.bootstrapTask = nil }
            await self.bootstrap()
        }
    }
    private func bootstrap() async {
        do {
            let repo = try await repository(), s = try await repo.state()
            enabled = s.enabled; cloudEnabled = s.cloudConsent
            if s.enabled { startObservers() }
            bootstrapped = true
            try await refreshView(repo)
            await synchronize()
        } catch is CancellationError {
            // Foreground presentation is deferred until the next scene activation.
        } catch { lastError = "Apple Health storage could not be opened. Your existing history is unchanged." }
    }
    func connect() async {
        guard available else { lastError = "Apple Health is unavailable on this device."; return }
        do {
            let repo = try await repository()
            guard !(try await repo.state()).pendingPurge else { lastError = "Finish the pending cloud deletion before reconnecting."; return }
            try await source.requestAuthorization()
            try await repo.setEnabled(true)
            UserDefaults.standard.set(true, forKey: "health.integrationEnabled")
            enabled = true; lastError = nil; startObservers()
            await synchronize()
        } catch { lastError = "The Apple Health connection could not be completed. Try again from this screen." }
    }
    func disconnect() async {
        do {
            let repo = try await repository(); try await repo.setEnabled(false)
            source.stopObserving(); observersStarted = false; followup?.cancel()
            UserDefaults.standard.set(false, forKey: "health.integrationEnabled")
            enabled = false; status = "Disconnected · saved history remains"
        } catch { lastError = "Could not save the connection setting." }
    }
    func setCloudEnabled(_ on: Bool) async {
        do {
            let repo = try await repository(), old = try await repo.state()
            if on, let previous = old.cloudServer, previous != serverURL.absoluteString, old.connectionId != nil {
                lastError = "Delete or finish syncing the existing Health archive before changing its server."; return
            }
            try await repo.setCloudConsent(on, server: serverURL.absoluteString); cloudEnabled = on
            if on { await synchronize() }
            else { await drainCloud(repo) }
        } catch { lastError = "The cloud setting is saved locally. The server update will be retried when available." }
    }
    func synchronize(importOnly: Bool = false) async {
        if isWorking {
            // A notification can arrive after its type was queried. Complete it only
            // after another durable delta pass, rather than silently losing it.
            queuedImportOnly = queuedImportOnly && importOnly
            await withCheckedContinuation { syncWaiters.append($0) }
            return
        }
        // HealthKit can deliver one callback for each observed type. Anchors
        // remain durable when a burst is deferred, so the next foreground pass
        // catches up without keeping the recording process CPU-bound.
        if !isInForeground {
            let now = ContinuousClock.now
            if let lastBackgroundPass, lastBackgroundPass.duration(to: now) < .seconds(30) { return }
            lastBackgroundPass = now
        }
        isWorking = true
        defer {
            isWorking = false
            if !syncWaiters.isEmpty {
                let waiters = syncWaiters, onlyImport = queuedImportOnly
                syncWaiters = []; queuedImportOnly = true
                Task {
                    await self.synchronize(importOnly: onlyImport)
                    waiters.forEach { $0.resume() }
                }
            }
        }
        let foreground = isInForeground
        let deadline = ContinuousClock.now.advanced(by: foreground ? foregroundBudget : backgroundBudget)
        let work = Task { await self.performSynchronization(importOnly: importOnly, foreground: foreground, deadline: deadline) }
        activeSync = work
        // Cancel the HealthKit query itself, not only the subsequent database loop.
        // Foreground uses a scheduling budget between indivisible source pages;
        // a large series must be committed whole and stays cancellable on lock.
        let timeout: Task<Void, Never>? = foreground ? nil : Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            work.cancel()
        }
        await work.value
        timeout?.cancel()
        activeSync = nil
    }

    private func performSynchronization(importOnly: Bool, foreground: Bool, deadline: ContinuousClock.Instant) async {
        let budget = foreground ? nil : HealthWorkBudget(deadline: deadline)
        do {
            try Task.checkCancellation()
            try budget?.check()
            let repo = try await repository(), initial = try await repo.state()
            enabled = initial.enabled; cloudEnabled = initial.cloudConsent
            if initial.pendingPurge {
                if !importOnly { await drainCloud(repo) }
                try await refreshView(repo); return
            }
            guard initial.enabled else { try await refreshView(repo); return }
            status = initial.historyComplete ? "Checking for updates…" : "Importing available history…"
            lastError = nil
            let metrics = HealthMetric.allCases
            let taskCount = metrics.count + 3
            let startIndex = max(0, initial.importTaskCursor ?? 0) % taskCount
            var moreWork = startIndex > 0
            let contextIndex = metrics.count + 1, analysisIndex = metrics.count + 2
            // Reserve the next task before querying. A slow or interrupted type
            // cannot starve later types, even across process restarts. Source
            // anchors remain untouched until each complete page is committed.
            for _ in startIndex..<taskCount {
                try Task.checkCancellation()
                if ContinuousClock.now >= deadline { moreWork = true; break }
                let current = try await repo.state()
                guard current.enabled, !current.pendingPurge, current.connectionEpoch == initial.connectionEpoch else { return }
                let index = try await repo.reserveImportTask(count: metrics.count + 3)
                if index == 0 {
                    let page = try await source.workoutPage(anchor: current.anchors["workouts"])
                    try await repo.applyWorkouts(page, expectedEpoch: initial.connectionEpoch, budget: budget)
                    moreWork = moreWork || page.hasMore
                } else if index < contextIndex {
                    let metric = metrics[index - 1]
                    let delta = try await source.samplePage(metric: metric, anchor: current.anchors[metric.rawValue])
                    try await repo.applySamples(delta, metric: metric, expectedEpoch: initial.connectionEpoch, budget: budget)
                    moreWork = moreWork || delta.hasMore
                } else if index == contextIndex, foreground {
                    let pending = try await repo.entries().filter { !$0.deleted && !$0.contextPending.isEmpty }
                    var completedContextJobs = 0
                    contextLoop: for entry in pending {
                        for metric in entry.contextPending {
                            try Task.checkCancellation()
                            if completedContextJobs > 0 && ContinuousClock.now >= deadline { moreWork = true; break contextLoop }
                            let latest = try await repo.state()
                            guard latest.enabled, !latest.pendingPurge, latest.connectionEpoch == initial.connectionEpoch else { return }
                            let samples = try await source.samples(metric: metric, start: entry.workout.startedAt.addingTimeInterval(-300), end: entry.workout.endedAt.addingTimeInterval(600))
                            try await repo.applySamples(HealthSamplePage(samples: samples, deletedIDs: [], nextAnchor: nil, hasMore: false), metric: metric, updateAnchor: false, expectedEpoch: initial.connectionEpoch, completingContext: entry.workout.id)
                            completedContextJobs += 1
                        }
                    }
                } else if index == analysisIndex, foreground {
                    let remaining = try await repo.refreshAnalyses(limit: 1)
                    moreWork = moreWork || remaining
                }
            }
            try Task.checkCancellation()
            try budget?.check()
            try await repo.markSynced()
            try await refreshView(repo, budget: budget)
            status = !isInForeground ? "Saved updates · history will finish when opened" : entries.filter({ !$0.deleted }).isEmpty ? "No accessible workouts yet. Check the data selected in Health." : (moreWork ? "Importing available history…" : "Up to date")
            if isInForeground {
                if importOnly { scheduleCloud(repo, after: 0.25) }
                else { await drainCloud(repo) }
            }
            if moreWork && isInForeground { scheduleImportFollowup() }
        } catch is CancellationError {
            status = "Saved updates · history pending"
            if isInForeground && !Task.isCancelled { scheduleImportFollowup() }
        } catch {
            lastError = "Apple Health could not be read right now. Unlock your iPhone and try again. Saved data will be retried."
            status = "Waiting to retry"
        }
    }

    private func scheduleImportFollowup() {
        followup?.cancel()
        followup = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let self, self.isInForeground else { return }
            await self.synchronize()
        }
    }

    func deleteImportedData() async {
        do {
            let repo = try await repository(); try await repo.beginPurge()
            HealthActivityLinks().removeAll()
            source.stopObserving(); observersStarted = false; followup?.cancel()
            UserDefaults.standard.set(false, forKey: "health.integrationEnabled")
            enabled = false; cloudEnabled = false
            try await refreshView(repo); await drainCloud(repo)
        } catch { lastError = "Deletion is not complete. Reopen this screen to retry." }
    }
    /// General "delete my cloud data" also deletes this independent namespace.
    /// A durable pending delete retains the credential while offline.
    func deleteForGeneralDataRemoval() async throws {
        let repo = try await repository()
        try await repo.beginPurge(retainingLocal: true)
        try await refreshView(repo); await drainCloud(repo)
        if try await repo.state().pendingPurge { throw HealthStoreError.connectionMissing }
    }
    func hide(_ id: UUID) async {
        do { let repo = try await repository(); try await repo.hideWorkout(id); try await refreshView(repo); await drainCloud(repo) }
        catch { lastError = "Could not remove this imported workout." }
    }
    func annotate(_ id: UUID, title: String?, notes: String?) async {
        do { let repo = try await repository(); try await repo.annotate(id, title: title, notes: notes); lastError = nil; try await refreshView(repo); await drainCloud(repo) }
        catch HealthStoreError.annotationTooLong { lastError = "Use at most 200 characters for the title and 10,000 for notes. Nothing was saved." }
        catch { lastError = "Could not save the workout note." }
    }
    private func cancelForegroundCloudWork() {
        cloudDrainTask?.cancel()
        for load in sampleLoadTasks.values { load.cancel() }
    }

    func samples(for workout: HealthWorkout) async -> [HealthSample] {
        guard isInForeground, !Task.isCancelled else { return [] }
        let job = UUID()
        let load = Task { await loadSamples(for: workout, job: job) }
        sampleLoadTasks[job] = load
        defer { sampleLoadTasks[job] = nil }
        return await withTaskCancellationHandler {
            await load.value
        } onCancel: {
            load.cancel()
        }
    }

    private func loadSamples(for workout: HealthWorkout, job: UUID) async -> [HealthSample] {
        var repo: HealthRepository?
        do {
            let store = try await repository(); repo = store
            try Task.checkCancellation()
            let local = try await store.samples(for: workout)
            try Task.checkCancellation()
            guard local.isEmpty, !loadingSamples.contains(workout.id) else { return local }
            let state = try await store.state()
            guard canTransfer(state), !loadingSamples.contains(workout.id),
                  let url = state.cloudServer.flatMap(URL.init(string:)), let identity = try credentials.load(server: url) else { return local }
            loadingSamples.insert(workout.id)
            defer { loadingSamples.remove(workout.id) }
            func canRestoreDetails() async throws -> Bool {
                try Task.checkCancellation()
                let current = try await store.state()
                return canTransfer(current) && current.connectionEpoch == state.connectionEpoch
                    && current.connectionId == state.connectionId && current.localGeneration == state.localGeneration
            }
            var cursor: String?, complete = true
            repeat {
                guard try await canRestoreDetails() else { break }
                let page = try await cloud(url).detail(externalId: workout.id, credential: identity.credential, cursor: cursor)
                guard try await canRestoreDetails() else { break }
                let valid = try await store.stageCloudSamples(page.samples, job: job)
                complete = complete && valid
                cursor = page.nextSamplesCursor
                if cursor == nil && complete { try await store.publishCloudSamples(job: job, workoutId: workout.id, epoch: state.connectionEpoch, generation: state.localGeneration, connectionId: state.connectionId) }
            } while cursor != nil
            try await store.discardCloudSamples(job: job)
            return try await store.samples(for: workout)
        } catch {
            if let repo { try? await repo.discardCloudSamples(job: job) }
            if isInForeground, !Task.isCancelled, !(error is CancellationError) {
                lastError = "Measurements could not be restored yet. Reopen this activity when online."
            }
            return []
        }
    }
    private func cloud(_ url: URL) -> any HealthCloudTransport { injectedCloud ?? HealthCloudClient(baseURL: url) }

    private func drainCloud(_ repo: HealthRepository) async {
        guard isInForeground, !Task.isCancelled else { return }
        guard cloudDrainTask == nil else { cloudRequested = true; return }
        let work = Task { await performCloudDrain(repo) }
        cloudDrainTask = work
        await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        cloudDrainTask = nil
        if cloudRequested {
            cloudRequested = false
            scheduleCloud(repo, after: 0.25)
        }
    }

    private func performCloudDrain(_ repo: HealthRepository) async {
        do {
            var s = try await repo.state()
            try Task.checkCancellation()
            let url = s.cloudServer.flatMap(URL.init(string:)) ?? serverURL
            if s.pendingPurge {
                if let credential = try credentials.load(server: url) {
                    let epoch = try await cloud(url).purge(epoch: s.connectionEpoch, credential: credential.credential)
                    try await repo.finishPurge(epoch: epoch)
                    try credentials.remove(server: url)
                } else {
                    guard s.connectionId == nil else { throw HealthStoreError.connectionMissing }
                    try await repo.finishPurge(epoch: s.connectionEpoch + 1)
                }
                pendingDeletion = false; status = "Imported data deleted"; lastError = nil; return
            }
            if s.pausePending, let connection = s.connectionId, let identity = try credentials.load(server: url) {
                try await cloud(url).pause(connectionId: connection, credential: identity.credential)
                try await repo.completeCloudPause()
                s = try await repo.state()
            }
            guard canTransfer(s), !s.cloudAuthBlocked else { return }
            if let retryAfter = s.retryAfter, retryAfter > .now { return }
            var identity = try credentials.load(server: url)
            if identity == nil {
                var created = try await cloud(url).enroll()
                created.streamId = s.streamId
                try credentials.save(created, server: url); identity = created
            }
            guard let identity else { return }
            if let streamId = identity.streamId { try await repo.adoptWriterStream(streamId) }
            s = try await repo.state()
            guard canTransfer(s) else { return }
            let connection = try await cloud(url).connect(streamId: s.streamId, credential: identity.credential)
            try await repo.bindConnection(id: connection.connectionId, epoch: connection.connectionEpoch, expectedSequence: connection.expectedSequence)
            s = try await repo.state()
            guard canTransfer(s) else { return }
            try await repo.reconcileDeferredWorkouts()
            s = try await repo.state()
            guard canTransfer(s) else { return }
            let page = try await cloud(url).restore(cursor: s.restoreCursor, credential: identity.credential)
            guard canTransfer(try await repo.state()) else { return }
            try await repo.mergeRestored(page.items, cursor: page.nextCursor, expectedEpoch: s.connectionEpoch)
            // Finish authoritative restore first: it can contain tombstones or saved
            // annotations for workouts just reimported after a reinstall.
            if page.hasMore { try await refreshView(repo); scheduleCloud(repo, after: 0.25); return }
            var sentAny = false
            for _ in 0..<8 {
                guard canTransfer(try await repo.state()) else { return }
                guard let data = try await repo.prepareBatch() else { break }
                guard canTransfer(try await repo.state()) else { return }
                let ack = try await cloud(url).send(batch: data, credential: identity.credential)
                try await repo.acknowledge(batchId: ack.batchId, sequence: ack.sequence, epoch: ack.connectionEpoch, serverRevision: ack.serverRevision)
                sentAny = true
            }
            s = try await repo.state()
            guard canTransfer(s) else { return }
            try await refreshView(repo)
            if sentAny || pendingCount > 0 { scheduleCloud(repo, after: 0.25) }
        } catch {
            guard isInForeground, !Task.isCancelled, !(error is CancellationError) else { return }
            let s = try? await repo.state()
            guard isInForeground, !Task.isCancelled else { return }
            if let error = error as? HealthCloudError, [401, 403].contains(error.status) {
                try? await repo.blockCloudAuthentication()
                guard isInForeground, !Task.isCancelled else { return }
                lastError = "Health cloud access was rejected. Uploading is paused; your local data remains saved."
                return
            }
            let delay = min(3600.0, pow(2, Double(min(s?.retryCount ?? 0, 8))) * 5) + Double.random(in: 0...3)
            let serverDelay = (error as? HealthCloudError)?.retryAfter ?? 0
            try? await repo.scheduleRetry(after: max(delay, serverDelay))
            guard isInForeground, !Task.isCancelled else { return }
            scheduleCloud(repo, after: max(delay, serverDelay))
            lastError = s?.pendingPurge == true ? "Deleted from this iPhone. Cloud deletion is pending; reconnect to finish." : "Saved on this iPhone. Cloud sync will retry when available."
        }
    }
    private func scheduleCloud(_ repo: HealthRepository, after delay: TimeInterval) {
        guard isInForeground else { return }
        cloudFollowup?.cancel()
        cloudFollowup = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.cloudFollowup = nil
            await self.drainCloud(repo)
        }
    }
    private func canTransfer(_ state: HealthLocalState) -> Bool {
        isInForeground && !Task.isCancelled && state.enabled && state.cloudConsent && !state.pendingPurge && state.cloudServer == serverURL.absoluteString &&
        (UserDefaults.standard.object(forKey: "cloudSyncEnabled") as? Bool ?? true)
    }
    private func refreshView(_ repo: HealthRepository, budget: HealthWorkBudget? = nil) async throws {
        try Task.checkCancellation()
        presentationGeneration &+= 1
        let generation = presentationGeneration
        presentationReads.values.forEach { $0.cancel() }
        let count = try await repo.pendingCount(), s = try await repo.state()
        guard generation == presentationGeneration else { return }
        pendingCount = count
        enabled = s.enabled; cloudEnabled = s.cloudConsent; lastSync = s.lastSuccess; pendingDeletion = s.pendingPurge
        if s.pendingPurge { status = "Cloud deletion pending" }
        guard isInForeground else { return }
        try budget?.check()
        let id = UUID()
        let read = Task { try await repo.entries(budget: budget) }
        presentationReads[id] = read
        defer { presentationReads[id] = nil }
        let updated: [HealthEntry]
        do {
            updated = try await withTaskCancellationHandler {
                try await read.value
            } onCancel: { read.cancel() }
        } catch {
            // A newer hide/edit/delete refresh owns presentation now. Its
            // superseded read is not a failure of the already-saved mutation.
            guard generation == presentationGeneration, isInForeground else { return }
            throw error
        }
        try Task.checkCancellation()
        guard generation == presentationGeneration, isInForeground else { return }
        entries = updated
        if let activityMaintenance { try await activityMaintenance.projectHealthActivities(updated) }
    }
}
