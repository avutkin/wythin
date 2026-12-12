import Foundation
import SwiftData
import XCTest
@testable import Wythin

/// These tests exercise request consent while the simulator app is unsigned.
/// Keychain capability itself is verified on the signed-device checklist.
private final class HealthConsentCredentials: HealthCredentialStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var identity: HealthEnrollment?
    func load(server: URL) throws -> HealthEnrollment? { lock.withLock { identity } }
    func save(_ enrollment: HealthEnrollment, server: URL) throws { lock.withLock { identity = enrollment } }
    func remove(server: URL) throws { lock.withLock { identity = nil } }
}

private actor HealthConsentRequestGate {
    private let entered: XCTestExpectation
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(entered: XCTestExpectation) { self.entered = entered }

    func wait() async {
        entered.fulfill()
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private final class HealthConsentEmptySource: HealthSource, Sendable {
    let available = true
    func requestAuthorization() async throws {}
    func workoutPage(anchor: Data?) async throws -> HealthWorkoutPage {
        HealthWorkoutPage(workouts: [], deletedIDs: [], nextAnchor: Data([1]), hasMore: false)
    }
    func samplePage(metric: HealthMetric, anchor: Data?) async throws -> HealthSamplePage {
        HealthSamplePage(samples: [], deletedIDs: [], nextAnchor: Data([1]), hasMore: false)
    }
    func samples(metric: HealthMetric, start: Date, end: Date) async throws -> [HealthSample] { [] }
    func startObserving(onChange: @escaping @Sendable () async -> Void) {}
    func stopObserving() {}
}

private actor HealthConsentCloud: HealthCloudTransport {
    struct Calls: Sendable {
        var enrollments = 0
        var connections = 0
        var restores = 0
        var batchSizes: [Int] = []
    }
    private enum UnexpectedRequest: Error { case detail, purge, pause }
    private let connectionID = UUID()
    private let connectGate: HealthConsentRequestGate?
    private let firstSendGate: HealthConsentRequestGate?
    private let restoreGate: HealthConsentRequestGate?
    private let detailPages: [Data]
    private let secondDetailGate: HealthConsentRequestGate?
    private var calls = Calls()

    init(connectGate: HealthConsentRequestGate? = nil, firstSendGate: HealthConsentRequestGate? = nil,
         restoreGate: HealthConsentRequestGate? = nil, detailPages: [Data] = [],
         secondDetailGate: HealthConsentRequestGate? = nil) {
        self.connectGate = connectGate
        self.firstSendGate = firstSendGate
        self.restoreGate = restoreGate
        self.detailPages = detailPages
        self.secondDetailGate = secondDetailGate
    }

    func recordedCalls() -> Calls { calls }

    func enroll() async throws -> HealthEnrollment {
        calls.enrollments += 1
        return HealthEnrollment(installationId: UUID(), credential: "synthetic-health-consent-test-secret")
    }

    func connect(streamId: UUID, credential: String) async throws -> HealthConnectionResponse {
        calls.connections += 1
        if let connectGate { await connectGate.wait() }
        return HealthConnectionResponse(connectionId: connectionID, connectionEpoch: 1,
                                        expectedSequence: calls.batchSizes.count + 1)
    }

    func restore(cursor: String?, credential: String) async throws -> HealthRestorePage {
        calls.restores += 1
        if let restoreGate { await restoreGate.wait() }
        return HealthRestorePage(items: [], nextCursor: "saved-watermark", hasMore: false)
    }

    func send(batch: Data, credential: String) async throws -> HealthBatchAck {
        struct Envelope: Decodable {
            struct Change: Decodable { var operationId: UUID }
            var batchId: UUID
            var sequence: Int
            var connectionEpoch: Int
            var changes: [Change]
        }
        let envelope = try HealthCoding.decode(Envelope.self, from: batch)
        calls.batchSizes.append(envelope.changes.count)
        if calls.batchSizes.count == 1, let firstSendGate { await firstSendGate.wait() }
        return HealthBatchAck(batchId: envelope.batchId, sequence: envelope.sequence,
                              connectionEpoch: envelope.connectionEpoch, serverRevision: envelope.sequence)
    }

    func detail(externalId: UUID, credential: String, cursor: String?) async throws -> HealthRestoreDetail {
        guard detailPages.count == 2 else { throw UnexpectedRequest.detail }
        if cursor == nil {
            return HealthRestoreDetail(item: Data("{}".utf8), samples: [detailPages[0]], nextSamplesCursor: "second-page")
        }
        guard cursor == "second-page" else { throw UnexpectedRequest.detail }
        if let secondDetailGate { await secondDetailGate.wait() }
        return HealthRestoreDetail(item: Data("{}".utf8), samples: [detailPages[1]])
    }
    func purge(epoch: Int, credential: String) async throws -> Int { throw UnexpectedRequest.purge }
    func pause(connectionId: UUID, credential: String) async throws { throw UnexpectedRequest.pause }
}

final class HealthCloudConsentTests: XCTestCase {
    @MainActor
    func testTurningOffGlobalCloudDuringConnectPreventsRestoreAndUpload() async throws {
        try await withCloudEnvironment { server, repository in
            let workout = Self.workout()
            try await repository.applyWorkouts(HealthWorkoutPage(
                workouts: [workout], deletedIDs: [], nextAnchor: nil, hasMore: false))
            let entered = self.expectation(description: "Connection request is waiting")
            let gate = HealthConsentRequestGate(entered: entered)
            let cloud = HealthConsentCloud(connectGate: gate)
            let credentials = HealthConsentCredentials()
            let service = HealthSyncCoordinator(source: HealthConsentEmptySource(), repository: repository, cloud: cloud, credentialStore: credentials)
            service.isInForeground = true
            let synchronization = Task { await service.synchronize() }

            // The real coordinator enrolls and persists its secret before connect.
            // A timeout fails rather than hanging if that prerequisite fails.
            await self.fulfillment(of: [entered], timeout: 10)
            UserDefaults.standard.set(false, forKey: "cloudSyncEnabled")
            await gate.release()
            await synchronization.value

            let calls = await cloud.recordedCalls()
            XCTAssertEqual(calls.enrollments, 1)
            XCTAssertEqual(calls.connections, 1)
            XCTAssertEqual(calls.restores, 0, "Consent must be checked after the awaited connection response")
            XCTAssertTrue(calls.batchSizes.isEmpty)
            XCTAssertNotNil(try credentials.load(server: server))
            XCTAssertNil(service.lastError)
            let pending = try await repository.pendingCount()
            XCTAssertGreaterThan(pending, 0, "Turning off cloud must preserve the queued local workout")
        }
    }

    @MainActor
    func testTurningOffGlobalCloudDuringFirstUploadLeavesNextBatchQueued() async throws {
        try await withCloudEnvironment { _, repository in
            let workout = Self.workout()
            try await repository.applyWorkouts(HealthWorkoutPage(
                workouts: [workout], deletedIDs: [], nextAnchor: nil, hasMore: false))
            // One workout plus separate note revisions guarantees more than the
            // 200-change batch bound without hundreds of context-query jobs.
            for index in 0..<201 {
                try await repository.annotate(workout.id, title: nil, notes: "Saved note revision \(index)")
            }
            let initialPending = try await repository.pendingCount()
            XCTAssertGreaterThan(initialPending, 200)
            let entered = self.expectation(description: "First upload is waiting")
            let gate = HealthConsentRequestGate(entered: entered)
            let cloud = HealthConsentCloud(firstSendGate: gate)
            let service = HealthSyncCoordinator(source: HealthConsentEmptySource(), repository: repository, cloud: cloud, credentialStore: HealthConsentCredentials())
            service.isInForeground = true
            let synchronization = Task { await service.synchronize() }

            await self.fulfillment(of: [entered], timeout: 10)
            let pendingAtFirstSend = try await repository.pendingCount()
            UserDefaults.standard.set(false, forKey: "cloudSyncEnabled")
            await gate.release()
            await synchronization.value

            let calls = await cloud.recordedCalls()
            XCTAssertEqual(calls.restores, 1)
            XCTAssertEqual(calls.batchSizes, [200], "No second upload may begin after global consent is withdrawn")
            XCTAssertNil(service.lastError)
            let pending = try await repository.pendingCount()
            XCTAssertEqual(pending, pendingAtFirstSend - 200, "Only the already-sent batch may be acknowledged")
            XCTAssertGreaterThan(pending, 0)
            let state = try await repository.state()
            XCTAssertEqual(state.nextSequence, 2)
        }
    }

    @MainActor
    func testAcknowledgesAcceptedUploadWhenAppLeavesForeground() async throws {
        try await withCloudEnvironment { _, repository in
            let workout = Self.workout()
            try await repository.applyWorkouts(.init(workouts: [workout], deletedIDs: [], nextAnchor: nil, hasMore: false))
            try await repository.annotate(workout.id, title: "Local revision", notes: nil)
            let entered = self.expectation(description: "Server is accepting the upload")
            let gate = HealthConsentRequestGate(entered: entered)
            let cloud = HealthConsentCloud(firstSendGate: gate)
            let service = HealthSyncCoordinator(source: HealthConsentEmptySource(), repository: repository, cloud: cloud, credentialStore: HealthConsentCredentials())
            service.isInForeground = true
            let synchronization = Task { await service.synchronize() }

            await self.fulfillment(of: [entered], timeout: 10)
            let sentCalls = await cloud.recordedCalls()
            let pendingAtFirstSend = try await repository.pendingCount()
            let sentCount = try XCTUnwrap(sentCalls.batchSizes.first)
            let serverItem = try JSONSerialization.data(withJSONObject: [
                "external_id": workout.id.uuidString,
                "server_revision": 10,
                "workout": JSONSerialization.jsonObject(with: HealthCoding.encode(workout)),
                "annotation": ["title": "Newer server revision"]
            ])
            try await repository.mergeRestored([serverItem], cursor: "saved-watermark")
            service.isInForeground = false
            await gate.release()
            await synchronization.value

            let state = try await repository.state()
            let pending = try await repository.pendingCount()
            let calls = await cloud.recordedCalls()
            XCTAssertEqual(calls.batchSizes, [sentCount])
            XCTAssertEqual(pending, pendingAtFirstSend - sentCount)
            XCTAssertEqual(state.nextSequence, 2)
            XCTAssertNil(state.frozenBatch)
            XCTAssertNil(state.retryAfter)
            XCTAssertNil(service.lastError)
            let lockedEntry = try await repository.entry(workout.id)
            XCTAssertEqual(lockedEntry?.title, "Local revision", "Restored records wait for foreground reconciliation")

            service.isInForeground = true
            await service.synchronize()
            let reconciledEntry = try await repository.entry(workout.id)
            XCTAssertEqual(reconciledEntry?.title, "Newer server revision")
        }
    }

    @MainActor
    func testLockAbandonsArchiveRestoreStartedByAnAnnotation() async throws {
        try await withCloudEnvironment { server, repository in
            let workout = Self.workout()
            try await repository.applyWorkouts(.init(workouts: [workout], deletedIDs: [], nextAnchor: nil, hasMore: false))
            let entered = self.expectation(description: "Archive restore from annotation is waiting")
            let gate = HealthConsentRequestGate(entered: entered)
            let cloud = HealthConsentCloud(restoreGate: gate)
            let credentials = HealthConsentCredentials()
            try credentials.save(.init(installationId: UUID(), credential: "synthetic-test-credential"), server: server)
            let service = HealthSyncCoordinator(source: HealthConsentEmptySource(), repository: repository, cloud: cloud, credentialStore: credentials)
            service.isInForeground = true
            let annotation = Task { await service.annotate(workout.id, title: nil, notes: "Saved before lock") }

            await self.fulfillment(of: [entered], timeout: 10)
            service.isInForeground = false
            await gate.release()
            await annotation.value

            let state = try await repository.state()
            let entry = try await repository.entry(workout.id)
            let calls = await cloud.recordedCalls()
            XCTAssertEqual(entry?.notes, "Saved before lock")
            XCTAssertNil(state.restoreCursor)
            XCTAssertNil(state.frozenBatch)
            XCTAssertEqual(state.retryCount, 0)
            XCTAssertTrue(calls.batchSizes.isEmpty)
            XCTAssertNil(service.lastError)
        }
    }

    @MainActor
    func testCancelingDetailDownloadDiscardsAlreadyStagedPage() async throws {
        try await assertInterruptedDetailDownload { _, read in read.cancel() }
    }

    @MainActor
    func testLockAbandonsDetailDownloadAndDiscardsAlreadyStagedPage() async throws {
        try await assertInterruptedDetailDownload { service, _ in service.isInForeground = false }
    }

    @MainActor
    private func assertInterruptedDetailDownload(
        _ interrupt: (HealthSyncCoordinator, Task<[HealthSample], Never>) -> Void
    ) async throws {
        try await withCloudEnvironment { server, repository in
            let workout = Self.workout()
            try await repository.applyWorkouts(.init(workouts: [workout], deletedIDs: [], nextAnchor: nil, hasMore: false))
            let entered = self.expectation(description: "Second detail page is waiting after the first was staged")
            let gate = HealthConsentRequestGate(entered: entered)
            let detailPages = try [80.0, 81.0].map { value in
                let sample = HealthSample(id: UUID(), metric: .heartRate, value: value,
                    startedAt: workout.startedAt, endedAt: workout.startedAt, source: workout.source,
                    workoutIds: [workout.id])
                var wire = try XCTUnwrap(JSONSerialization.jsonObject(with: HealthCoding.encode(sample)) as? [String: Any])
                wire["external_id"] = wire.removeValue(forKey: "id")
                return try JSONSerialization.data(withJSONObject: wire)
            }
            let cloud = HealthConsentCloud(detailPages: detailPages, secondDetailGate: gate)
            let enrollment = try await cloud.enroll()
            let credentials = HealthConsentCredentials()
            try credentials.save(enrollment, server: server)
            let state = try await repository.state()
            let connection = try await cloud.connect(streamId: state.streamId, credential: enrollment.credential)
            try await repository.bindConnection(id: connection.connectionId, epoch: connection.connectionEpoch,
                                                expectedSequence: connection.expectedSequence)
            let frozen = try await repository.prepareBatch()
            let ack = try await cloud.send(batch: XCTUnwrap(frozen), credential: enrollment.credential)
            try await repository.acknowledge(batchId: ack.batchId, sequence: ack.sequence, epoch: ack.connectionEpoch,
                                             serverRevision: ack.serverRevision)

            let service = HealthSyncCoordinator(source: HealthConsentEmptySource(), repository: repository, cloud: cloud, credentialStore: credentials)
            service.isInForeground = true
            let read = Task { await service.samples(for: workout) }
            await self.fulfillment(of: [entered], timeout: 10)
            XCTAssertEqual(try Self.stagingCount(repository), 1)
            interrupt(service, read)
            await gate.release()
            let restored = await read.value

            let samples = try await repository.samples(for: workout)
            XCTAssertTrue(restored.isEmpty)
            XCTAssertTrue(samples.isEmpty)
            XCTAssertEqual(try Self.stagingCount(repository), 0)
            XCTAssertNil(service.lastError)
        }
    }

    @MainActor
    private static func stagingCount(_ repository: HealthRepository) throws -> Int {
        let context = ModelContext(repository.modelContainer)
        return try context.fetchCount(FetchDescriptor<HealthStoredObject>(predicate: #Predicate { $0.kind == "restore" }))
    }

    @MainActor
    private func withCloudEnvironment(_ body: (URL, HealthRepository) async throws -> Void) async throws {
        let defaults = UserDefaults.standard
        // The test host has a local-only server argument so automatic app
        // telemetry cannot reach production. This test deliberately changes
        // servers; temporarily release just that override and restore it.
        let oldArguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var arguments = oldArguments
        arguments.removeValue(forKey: "serverURL")
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        let oldServer = defaults.object(forKey: "serverURL")
        let oldCloud = defaults.object(forKey: "cloudSyncEnabled")
        let server = URL(string: "https://health-consent-\(UUID().uuidString.lowercased()).example.test")!
        defaults.set(server.absoluteString, forKey: "serverURL")
        defaults.set(true, forKey: "cloudSyncEnabled")
        defer {
            try? HealthCredentialStore().remove(server: server)
            defaults.set(oldServer, forKey: "serverURL")
            defaults.set(oldCloud, forKey: "cloudSyncEnabled")
            defaults.setVolatileDomain(oldArguments, forName: UserDefaults.argumentDomain)
        }
        let repository = try HealthRepository(inMemory: true)
        try await repository.setEnabled(true)
        try await repository.setCloudConsent(true, server: server.absoluteString)
        try await body(server, repository)
    }

    private static func workout() -> HealthWorkout {
        HealthWorkout(id: UUID(), activityCode: 37, activityName: "Running",
                      startedAt: Date(timeIntervalSince1970: 10_000),
                      endedAt: Date(timeIntervalSince1970: 10_600), activeDurationSeconds: 600,
                      source: HealthSourceInfo(bundleIdentifier: "test.synthetic", name: "Synthetic watch"))
    }
}
