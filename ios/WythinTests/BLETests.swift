import XCTest
import UIKit
import CoreBluetooth
@testable import Wythin

/// BLE packet parser tests — run on simulator or device.
final class BLETests: XCTestCase {
    func testRemovedStrapWithContinuousPlausibleBeatsReachesStandby() {
        var gate = StandbyEntryGate()
        var entered = false
        for second in 0...5 {
            let score = StandbyPolicy.offBodyScore(contact: false, ecgPoor: false,
                rrBad: false, still: true, rrLive: true, ecgLive: true, heartbeatLive: true)
            entered = gate.shouldEnterStandby(score: score, connected: true,
                generation: 1, uptime: 100 + Double(second))
            if second < 5 { XCTAssertFalse(entered) }
        }
        XCTAssertTrue(entered, "A removed H10 can emit plausible beats indefinitely")
    }

    func testHourOfPlausibleOffBodyNoiseCannotResumeRecording() {
        var gate = StandbyResumeGate()
        var resumes = 0
        for second in 0..<3600 {
            if gate.step(contact: false, bpm: 70, rrIntervalsMs: [857],
                         secondsInStandby: Double(second)) { resumes += 1 }
        }
        XCTAssertEqual(resumes, 0)
        XCTAssertTrue(gate.step(contact: true, bpm: 70, rrIntervalsMs: [857],
                                secondsInStandby: 3600))
    }

    func testExplicitOffBodyCannotDisplayGoodSignalFromPlausibleNoise() {
        XCTAssertTrue(SkinContactPolicy.isOffBody(contact: false, rrLive: true,
            heartbeatLive: true, inStandby: false))
    }

    func testContactLossCannotDisappearBehindAQueuedRestoration() {
        let source = NSObject()
        let health = BLEReceiptHealth()
        health.bind([.rr, .heartbeat], source: ObjectIdentifier(source), since: 100)
        health.receivedContact(true, source: ObjectIdentifier(source), uptime: 100)
        let worn = health.measurementReceipt(at: 100)
        let initialEpoch = health.contactLossEpoch
        health.receivedContact(false, source: ObjectIdentifier(source), uptime: 101)
        let offBody = health.measurementReceipt(at: 101)
        health.receivedContact(true, source: ObjectIdentifier(source), uptime: 102)
        XCTAssertNotEqual(health.contactLossEpoch, initialEpoch, "Restoration cannot erase the loss before MainActor handles it")
        XCTAssertFalse(health.acceptsMeasurement(worn, at: 102))
        XCTAssertFalse(health.acceptsMeasurement(offBody, at: 102), "Off-body packets cannot be relabeled as worn at processing time")
        XCTAssertTrue(health.acceptsMeasurement(health.measurementReceipt(at: 102), at: 102))
    }

    func testFreshNegativeAfterContactExpiryCreatesAnotherLossEpoch() {
        let source = NSObject()
        let health = BLEReceiptHealth()
        health.bind([.rr], source: ObjectIdentifier(source), since: 100)
        health.receivedContact(false, source: ObjectIdentifier(source), uptime: 101)
        let epoch = health.contactLossEpoch
        health.receivedContact(false, source: ObjectIdentifier(source), uptime: 106)
        health.receivedContact(true, source: ObjectIdentifier(source), uptime: 107)
        XCTAssertGreaterThan(health.contactLossEpoch, epoch)
    }

    func testQueuedPositiveContactCannotResumePastNewerNegativeOrExpiry() {
        let source = NSObject()
        let health = BLEReceiptHealth()
        health.bind([.rr], source: ObjectIdentifier(source), since: 100)
        health.setRecordingPaused(true)
        health.receivedContact(true, source: ObjectIdentifier(source), uptime: 101)
        health.receivedContact(false, source: ObjectIdentifier(source), uptime: 102)
        XCTAssertFalse(health.canResume(receivedUptime: 101, at: 103))
        health.receivedContact(true, source: ObjectIdentifier(source), uptime: 104)
        XCTAssertFalse(health.canResume(receivedUptime: 104, at: 108))
        XCTAssertTrue(health.canResume(receivedUptime: 104, at: 105))
    }

    func testReceiptContactRejectsPendingMeasurementsAndFencesReplacedSources() {
        let old = NSObject(), source = NSObject()
        let health = BLEReceiptHealth()
        health.bind([.rr, .heartbeat], source: ObjectIdentifier(source), since: 100)
        health.receivedContact(false, source: ObjectIdentifier(old), uptime: 101)
        XCTAssertTrue(health.allowsMeasurement(at: 102))
        health.receivedContact(false, source: ObjectIdentifier(source), uptime: 101)
        health.received(.rr, source: ObjectIdentifier(source), uptime: 102)
        health.received(.heartbeat, source: ObjectIdentifier(source), uptime: 102)
        XCTAssertFalse(health.allowsMeasurement(at: 102), "Numeric packet liveness cannot admit off-body data")
        health.receivedContact(true, source: ObjectIdentifier(source), uptime: 100)
        XCTAssertFalse(health.allowsMeasurement(at: 102), "Older contact cannot reopen admission")
        XCTAssertTrue(health.allowsMeasurement(at: 105), "Expired negative contact is unknown")
        health.setRecordingPaused(true)
        health.receivedContact(true, source: ObjectIdentifier(source), uptime: 106)
        XCTAssertFalse(health.allowsMeasurement(at: 106), "Standby must wait for the main-actor resume decision")
        health.setRecordingPaused(false)
        XCTAssertTrue(health.allowsMeasurement(at: 106))
        health.receivedContact(false, source: ObjectIdentifier(source), uptime: 107)
        health.clear()
        XCTAssertTrue(health.allowsMeasurement(at: 108), "A previous connection cannot suppress the next one")
    }

    @MainActor
    func testContactLossInvalidatesPendingMetricAndClearsRealScope() async {
        let buffer = DataBuffer()
        let now = ProcessInfo.processInfo.systemUptime
        await buffer.appendRR([857, 860, 854], generation: 0, uptime: now)
        let snapshot = await buffer.snapshot()
        // Keep the publisher assertions in one MainActor turn: a simulator's
        // real CBCentralManager asynchronously reports unsupported Bluetooth.
        let ble = BLEService()
        ble.state = .connected(name: "Polar H10")
        let scope = StreamScope(ble: ble)
        let generation = ble.recordingGeneration
        ble.ecgSubject.send([1, 2, 3])
        XCTAssertFalse(scope.ecg.isEmpty)
        XCTAssertTrue(ble.canRecordMeasurements)
        ble.observeSensorContact(SensorContactObservation(contact: false, uptime: now))
        XCTAssertFalse(ble.canRecordMeasurements)
        XCTAssertTrue(scope.ecg.isEmpty)
        XCTAssertEqual(ble.recordingGeneration, generation + 1)
        XCTAssertFalse(MetricCompletionDisposition.decide(snapshot: snapshot,
            generation: ble.recordingGeneration, connected: true,
            admittedUptime: now, completedUptime: now + 1).shouldPersist)
        ble.ecgSubject.send([9])
        XCTAssertTrue(scope.ecg.isEmpty)
        ble.observeSensorContact(SensorContactObservation(contact: false, uptime: now))
        XCTAssertEqual(ble.recordingGeneration, generation + 1, "Repeated off-body packets must not repeatedly reset buffers")
        ble.observeSensorContact(SensorContactObservation(contact: true, uptime: now))
        XCTAssertTrue(ble.canRecordMeasurements)
        ble.ecgSubject.send([4])
        XCTAssertEqual(scope.ecg, [4])
    }

    @MainActor
    func testExpiredNegativeContactDoesNotInvalidateCurrentRecording() {
        let ble = BLEService()
        ble.state = .connected(name: "Polar H10")
        let generation = ble.recordingGeneration
        ble.observeSensorContact(SensorContactObservation(contact: false,
            uptime: ProcessInfo.processInfo.systemUptime - 10))
        XCTAssertTrue(ble.canRecordMeasurements)
        XCTAssertEqual(ble.recordingGeneration, generation)
    }

    func testRRReceiptGapStartsANewWindowAndDropsTheBoundaryInterval() async {
        let buffer = DataBuffer()
        await buffer.appendRR([800, 810, 790], uptime: 100)
        await buffer.appendBPM(75)
        // ECG may keep flowing while RR disappears. The first resumed interval
        // may span the outage even though it passes the 300...2000 ms gate.
        await buffer.appendRR([1800, 820, 830], uptime: 108)
        let snapshot = await buffer.snapshot()
        XCTAssertEqual(snapshot.rr, [820, 830])
        XCTAssertTrue(snapshot.bpm.isEmpty)
    }

    func testSingleBeatAfterRRGapIsWarmupRatherThanACompleteWindow() async {
        let buffer = DataBuffer()
        await buffer.appendRR([800, 810, 790], uptime: 100)
        let first = await buffer.appendRR([1800], uptime: 108)
        XCTAssertFalse(first)
        let next = await buffer.appendRR([820], uptime: 109)
        XCTAssertTrue(next)
        let snapshot = await buffer.snapshot()
        XCTAssertEqual(snapshot.rr, [820])
    }

    func testGarminCannotBeIdentifiedFromAdvertisedCachedOrVerifiedName() {
        for name in ["HRM-Pro Plus", "Garmin HRM-Pro Plus", "HRM-Pro Plus:123456",
                     "HRM-Pro+ 123456", " hrm-pro plus ", "HRM-Pro Plus 12AB34"] {
            XCTAssertNil(ChestStrapConnectionPolicy.name(peripheralName: name), name)
            XCTAssertNil(ChestStrapConnectionPolicy.name(peripheralName: "Polar H10 ABC123",
                         advertisedName: name), name)
            XCTAssertNil(ChestStrapConnectionPolicy.name(peripheralName: nil,
                         verifiedName: name), name)
        }
    }

    func testSavedGarminIsRemovedOnUpgradeBeforeRecoveryStarts() throws {
        let suite = "BLETests.RemoveGarmin.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = UUID()
        // Data written by builds 162/163, including a deliberately paused link.
        defaults.set(id.uuidString, forKey: "wythin.polar.uuid")
        defaults.set(["id": id.uuidString, "name": "HRM-Pro Plus"],
                     forKey: "wythin.polar.verifiedIdentity")
        defaults.set(false, forKey: "wythin.polar.autoConnectEnabled")
        let pairing = ChestStrapPairing(defaults: defaults)
        XCTAssertNil(pairing.savedID)
        XCTAssertNil(defaults.object(forKey: "wythin.polar.verifiedIdentity"))
        XCTAssertNil(pairing.name(for: id, peripheralName: nil))
        XCTAssertFalse(pairing.autoConnectEnabled)
        XCTAssertFalse(BLEDiscoverySession(autoConnectID: pairing.savedID).isRecovering)
        XCTAssertFalse(pairing.remember(id: id, name: "HRM-Pro Plus"))
        let polarID = UUID()
        XCTAssertTrue(pairing.remember(id: polarID, name: "Polar H10 ABC123"))
        XCTAssertEqual(ChestStrapPairing(defaults: defaults).savedID, polarID)
    }

    func testPickerShowsAllPolarsAndNeverSelectsLegacyGarmin() {
        let garmin = BLEDevice(id: UUID(), name: "HRM-Pro Plus", rssi: -20)
        let mine = BLEDevice(id: UUID(), name: "Polar H10 ABC123", rssi: -80)
        let other = BLEDevice(id: UUID(), name: "Polar H10 DEF456", rssi: -30)
        var discovery = BLEDiscoverySession()
        discovery.start(devices: [garmin, mine])
        XCTAssertEqual(discovery.devices, [mine])
        XCTAssertNil(discovery.receive(garmin, connectionState: .scanning, savedID: garmin.id))
        XCTAssertNil(discovery.receive(other, connectionState: .scanning, savedID: mine.id))
        XCTAssertEqual(discovery.receive(mine, connectionState: .scanning, savedID: mine.id), mine)
        XCTAssertNil(discovery.receive(garmin, connectionState: .connected(name: mine.name), savedID: mine.id))
        XCTAssertEqual(Set(discovery.devices.map(\.id)), Set([mine.id, other.id]))
        XCTAssertTrue(discovery.isScanning)
    }

    @MainActor
    func testManualGarminSelectionCannotResumeAnExplicitDisconnect() {
        let ble = BLEService()
        ble.disconnect()
        let state = ble.state
        ble.connectToDevice(BLEDevice(id: UUID(), name: "HRM-Pro Plus", rssi: -30))
        XCTAssertTrue(ble.userDisconnected)
        XCTAssertEqual(ble.state, state)
        XCTAssertEqual(ble.lastError, "Only Polar H10 is supported.")
    }

    func testRestoredScannerCanReceiveSavedStrapBeforeAnyPickerOrSceneCallback() {
        let mine = BLEDevice(id: UUID(), name: "Polar H10 ABC123", rssi: -80)
        let other = BLEDevice(id: UUID(), name: "Polar H10 DEF456", rssi: -30)
        var restored = BLEDiscoverySession(autoConnectID: mine.id, autoConnectEnabled: true)
        XCTAssertFalse(restored.isScanning)
        XCTAssertTrue(restored.isRecovering)
        XCTAssertNil(restored.receive(other, connectionState: .idle, savedID: mine.id))
        XCTAssertEqual(restored.receive(mine, connectionState: .idle, savedID: mine.id)?.id, mine.id)
        var paused = BLEDiscoverySession(autoConnectID: mine.id, autoConnectEnabled: false)
        XCTAssertNil(paused.receive(mine, connectionState: .idle, savedID: mine.id))
        XCTAssertFalse(BLEDiscoverySession(autoConnectID: nil, autoConnectEnabled: true).isRecovering)
    }

    func testAutoConnectIntentSurvivesRelaunchAndExplicitStop() throws {
        let suite = "recording-intent-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pairing = ChestStrapPairing(defaults: defaults)
        let id = UUID()
        pairing.remember(id: id, name: "Polar H10 ABC123")
        XCTAssertTrue(ChestStrapPairing(defaults: defaults).autoConnectEnabled,
                      "Existing installations must resume their saved strap")
        pairing.setAutoConnectEnabled(false)
        XCTAssertFalse(ChestStrapPairing(defaults: defaults).autoConnectEnabled)
        XCTAssertEqual(ChestStrapPairing(defaults: defaults).savedID, id)
        pairing.setAutoConnectEnabled(true)
        XCTAssertTrue(ChestStrapPairing(defaults: defaults).autoConnectEnabled)
    }

    func testSavedStrapIsRecoveredAfterPickerTimeoutWithoutSelectingAnotherStrap() {
        var discovery = BLEDiscoverySession()
        let mine = BLEDevice(id: UUID(), name: "Polar H10 ABC123", rssi: -80)
        let other = BLEDevice(id: UUID(), name: "Polar H10 DEF456", rssi: -30)
        discovery.start(devices: [])
        discovery.setRecoveryEnabled(true)
        discovery.stop()
        XCTAssertFalse(discovery.isScanning, "The visible picker may finish")
        XCTAssertNil(discovery.receive(other, connectionState: .idle, savedID: mine.id))
        XCTAssertEqual(discovery.receive(mine, connectionState: .idle, savedID: mine.id)?.id, mine.id)
        XCTAssertTrue(discovery.devices.isEmpty, "Recovery does not grow the hidden picker list")
        discovery.setRecoveryEnabled(false)
        XCTAssertNil(discovery.receive(mine, connectionState: .idle, savedID: mine.id),
                     "Explicit stop must ignore late advertisements")
    }

    func testBackgroundScanUsesServicesAndRecoveryOutlivesPicker() {
        XCTAssertEqual(BLEScanMode.resolve(picker: true, recovery: false, foreground: true), .picker)
        XCTAssertEqual(BLEScanMode.resolve(picker: true, recovery: true, foreground: false), .recovery)
        XCTAssertEqual(BLEScanMode.resolve(picker: false, recovery: true, foreground: true), .recovery)
        XCTAssertEqual(BLEScanMode.resolve(picker: false, recovery: false, foreground: false), .stopped)
        XCTAssertEqual(BLEScanMode.recovery.services,
                       [PolarH10Profile.heartRateService, PolarH10Profile.pmdService])
        XCTAssertNil(BLEScanMode.picker.services)
    }

    func testStandardHeartRatePacketFeedsHRVWhilePMDIsUnavailable() async throws {
        // Standard HRS packet with energy expended, optional contact absent,
        // two RR values (1/1024 s), and 16-bit BPM. No proprietary PMD data.
        let frame = try XCTUnwrap(PolarH10Profile.parseHRFrame(
            Data([0x19, 60, 0, 5, 0, 0x00, 0x04, 0x20, 0x04])))
        XCTAssertEqual(frame.bpm, 60)
        XCTAssertEqual(frame.rrIntervalsMs, [1000, 1031])
        XCTAssertNil(frame.contact)
        let buffer = DataBuffer()
        for _ in 0..<40 { await buffer.appendRR(frame.rrIntervalsMs) }
        await buffer.appendBPM(Float(frame.bpm))
        let snapshot = await buffer.snapshot(ecgLive: false, accLive: false)
        let tick = MetricsEngine.compute(from: snapshot)
        XCTAssertEqual(tick.meanBPM, 60)
        XCTAssertNotNil(tick.rmssd)
        XCTAssertNotNil(tick.sdnn)
        XCTAssertNil(tick.ecgQuality)
        XCTAssertNil(tick.motion)
        XCTAssertNil(tick.bodyPosition)
        XCTAssertNil(tick.coherenceScore)
        XCTAssertNil(tick.cbi)
    }

    private let recoveryStart = Date(timeIntervalSince1970: 10_000)

    func testOptionalBatteryDiscoveryFailureDoesNotRetryOrDisconnectTheHeartRateLink() {
        for retries in 0...5 {
            XCTAssertEqual(DiscoveryRetryPolicy.decide(retriesUsed: retries, optionalService: true),
                           .ignoreOptionalService)
        }
        XCTAssertEqual(DiscoveryRetryPolicy.decide(retriesUsed: 0), .retry)
        XCTAssertEqual(DiscoveryRetryPolicy.decide(retriesUsed: 2), .giveUpAndReconnect)
    }

    func testHealthyRRWithoutContactOrPMDKeepsRecordingAlive() throws {
        var recovery = RRStreamRecovery()
        recovery.beginConnection(at: recoveryStart)
        let frame = try XCTUnwrap(PolarH10Profile.parseHRFrame(Data([0x10, 60, 0, 4])))
        for second in 1...120 {
            XCTAssertEqual(recovery.receivedHeartRate(frame,
                at: recoveryStart.addingTimeInterval(Double(second)),
                inStandby: false, ecgLive: false), .wait)
            XCTAssertEqual(StandbyPolicy.offBodyScore(contact: frame.contact,
                ecgPoor: true, rrBad: false, still: false,
                rrLive: true, ecgLive: false, heartbeatLive: true), 0)
        }
    }

    func testInvalidOnlyRRDoesNotResetMissingBeatRecovery() {
        var recovery = RRStreamRecovery()
        recovery.beginConnection(at: recoveryStart)
        let invalid = HRFrame(bpm: 60, rrIntervalsMs: [0, 299, 2001], contact: true)
        XCTAssertEqual(recovery.receivedHeartRate(invalid,
            at: recoveryStart.addingTimeInterval(15), inStandby: false, ecgLive: true),
            .refreshHeartRate)
        XCTAssertEqual(recovery.receivedHeartRate(invalid,
            at: recoveryStart.addingTimeInterval(25), inStandby: false, ecgLive: true),
            .reconnect)
    }

    func testMixedRRWithAValidBeatStopsEscalation() {
        var recovery = RRStreamRecovery()
        recovery.beginConnection(at: recoveryStart)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(15)), .refreshHeartRate)
        let mixed = HRFrame(bpm: 60, rrIntervalsMs: [299, 1000, 2001], contact: true)
        XCTAssertEqual(recovery.receivedHeartRate(mixed,
            at: recoveryStart.addingTimeInterval(20), inStandby: false, ecgLive: true), .wait)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(25)), .wait)
    }

    func testDelayedOlderRRDoesNotMoveTheHealthyClockBackwards() {
        var recovery = RRStreamRecovery()
        recovery.beginConnection(at: recoveryStart)
        let frame = HRFrame(bpm: 60, rrIntervalsMs: [1000], contact: true)
        XCTAssertEqual(recovery.receivedHeartRate(frame,
            at: recoveryStart.addingTimeInterval(20), inStandby: false, ecgLive: true), .wait)
        XCTAssertEqual(recovery.receivedHeartRate(frame,
            at: recoveryStart.addingTimeInterval(1), inStandby: false, ecgLive: true), .wait)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(32)), .wait)
    }

    func testECGOnlyStallIsRepairedWhileACCAndRRRemainLive() {
        let action = PMDWatchdogPolicy.decide(
            isConnected: true, inStandby: false, ecgFlowing: false, rrFlowing: true,
            timeSinceLastACCSample: 0, timeSinceLastRetry: nil,
            retriesUsed: 0, stallThreshold: 5, retryGap: 5, maxRetries: 3, slowRetryGap: 60)
        XCTAssertEqual(action, .retryECGStart,
            "Repair ECG without restarting healthy ACC or disconnecting RR")
    }

    func testECGRetryBudgetSurvivesHealthyACCEventsAndDropsToSlowCadence() {
        var recovery = PMDStreamRecovery()
        recovery.begin(at: recoveryStart)
        for second in 0...80 {
            let now = recoveryStart.addingTimeInterval(Double(second))
            recovery.received(.acc, at: now)
            let action = recovery.evaluate(at: now, isConnected: true, inStandby: false, rrFlowing: true)
            let expected: PMDWatchdogPolicy.Action
            switch second {
            case 5, 10, 15: expected = .retryECGStart
            case 75: expected = .slowRetryECG
            default: expected = .keepWaiting
            }
            XCTAssertEqual(action, expected, "second \(second)")
        }
        recovery.received(.ecg, at: recoveryStart.addingTimeInterval(81))
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(81),
            isConnected: true, inStandby: false, rrFlowing: true), .keepWaiting)
        recovery.received(.acc, at: recoveryStart.addingTimeInterval(86))
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(86),
            isConnected: true, inStandby: false, rrFlowing: true), .retryECGStart)
    }

    func testIndependentPMDRecoverySelectsOnlyTheDueStream() {
        var recovery = PMDStreamRecovery()
        recovery.begin(at: recoveryStart)
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(5),
            isConnected: true, inStandby: false, rrFlowing: true), .retryBothPMD)
        recovery.received(.ecg, at: recoveryStart.addingTimeInterval(10))
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(10),
            isConnected: true, inStandby: false, rrFlowing: true), .retryACCStart)
        recovery.received(.acc, at: recoveryStart.addingTimeInterval(15))
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(15),
            isConnected: true, inStandby: false, rrFlowing: true), .retryECGStart)
    }

    func testPMDGraceDoesNotInventSamplesAndStandbyOrStopOwnsSilence() {
        var recovery = PMDStreamRecovery()
        recovery.begin(at: recoveryStart)
        XCTAssertNil(recovery.lastSampleAt(.ecg))
        XCTAssertNil(recovery.lastSampleAt(.acc))
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(4),
            isConnected: true, inStandby: false, rrFlowing: true), .keepWaiting)
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(20),
            isConnected: true, inStandby: true, rrFlowing: true), .keepWaiting)
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(20),
            isConnected: false, inStandby: false, rrFlowing: true), .keepWaiting)
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(20),
            isConnected: true, inStandby: false, rrFlowing: false), .keepWaiting)
        recovery.end()
        recovery.received(.ecg, at: recoveryStart.addingTimeInterval(21))
        XCTAssertNil(recovery.lastSampleAt(.ecg))
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(100),
            isConnected: true, inStandby: false, rrFlowing: true), .keepWaiting)
    }

    func testPMDArrivalUptimeFollowsOnlyAcceptedSamplesAndResetsWithSession() {
        var recovery = PMDStreamRecovery()
        recovery.begin(at: recoveryStart)
        XCTAssertTrue(recovery.received(.ecg, at: recoveryStart.addingTimeInterval(5), uptime: 105))
        XCTAssertTrue(recovery.received(.acc, at: recoveryStart.addingTimeInterval(6), uptime: 106))
        XCTAssertFalse(recovery.received(.ecg, at: recoveryStart.addingTimeInterval(4), uptime: 104))
        XCTAssertEqual(recovery.lastSampleUptime(.ecg), 105)
        XCTAssertEqual(recovery.lastSampleUptime(.acc), 106)
        recovery.extendStartupGrace(at: recoveryStart.addingTimeInterval(7))
        XCTAssertEqual(recovery.lastSampleUptime(.ecg), 105)
        recovery.end()
        XCTAssertNil(recovery.lastSampleUptime(.ecg))
        XCTAssertNil(recovery.lastSampleUptime(.acc))
    }

    func testSettingsStartupGracePreservesActualSamplesAndRejectsOldForwarding() {
        var recovery = PMDStreamRecovery()
        recovery.begin(at: recoveryStart)
        XCTAssertTrue(recovery.received(.ecg, at: recoveryStart.addingTimeInterval(1)))
        recovery.extendStartupGrace(at: recoveryStart.addingTimeInterval(8))
        XCTAssertEqual(recovery.lastSampleAt(.ecg), recoveryStart.addingTimeInterval(1))
        XCTAssertFalse(recovery.received(.ecg, at: recoveryStart))
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(12),
            isConnected: true, inStandby: false, rrFlowing: true), .keepWaiting)
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(13),
            isConnected: true, inStandby: false, rrFlowing: true), .retryBothPMD)
    }

    func testOlderHRCallbackIsRejectedBeforeItCanBeForwardedAsFresh() {
        var recovery = RRStreamRecovery()
        recovery.beginConnection(at: recoveryStart)
        let frame = HRFrame(bpm: 60, rrIntervalsMs: [1000], contact: true)
        _ = recovery.receivedHeartRate(frame, at: recoveryStart.addingTimeInterval(5),
                                      inStandby: false, ecgLive: true)
        XCTAssertFalse(recovery.acceptsHeartRate(at: recoveryStart.addingTimeInterval(4)))
        XCTAssertTrue(recovery.acceptsHeartRate(at: recoveryStart.addingTimeInterval(6)))
        recovery.endConnection()
        XCTAssertFalse(recovery.acceptsHeartRate(at: recoveryStart.addingTimeInterval(7)))
    }

    func testOldPMDSamplesCannotRefreshANewSessionOrMoveClocksBackwards() {
        var recovery = PMDStreamRecovery()
        recovery.begin(at: recoveryStart.addingTimeInterval(10))
        recovery.received(.ecg, at: recoveryStart.addingTimeInterval(9))
        XCTAssertNil(recovery.lastSampleAt(.ecg))
        recovery.received(.ecg, at: recoveryStart.addingTimeInterval(20))
        recovery.received(.ecg, at: recoveryStart.addingTimeInterval(11))
        XCTAssertEqual(recovery.lastSampleAt(.ecg), recoveryStart.addingTimeInterval(20))
    }

    func testPMDRepairRemainsBoundedAcross48HoursOfBackgroundEvents() {
        var recovery = PMDStreamRecovery()
        recovery.begin(at: recoveryStart)
        var retrySeconds: [Int] = []
        for second in 0...172_800 {
            let now = recoveryStart.addingTimeInterval(Double(second))
            recovery.received(.acc, at: now)
            let action = recovery.evaluate(at: now, isConnected: true, inStandby: false, rrFlowing: true)
            if action != .keepWaiting {
                XCTAssertTrue(action == .retryECGStart || action == .slowRetryECG)
                retrySeconds.append(second)
            }
        }
        XCTAssertEqual(Array(retrySeconds.prefix(5)), [5, 10, 15, 75, 135])
        XCTAssertEqual(retrySeconds.count, 2882)
        XCTAssertEqual(retrySeconds.last, 172_755)
    }

    func testPMDCommandsWaitForTheirMatchingResponse() {
        var commands = PMDCommandQueue()
        commands.replacePending(with: [PolarH10Profile.cmdECGStart, PolarH10Profile.cmdACCStart])
        let ecg = commands.next(at: recoveryStart)
        XCTAssertEqual(ecg?.data, PolarH10Profile.cmdECGStart)
        XCTAssertNil(commands.next(at: recoveryStart.addingTimeInterval(0.25)))
        XCTAssertNil(commands.complete(opCode: 2, measurement: 2, at: recoveryStart.addingTimeInterval(1)))
        XCTAssertNil(commands.complete(opCode: 2, measurement: 0, at: recoveryStart.addingTimeInterval(-1)))
        XCTAssertEqual(commands.complete(opCode: 2, measurement: 0,
            at: recoveryStart.addingTimeInterval(1)), ecg)
        XCTAssertEqual(commands.next(at: recoveryStart.addingTimeInterval(1))?.data, PolarH10Profile.cmdACCStart)
    }

    func testStandbyDropsQueuedStartsAndSerializesStopBehindInFlightWork() {
        var commands = PMDCommandQueue()
        commands.replacePending(with: [PolarH10Profile.cmdECGStart, PolarH10Profile.cmdACCStart])
        let old = commands.next(at: recoveryStart)!
        commands.replacePending(with: [PolarH10Profile.cmdECGStop, PolarH10Profile.cmdACCStop])
        XCTAssertNil(commands.next(at: recoveryStart.addingTimeInterval(1)))
        let late = commands.complete(opCode: 2, measurement: 0, at: recoveryStart.addingTimeInterval(2))
        XCTAssertEqual(late?.generation, old.generation)
        XCTAssertNotEqual(late?.generation, commands.generation)
        XCTAssertEqual(commands.next(at: recoveryStart.addingTimeInterval(2))?.data, PolarH10Profile.cmdECGStop)
        commands.reset()
        XCTAssertNil(commands.complete(opCode: 3, measurement: 0, at: recoveryStart.addingTimeInterval(3)))
        XCTAssertNil(commands.next(at: recoveryStart.addingTimeInterval(4)))
    }

    func testLostPMDResponseTimesOutOnceAndDoesNotStrandTheNextCommand() {
        var commands = PMDCommandQueue()
        commands.replacePending(with: [PolarH10Profile.cmdGetECGSettings, PolarH10Profile.cmdGetACCSettings])
        let first = commands.next(at: recoveryStart)
        XCTAssertNil(commands.expire(at: recoveryStart.addingTimeInterval(3)))
        XCTAssertEqual(commands.expire(at: recoveryStart.addingTimeInterval(4)), first)
        XCTAssertNil(commands.expire(at: recoveryStart.addingTimeInterval(8)))
        XCTAssertEqual(commands.next(at: recoveryStart.addingTimeInterval(8))?.data, PolarH10Profile.cmdGetACCSettings)
        XCTAssertNil(commands.complete(opCode: 1, measurement: 0, at: recoveryStart.addingTimeInterval(9)))
    }

    func testRecoveryCancellationReconcilesLostCallbackWithoutStealingIOSConnect() {
        var recovery = BLEConnectionRecovery()
        recovery.cancellationRequested(at: recoveryStart)
        XCTAssertEqual(recovery.reconcileCancellation(linkState: .connected,
            at: recoveryStart.addingTimeInterval(7)), .wait)
        XCTAssertEqual(recovery.reconcileCancellation(linkState: .disconnecting,
            at: recoveryStart.addingTimeInterval(8)), .retryCancellation)
        XCTAssertEqual(recovery.reconcileCancellation(linkState: .disconnected,
            at: recoveryStart.addingTimeInterval(9)), .rearm)
        XCTAssertEqual(recovery.reconcileCancellation(linkState: .connecting,
            at: recoveryStart.addingTimeInterval(10)), .waitForSystem)
        recovery.clearPendingRequest()
        XCTAssertEqual(recovery.reconcileCancellation(linkState: .disconnected,
            at: recoveryStart.addingTimeInterval(100)), .wait)
    }

    func testRecoveryCancellationRetriesSlowlyAfterFastBudget() {
        var recovery = BLEConnectionRecovery()
        recovery.cancellationRequested(at: recoveryStart)
        var retries: [Int] = []
        for second in 1...150 {
            if recovery.reconcileCancellation(linkState: .disconnecting,
                at: recoveryStart.addingTimeInterval(Double(second))) == .retryCancellation {
                retries.append(second)
            }
        }
        XCTAssertEqual(retries, [8, 16, 24, 84, 144])
    }

    func testWallClockMovingBackAfterTenHoursDoesNotRejectFreshRRorHideAGap() {
        var recovery = RRStreamRecovery()
        recovery.beginConnection(at: recoveryStart, uptime: 100)
        let frame = HRFrame(bpm: 60, rrIntervalsMs: [1000], contact: true)
        let afterTenHours = recoveryStart.addingTimeInterval(36_000)
        _ = recovery.receivedHeartRate(frame, at: afterTenHours, uptime: 36_100,
                                      inStandby: false, ecgLive: true)
        let clockMovedBack = afterTenHours.addingTimeInterval(-3600)
        XCTAssertTrue(recovery.acceptsHeartRate(at: clockMovedBack, uptime: 36_101))
        XCTAssertEqual(recovery.receivedHeartRate(frame, at: clockMovedBack, uptime: 36_101,
            inStandby: false, ecgLive: true), .wait)
        XCTAssertFalse(recovery.acceptsHeartRate(at: afterTenHours, uptime: 36_099))
        XCTAssertEqual(recovery.receivedPacket(at: clockMovedBack.addingTimeInterval(15),
            uptime: 36_116), .refreshHeartRate)
        XCTAssertEqual(recovery.receivedPacket(at: clockMovedBack.addingTimeInterval(25),
            uptime: 36_126), .reconnect)
    }

    func testWallClockMovingBackPreservesPMDMetadataAndMonotonicRecovery() {
        var recovery = PMDStreamRecovery()
        recovery.begin(at: recoveryStart, uptime: 100)
        let afterTenHours = recoveryStart.addingTimeInterval(36_000)
        recovery.received(.ecg, at: afterTenHours, uptime: 36_100)
        recovery.received(.acc, at: afterTenHours, uptime: 36_100)
        let clockMovedBack = afterTenHours.addingTimeInterval(-3600)
        XCTAssertTrue(recovery.received(.ecg, at: clockMovedBack, uptime: 36_101))
        XCTAssertTrue(recovery.received(.acc, at: clockMovedBack, uptime: 36_101))
        XCTAssertEqual(recovery.lastSampleAt(.ecg), clockMovedBack,
            "Expose the actual wall timestamp, never an uptime disguised as a physiological date")
        XCTAssertEqual(recovery.lastSampleUptime(.ecg), 36_101)
        XCTAssertEqual(recovery.evaluate(at: clockMovedBack, uptime: 36_101,
            isConnected: true, inStandby: false, rrFlowing: true), .keepWaiting)
        recovery.received(.acc, at: clockMovedBack.addingTimeInterval(5), uptime: 36_106)
        XCTAssertEqual(recovery.evaluate(at: clockMovedBack.addingTimeInterval(5), uptime: 36_106,
            isConnected: true, inStandby: false, rrFlowing: true), .retryECGStart)
    }

    func testWallClockMovingBackDoesNotStrandCommandOrCancellationDeadlines() {
        let afterTenHours = recoveryStart.addingTimeInterval(36_000)
        let clockMovedBack = afterTenHours.addingTimeInterval(-3600)
        var commands = PMDCommandQueue()
        commands.replacePending(with: [PolarH10Profile.cmdECGStart, PolarH10Profile.cmdACCStart])
        let ecg = commands.next(at: afterTenHours, uptime: 36_100)
        XCTAssertEqual(commands.complete(opCode: 2, measurement: 0,
            at: clockMovedBack, uptime: 36_101), ecg)
        let acc = commands.next(at: clockMovedBack, uptime: 36_101)
        XCTAssertNil(commands.expire(at: afterTenHours, uptime: 36_104))
        XCTAssertEqual(commands.expire(at: clockMovedBack, uptime: 36_105), acc)
        var connection = BLEConnectionRecovery()
        connection.requested(at: afterTenHours, uptime: 36_100)
        connection.cancellationRequested(at: afterTenHours, uptime: 36_100)
        XCTAssertEqual(connection.reconcileCancellation(linkState: .disconnecting,
            at: clockMovedBack, uptime: 36_108), .retryCancellation)
        XCTAssertTrue(connection.shouldRearm(linkState: .disconnected,
            at: clockMovedBack, uptime: 36_108))
    }

    func testRecoveredStreamRemovesItsQueuedStartWithoutInterruptingInFlightWork() {
        var commands = PMDCommandQueue()
        commands.replacePending(with: [PolarH10Profile.cmdECGStart, PolarH10Profile.cmdACCStart])
        let ecg = commands.next(at: recoveryStart)
        commands.removePendingStart(measurement: PolarH10Profile.typeACCMeas)
        XCTAssertEqual(commands.inFlight, ecg)
        XCTAssertEqual(commands.complete(opCode: 2, measurement: 0,
            at: recoveryStart.addingTimeInterval(1)), ecg)
        XCTAssertNil(commands.next(at: recoveryStart.addingTimeInterval(1)))
    }

    func testImmediateConnectionOmitsUnnecessaryStartDelay() {
        XCTAssertNil(BLEConnectionRecovery.options()[CBConnectPeripheralOptionStartDelayKey],
                     "An immediate connection must not send an optional zero delay")
    }

    func testRejectedConnectionParametersFallBackToNilOptionsImmediately() {
        let id = UUID()
        var parameters = BLEConnectionParameters()
        let rejected = parameters.request(for: id)
        XCTAssertNotNil(rejected.options)
        let invalid = NSError(domain: CBErrorDomain, code: CBError.invalidParameters.rawValue)
        XCTAssertTrue(parameters.rejected(invalid, for: id))
        let retry = parameters.request(for: id)
        XCTAssertNil(retry.options, "Do not repeat any optional parameters rejected by iOS")
        XCTAssertEqual(retry.localDelay, 0, "Arm the first fallback before background execution can end")
        XCTAssertFalse(parameters.rejected(invalid, for: id), "Only one immediate fallback is allowed")
    }

    func testBasicRetryBacksOffWithoutReintroducingRejectedOptions() {
        let id = UUID()
        var parameters = BLEConnectionParameters()
        var recovery = BLEConnectionRecovery()
        let invalid = NSError(domain: CBErrorDomain, code: CBError.invalidParameters.rawValue)
        XCTAssertTrue(parameters.rejected(invalid, for: id))
        for expected in [2.0, 4, 8, 16, 32, 60, 60] {
            XCTAssertFalse(parameters.rejected(invalid, for: id))
            let request = parameters.request(for: id, delay: recovery.failedAttemptDelay())
            XCTAssertNil(request.options)
            XCTAssertEqual(request.localDelay, expected)
        }
        recovery.connectionSucceeded()
        XCTAssertNil(parameters.request(for: id).options,
                     "A successful basic connection must not restore rejected parameters on reconnect")
    }

    func testConnectionParameterFallbackIsScopedToTheSensorAndErrorDomain() {
        let first = UUID(), second = UUID()
        var parameters = BLEConnectionParameters()
        XCTAssertFalse(parameters.rejected(nil, for: first))
        XCTAssertFalse(parameters.rejected(NSError(domain: NSCocoaErrorDomain,
            code: CBError.invalidParameters.rawValue), for: first))
        XCTAssertFalse(parameters.rejected(NSError(domain: CBErrorDomain,
            code: CBError.connectionTimeout.rawValue), for: first))
        XCTAssertNotNil(parameters.request(for: first).options)
        XCTAssertTrue(parameters.rejected(NSError(domain: CBErrorDomain,
            code: CBError.invalidParameters.rawValue), for: first))
        XCTAssertNil(parameters.request(for: first).options)
        XCTAssertNotNil(parameters.request(for: second).options)
    }

    func testConnectionDelayIsFiniteBoundedAndOnlySentWhenPositive() {
        for delay in [Double.nan, .infinity, -.infinity, -1, 0] {
            XCTAssertNil(BLEConnectionRecovery.options(delay: delay)[CBConnectPeripheralOptionStartDelayKey])
        }
        let options = BLEConnectionRecovery.options(delay: 10_000)
        XCTAssertEqual((options[CBConnectPeripheralOptionStartDelayKey] as? NSNumber)?.doubleValue, 60)
    }

    func testDeferredBasicRetryCannotReconnectAfterStopSwitchOrSystemReconnect() {
        let id = UUID()
        XCTAssertTrue(BLEConnectionParameters.canSubmitDeferred(targetID: id, requestedID: id,
            userDisconnected: false, poweredOn: true, linkState: .disconnected))
        for state in [CBPeripheralState.connecting, .connected, .disconnecting] {
            XCTAssertFalse(BLEConnectionParameters.canSubmitDeferred(targetID: id, requestedID: id,
                userDisconnected: false, poweredOn: true, linkState: state))
        }
        XCTAssertFalse(BLEConnectionParameters.canSubmitDeferred(targetID: nil, requestedID: id,
            userDisconnected: false, poweredOn: true, linkState: .disconnected))
        XCTAssertFalse(BLEConnectionParameters.canSubmitDeferred(targetID: UUID(), requestedID: id,
            userDisconnected: false, poweredOn: true, linkState: .disconnected))
        XCTAssertFalse(BLEConnectionParameters.canSubmitDeferred(targetID: id, requestedID: id,
            userDisconnected: true, poweredOn: true, linkState: .disconnected))
        XCTAssertFalse(BLEConnectionParameters.canSubmitDeferred(targetID: id, requestedID: id,
            userDisconnected: false, poweredOn: false, linkState: .disconnected))
    }

    func testInvalidParametersNeverProduceACompetingAppHint() {
        let error = NSError(domain: CBErrorDomain, code: CBError.invalidParameters.rawValue)
        XCTAssertFalse(ConnectionFailurePattern.looksLikeContention(recentFailureCount: 100,
            windowSeconds: 20, error: error))
        for firstFallback in [true, false] {
            let message = ConnectionFailurePattern.message(for: error, usingBasicRetry: firstFallback,
                recentFailureCount: 100, windowSeconds: 20)
            XCTAssertFalse(message.contains("another app"))
            XCTAssertTrue(message.contains("Retrying"))
        }
    }

    func testPersistentConnectionsDelegateRetryAndBackoffToIOS() {
        let options = BLEConnectionRecovery.options(delay: 60)
        XCTAssertEqual(options[CBConnectPeripheralOptionEnableAutoReconnect] as? Bool, true)
        XCTAssertEqual(options[CBConnectPeripheralOptionStartDelayKey] as? Double, 60)
        XCTAssertEqual(options[CBConnectPeripheralOptionNotifyOnDisconnectionKey] as? Bool, true)
    }

    func testRepeatedConnectionFailuresBackOffForeverAndSuccessResetsDelay() {
        var recovery = BLEConnectionRecovery()
        XCTAssertEqual((0..<7).map { _ in recovery.failedAttemptDelay() }, [2, 4, 8, 16, 32, 60, 60])
        for _ in 0..<3000 { XCTAssertEqual(recovery.failedAttemptDelay(), 60) }
        recovery.connectionSucceeded()
        XCTAssertEqual(recovery.failedAttemptDelay(), 2)
    }

    func testPendingConnectionSurvivesDaysAndRepairsOnlyAnUnarmedRequest() {
        var recovery = BLEConnectionRecovery()
        recovery.requested(at: recoveryStart, delay: 60)
        XCTAssertFalse(recovery.shouldRearm(linkState: .disconnected, at: recoveryStart.addingTimeInterval(67)))
        XCTAssertTrue(recovery.shouldRearm(linkState: .disconnected, at: recoveryStart.addingTimeInterval(68)))
        for state in [CBPeripheralState.connecting, .connected, .disconnecting] {
            XCTAssertFalse(recovery.shouldRearm(linkState: state, at: recoveryStart.addingTimeInterval(172_800)))
        }
        XCTAssertTrue(recovery.shouldRearm(linkState: .disconnected, at: recoveryStart.addingTimeInterval(172_800)))
        recovery.clearPendingRequest()
        XCTAssertFalse(recovery.shouldRearm(linkState: .disconnected, at: recoveryStart.addingTimeInterval(172_801)))
    }

    func testSystemReconnectIsRetainedAndMissingSystemRequestIsRearmed() {
        XCTAssertEqual(BLEConnectionRecovery.disconnectAction(isCurrent: true, userDisconnected: false,
            wasCanceled: false, linkState: .connecting, systemIsReconnecting: true,
            disconnectedAt: nil, connectedAt: nil), .waitForSystem)
        XCTAssertEqual(BLEConnectionRecovery.disconnectAction(isCurrent: true, userDisconnected: false,
            wasCanceled: false, linkState: .disconnected, systemIsReconnecting: false,
            disconnectedAt: nil, connectedAt: nil), .reconnect)
    }

    func testAnotherPolarAndManualDisconnectCannotRestartTheSelectedStrap() {
        XCTAssertEqual(BLEConnectionRecovery.disconnectAction(isCurrent: false, userDisconnected: false,
            wasCanceled: false, linkState: .disconnected, systemIsReconnecting: true,
            disconnectedAt: nil, connectedAt: nil), .ignore)
        XCTAssertEqual(BLEConnectionRecovery.disconnectAction(isCurrent: true, userDisconnected: true,
            wasCanceled: true, linkState: .disconnected, systemIsReconnecting: false,
            disconnectedAt: nil, connectedAt: nil), .ignore)
    }

    func testDelayedDisconnectCannotEraseANewerConnection() {
        XCTAssertEqual(BLEConnectionRecovery.disconnectAction(isCurrent: true, userDisconnected: false,
            wasCanceled: false, linkState: .connecting, systemIsReconnecting: true,
            disconnectedAt: recoveryStart, connectedAt: recoveryStart.addingTimeInterval(2)), .ignore)
        XCTAssertEqual(BLEConnectionRecovery.disconnectAction(isCurrent: true, userDisconnected: false,
            wasCanceled: true, linkState: .connecting, systemIsReconnecting: false,
            disconnectedAt: nil, connectedAt: nil), .ignore)
    }

    func testLateConnectionFailureCannotEraseSuccessOrANewerRequest() {
        var recovery = BLEConnectionRecovery()
        let selected = UUID()
        recovery.requested(at: recoveryStart)
        XCTAssertFalse(recovery.acceptsFailure(targetID: selected, failedID: selected,
            userDisconnected: false, linkState: .connected, at: recoveryStart.addingTimeInterval(1),
            connectedAt: recoveryStart.addingTimeInterval(2)))
        XCTAssertFalse(recovery.acceptsFailure(targetID: selected, failedID: selected,
            userDisconnected: false, linkState: .disconnected, at: recoveryStart.addingTimeInterval(1),
            connectedAt: recoveryStart.addingTimeInterval(2)))
        recovery.requested(at: recoveryStart.addingTimeInterval(3))
        XCTAssertFalse(recovery.acceptsFailure(targetID: selected, failedID: selected,
            userDisconnected: false, linkState: .disconnected, at: recoveryStart.addingTimeInterval(2),
            connectedAt: nil))
    }

    func testNewlySelectedH10KeepsRetryingInsteadOfReturningToPreviousH10() {
        var recovery = BLEConnectionRecovery()
        let previousH10 = UUID(), selectedH10 = UUID()
        for attempt in 0..<20 {
            let now = recoveryStart.addingTimeInterval(Double(attempt) * 120)
            recovery.requested(at: now)
            XCTAssertTrue(recovery.acceptsFailure(targetID: selectedH10, failedID: selectedH10,
                userDisconnected: false, linkState: .disconnected, at: now.addingTimeInterval(1),
                connectedAt: nil), "Retry the selected H10 even before its first successful connection")
            XCTAssertFalse(recovery.acceptsFailure(targetID: selectedH10, failedID: previousH10,
                userDisconnected: false, linkState: .disconnected, at: now.addingTimeInterval(1),
                connectedAt: nil))
            XCTAssertLessThanOrEqual(recovery.failedAttemptDelay(), 60)
        }
    }

    func testFailureAfterManualDisconnectDoesNotRearmConnection() {
        let selected = UUID()
        XCTAssertFalse(BLEConnectionRecovery().acceptsFailure(targetID: selected, failedID: selected,
            userDisconnected: true, linkState: .disconnected, at: recoveryStart, connectedAt: nil))
        XCTAssertFalse(BLEConnectionRecovery().acceptsFailure(targetID: nil, failedID: selected,
            userDisconnected: false, linkState: .disconnected, at: recoveryStart, connectedAt: nil))
    }

    func testHealthy48HourRecordingIsNotInterruptedForConnectionAge() {
        var recovery = RRStreamRecovery()
        recovery.beginConnection(at: recoveryStart)
        let frame = HRFrame(bpm: 60, rrIntervalsMs: [1000], contact: true)
        for second in 0...172_800 {
            XCTAssertEqual(recovery.receivedHeartRate(frame,
                at: recoveryStart.addingTimeInterval(Double(second)),
                inStandby: false, ecgLive: true), .wait)
        }
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(172_815)), .refreshHeartRate)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(172_825)), .reconnect)
    }

    func testRepeatedRRStallsContinueRecoveringAcross48Hours() {
        var recovery = RRStreamRecovery()
        let frame = HRFrame(bpm: 60, rrIntervalsMs: [1000], contact: true)
        for cycle in 0..<288 {
            let start = recoveryStart.addingTimeInterval(Double(cycle) * 600)
            recovery.beginConnection(at: start)
            XCTAssertEqual(recovery.receivedHeartRate(frame, at: start,
                inStandby: false, ecgLive: true), .wait)
            XCTAssertEqual(recovery.receivedPacket(at: start.addingTimeInterval(15)), .refreshHeartRate)
            XCTAssertEqual(recovery.receivedPacket(at: start.addingTimeInterval(25)), .reconnect)
            recovery.endConnection()
        }
    }

    func testHRRefreshDisablesThenEnablesFromAcknowledgement() {
        var commands = RRRecoveryCommands()
        commands.beginConnection()
        XCTAssertEqual(commands.perform(.refreshHeartRate, hrIsNotifying: true), [.clearRecordingGap, .setHRNotifications(false)])
        XCTAssertEqual(commands.perform(.refreshHeartRate, hrIsNotifying: true), [])
        // Both successful and failed disable acknowledgements take this path:
        // either way the desired final subscription state is enabled.
        XCTAssertEqual(commands.hrNotificationStateUpdated(), .setHRNotifications(true))
        XCTAssertNil(commands.hrNotificationStateUpdated())
    }

    func testAlreadyDisabledHRIsEnabledWithoutWaitingForAnotherDisableAck() {
        var commands = RRRecoveryCommands()
        commands.beginConnection()
        XCTAssertEqual(commands.perform(.refreshHeartRate, hrIsNotifying: false), [.clearRecordingGap, .setHRNotifications(true)])
        XCTAssertNil(commands.hrNotificationStateUpdated())
    }

    func testMissingHRCharacteristicRestartsDiscovery() {
        var commands = RRRecoveryCommands()
        commands.beginConnection()
        XCTAssertEqual(commands.perform(.refreshHeartRate, hrIsNotifying: nil), [.clearRecordingGap, .discoverServices])
    }

    func testRecoveryCancelIsIssuedOnceAndSuppressesLateNotificationAck() {
        var commands = RRRecoveryCommands()
        commands.beginConnection()
        XCTAssertEqual(commands.perform(.refreshHeartRate, hrIsNotifying: true), [.clearRecordingGap, .setHRNotifications(false)])
        XCTAssertEqual(commands.perform(.reconnect, hrIsNotifying: false), [.cancelConnection])
        XCTAssertTrue(commands.reconnectPending)
        XCTAssertNil(commands.hrNotificationStateUpdated())
        XCTAssertEqual(commands.perform(.reconnect, hrIsNotifying: false), [])
        commands.endConnection()
        commands.beginConnection()
        XCTAssertFalse(commands.reconnectPending)
        XCTAssertEqual(commands.perform(.probe, hrIsNotifying: true), [.readRSSI])
    }

    func testDisconnectCancelsPendingRefreshAndRejectsRecoveryCommands() {
        var commands = RRRecoveryCommands()
        commands.beginConnection()
        XCTAssertEqual(commands.perform(.refreshHeartRate, hrIsNotifying: true), [.clearRecordingGap, .setHRNotifications(false)])
        commands.endConnection()
        XCTAssertNil(commands.hrNotificationStateUpdated())
        XCTAssertEqual(commands.perform(.reconnect, hrIsNotifying: true), [])
        XCTAssertEqual(commands.perform(.probe, hrIsNotifying: true), [])
        XCTAssertEqual(commands.perform(.refreshHeartRate, hrIsNotifying: true), [])
    }

    // No watchdog or foreground ticks: these are the same event inputs that
    // Bluetooth callbacks supply when iOS wakes the app in the background.
    func testPMDCallbacksRecoverMissingRRWithoutTimerTicks() {
        var recovery = RRStreamRecovery()
        recovery.beginConnection(at: recoveryStart)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(14)), .wait)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(15)), .refreshHeartRate)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(24)), .wait)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(25)), .reconnect)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(26)), .wait)
    }

    func testHRWithoutRRDoesNotKeepRecordingWatchdogAlive() {
        var recovery = RRStreamRecovery()
        recovery.beginConnection(at: recoveryStart)
        let frame = PolarH10Profile.parseHRFrame(Data([0x00, 60]))!
        XCTAssertEqual(recovery.receivedHeartRate(frame, at: recoveryStart.addingTimeInterval(15),
                                                inStandby: false, ecgLive: false), .refreshHeartRate)
        XCTAssertEqual(recovery.receivedHeartRate(frame, at: recoveryStart.addingTimeInterval(25),
                                                inStandby: false, ecgLive: false), .reconnect)
    }

    func testFreshRRStopsEscalationAfterSubscriptionRefresh() {
        var recovery = RRStreamRecovery()
        recovery.beginConnection(at: recoveryStart)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(15)), .refreshHeartRate)
        let frame = PolarH10Profile.parseHRFrame(Data([0x10, 60, 0x00, 0x04]))!
        XCTAssertEqual(recovery.receivedHeartRate(frame, at: recoveryStart.addingTimeInterval(20),
                                                inStandby: false, ecgLive: true), .wait)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(25)), .wait)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(35)), .refreshHeartRate)
    }

    func testStandbyBeaconsAvoidReconnectButCannotMaskLaterSilence() {
        var recovery = RRStreamRecovery()
        recovery.beginConnection(at: recoveryStart)
        let beacon = PolarH10Profile.parseHRFrame(Data([0x04, 0]))!
        for second in stride(from: 1, through: 120, by: 1) {
            XCTAssertEqual(recovery.receivedHeartRate(beacon, at: recoveryStart.addingTimeInterval(Double(second)),
                                                    inStandby: true, ecgLive: false), .wait)
        }
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(149)), .wait)
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(150)), .probe)
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(160)), .reconnect)
    }

    func testLiveECGOverridesAnOffBodyBeaconWhenRRIsMissing() {
        var recovery = RRStreamRecovery()
        recovery.beginConnection(at: recoveryStart)
        let beacon = PolarH10Profile.parseHRFrame(Data([0x04, 0]))!
        XCTAssertEqual(recovery.receivedHeartRate(beacon, at: recoveryStart.addingTimeInterval(15),
                                                inStandby: false, ecgLive: true), .refreshHeartRate)
    }

    func testStandbyPositiveHRWithoutRRRecoversFromCallbacks() {
        var recovery = RRStreamRecovery()
        recovery.beginConnection(at: recoveryStart)
        let frame = PolarH10Profile.parseHRFrame(Data([0x04, 60]))!
        XCTAssertEqual(recovery.receivedHeartRate(frame, at: recoveryStart.addingTimeInterval(15),
                                                inStandby: true, ecgLive: false), .refreshHeartRate)
        XCTAssertEqual(recovery.receivedHeartRate(frame, at: recoveryStart.addingTimeInterval(25),
                                                inStandby: true, ecgLive: false), .reconnect)
    }

    func testTotalSilenceProbesThenReconnectsEvenWithoutProbeResponse() {
        var recovery = RRStreamRecovery()
        recovery.beginConnection(at: recoveryStart)
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(29)), .wait)
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(30)), .probe)
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(39)), .wait)
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(40)), .reconnect)
    }

    func testLostSubscriptionAcknowledgementStillEscalatesDuringSilence() {
        var recovery = RRStreamRecovery()
        recovery.beginConnection(at: recoveryStart)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(15)), .refreshHeartRate)
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(25)), .reconnect)
    }

    func testProbeResponseRefreshesSubscriptionWithoutForegroundTick() {
        var recovery = RRStreamRecovery()
        recovery.beginConnection(at: recoveryStart)
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(30)), .probe)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(31)), .refreshHeartRate)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(41)), .reconnect)
    }

    func testReconnectCooldownSurvivesAnAutomaticConnectionCycle() {
        var recovery = RRStreamRecovery()
        recovery.beginConnection(at: recoveryStart)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(15)), .refreshHeartRate)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(25)), .reconnect)
        recovery.endConnection()
        recovery.beginConnection(at: recoveryStart.addingTimeInterval(26))
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(84)), .wait)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(85)), .refreshHeartRate)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(95)), .reconnect)
    }

    func testDisconnectedAndPreviousConnectionPacketsCannotStartRecovery() {
        var recovery = RRStreamRecovery()
        recovery.beginConnection(at: recoveryStart)
        recovery.endConnection()
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(100)), .wait)
        recovery.beginConnection(at: recoveryStart.addingTimeInterval(200))
        XCTAssertFalse(recovery.acceptsPacket(at: recoveryStart.addingTimeInterval(199)))
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(199)), .wait)
        XCTAssertEqual(recovery.evaluate(at: recoveryStart.addingTimeInterval(215)), .wait)
    }

    func testRestoredConnectionGetsFreshRecoveryGrace() {
        var recovery = RRStreamRecovery()
        recovery.beginConnection(at: recoveryStart)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(14)), .wait)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart.addingTimeInterval(15)), .refreshHeartRate)
    }

    @MainActor
    func testManualConnectionRejectsWatchBeforeBluetoothLookup() {
        let ble = BLEService()
        ble.connectToDevice(BLEDevice(id: UUID(), name: "VUPU", rssi: -30))
        XCTAssertEqual(ble.lastError, "Only Polar H10 is supported.")
        XCTAssertEqual(ble.state, .idle)
    }

    @MainActor
    func testExplicitH10SelectionResumesAfterUserDisconnect() {
        let ble = BLEService()
        ble.disconnect()
        XCTAssertTrue(ble.userDisconnected)
        ble.connectToDevice(BLEDevice(id: UUID(), name: "VUPU", rssi: -30))
        XCTAssertTrue(ble.userDisconnected, "An unsupported device cannot resume automatic connection")
        ble.connectToDevice(BLEDevice(id: UUID(), name: "Polar H10 ABC123", rssi: -60))
        XCTAssertFalse(ble.userDisconnected, "Explicit H10 selection supersedes the disconnect")
    }

    func testH10IdentityRequiresExactBrandAndModel() {
        for name in ["VUPU", "WHOOP", "Polar H9 123", "Polar Verity Sense 123",
                     "H10", "Polar", "Polar H100 123", "My Polar H10", "", "Heart Rate"] {
            XCTAssertNil(ChestStrapConnectionPolicy.name(peripheralName: name), name)
        }
        for name in ["Polar H10", "Polar H10 1234ABCD", " polar h10 1234abcd "] {
            XCTAssertNotNil(ChestStrapConnectionPolicy.name(peripheralName: name), name)
        }
        XCTAssertNil(ChestStrapConnectionPolicy.name(peripheralName: nil))
    }

    func testFreshAdvertisementOverridesCachedName() {
        XCTAssertEqual(ChestStrapConnectionPolicy.name(peripheralName: "Old sensor",
                       advertisedName: "Polar H10 ABC123"), "Polar H10 ABC123")
        XCTAssertNil(ChestStrapConnectionPolicy.name(peripheralName: "Polar H10 ABC123",
                     advertisedName: "VUPU"))
        XCTAssertEqual(ChestStrapConnectionPolicy.name(peripheralName: "Polar H10 ABC123",
                       advertisedName: ""), "Polar H10 ABC123")
    }

    func testOSConnectedWatchDoesNotWinOverH10() {
        let watch = BLEDevice(id: UUID(), name: "VUPU", rssi: -20)
        let strap = BLEDevice(id: UUID(), name: "Polar H10 ABC123", rssi: -65)
        XCTAssertEqual(ChestStrapConnectionPolicy.preferredDevice(in: [watch, strap],
                       savedID: strap.id)?.id, strap.id)
        XCTAssertNil(ChestStrapConnectionPolicy.preferredDevice(in: [watch], savedID: watch.id))
    }

    func testAnUnpairedH10IsVisibleButNeverAutomaticallySelected() {
        let strap = BLEDevice(id: UUID(), name: "Polar H10 ABC123", rssi: -65)
        XCTAssertNil(ChestStrapConnectionPolicy.preferredDevice(in: [strap], savedID: nil))
    }

    @MainActor
    func testScanAfterFailedConnectionDoesNotKeepAnOrphanedConnectingState() {
        let ble = BLEService()
        // Failure/timeout clears the peripheral before starting recovery scan.
        ble.state = .connecting(name: "Polar H10 AAA")
        ble.startScanning(resumeAutoConnect: false)
        XCTAssertEqual(ble.state, .scanning)
        XCTAssertTrue(ble.isScanning)
        ble.stopScanning()
        XCTAssertEqual(ble.state, .idle)
        XCTAssertFalse(ble.isScanning)
    }

    func testDiscoveryKeepsEveryH10AfterSavedStrapConnects() {
        var discovery = BLEDiscoverySession()
        let mine = BLEDevice(id: UUID(), name: "Polar H10 AAA", rssi: -70)
        let other = BLEDevice(id: UUID(), name: "Polar H10 BBB", rssi: -30)
        let third = BLEDevice(id: UUID(), name: "Polar H10 CCC", rssi: -50)
        discovery.start(devices: [])
        XCTAssertEqual(discovery.receive(mine, connectionState: .scanning, savedID: mine.id), mine)
        XCTAssertNil(discovery.receive(other, connectionState: .connecting(name: mine.name), savedID: mine.id))
        XCTAssertNil(discovery.receive(third, connectionState: .connected(name: mine.name), savedID: mine.id))
        XCTAssertEqual(Set(discovery.devices.map(\.id)), Set([mine.id, other.id, third.id]))
        XCTAssertTrue(discovery.isScanning)
        discovery.stop()
        XCTAssertFalse(discovery.isScanning)
        XCTAssertEqual(discovery.devices.count, 3, "Stopping the radio scan keeps the picker results")
    }

    func testDiscoveryDoesNotSwitchBackAfterManualSelectionOfAnotherH10() {
        var discovery = BLEDiscoverySession()
        let previous = BLEDevice(id: UUID(), name: "Polar H10 AAA", rssi: -30)
        discovery.start(devices: [])
        XCTAssertNil(discovery.receive(previous, connectionState: .connecting(name: "Polar H10 BBB"),
                                       savedID: previous.id))
        XCTAssertEqual(discovery.devices.map(\.id), [previous.id])
    }

    func testDiscoveryRejectsWHOOPAndLateAdvertisementsAfterStop() {
        var discovery = BLEDiscoverySession()
        let watch = BLEDevice(id: UUID(), name: "WHOOP", rssi: -20)
        discovery.start(devices: [watch])
        XCTAssertTrue(discovery.devices.isEmpty)
        XCTAssertNil(discovery.receive(watch, connectionState: .scanning, savedID: watch.id))
        discovery.stop()
        let strap = BLEDevice(id: UUID(), name: "Polar H10 AAA", rssi: -60)
        XCTAssertNil(discovery.receive(strap, connectionState: .idle, savedID: strap.id))
        XCTAssertTrue(discovery.devices.isEmpty)
    }

    func testMostRecentlyConnectedH10BecomesTheOnlyAutomaticChoice() throws {
        let suite = "BLETests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pairing = ChestStrapPairing(defaults: defaults)
        let first = BLEDevice(id: UUID(), name: "Polar H10 AAA", rssi: -30)
        let last = BLEDevice(id: UUID(), name: "Polar H10 BBB", rssi: -70)
        pairing.remember(id: first.id, name: first.name)
        pairing.remember(id: last.id, name: last.name)
        let reopened = ChestStrapPairing(defaults: defaults)
        XCTAssertEqual(ChestStrapConnectionPolicy.preferredDevice(in: [first, last],
                       savedID: reopened.savedID)?.id, last.id)
        XCTAssertNil(ChestStrapConnectionPolicy.preferredDevice(in: [first], savedID: reopened.savedID))
    }

    func testSavedStrapWinsAndOtherStrapsAreNeverChosenArbitrarily() {
        let mine = BLEDevice(id: UUID(), name: "Polar H10 AAA", rssi: -70)
        let other = BLEDevice(id: UUID(), name: "Polar H10 BBB", rssi: -30)
        XCTAssertEqual(ChestStrapConnectionPolicy.preferredDevice(in: [other, mine],
                       savedID: mine.id)?.id, mine.id)
        XCTAssertNil(ChestStrapConnectionPolicy.preferredDevice(in: [other], savedID: mine.id))
        XCTAssertNil(ChestStrapConnectionPolicy.preferredDevice(in: [other, mine], savedID: nil))
    }

    func testLegacyWatchPairingIsClearedButUnnamedLegacyStrapWaitsForDiscovery() throws {
        let suite = "BLETests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pairing = ChestStrapPairing(defaults: defaults)
        let oldID = UUID()
        defaults.set(oldID.uuidString, forKey: "wythin.polar.uuid")
        XCTAssertNil(pairing.name(for: oldID, peripheralName: nil))
        pairing.discardIfUnsupported(id: oldID, name: nil)
        XCTAssertEqual(pairing.savedID, oldID)
        pairing.discardIfUnsupported(id: oldID, name: "VUPU")
        XCTAssertNil(pairing.savedID)
    }

    func testVerifiedPairingSurvivesRelaunchWithoutTrustingAnotherDevice() throws {
        let suite = "BLETests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pairing = ChestStrapPairing(defaults: defaults)
        let id = UUID()
        XCTAssertTrue(pairing.remember(id: id, name: "Polar H10 ABC123"))
        XCTAssertFalse(pairing.remember(id: UUID(), name: "VUPU"))
        let reopened = ChestStrapPairing(defaults: defaults)
        XCTAssertEqual(reopened.savedID, id)
        XCTAssertEqual(reopened.name(for: id, peripheralName: nil), "Polar H10 ABC123")
        XCTAssertNil(reopened.name(for: UUID(), peripheralName: nil))
        XCTAssertNil(reopened.name(for: id, peripheralName: "VUPU"))
        reopened.forget()
        XCTAssertNil(reopened.name(for: id, peripheralName: nil))
        XCTAssertNil(reopened.savedID)
    }

    func testCaptureAuditSurvivesRestartAndSeparatesPacketsFromSavedMetrics() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let start = Date(timeIntervalSince1970: 1_000)
        let audit = try CaptureAuditLog(directory: directory)
        audit.recordBLE(.ecg, rrCount: 0, at: start)
        audit.recordBLE(.hr, rrCount: 1, at: start.addingTimeInterval(1))
        audit.recordMetricSave(success: true, at: start.addingTimeInterval(2))
        audit.recordPhase("background", at: start.addingTimeInterval(3))
        audit.recordBLE(.acc, rrCount: 0, at: start.addingTimeInterval(11))

        let reopened = try CaptureAuditLog(directory: directory)
        let entries = try reopened.entries()
        let snapshot = try XCTUnwrap(entries.last(where: { $0.event == "snapshot" }))
        XCTAssertEqual(snapshot.ecgPackets, 1)
        XCTAssertEqual(snapshot.accPackets, 1)
        XCTAssertEqual(snapshot.hrPackets, 1)
        XCTAssertEqual(snapshot.rrIntervals, 1)
        XCTAssertEqual(snapshot.savedMetrics, 1)
        XCTAssertTrue(entries.contains { $0.event == "background" })
    }

    func testStoppedAccelerometerDoesNotReuseBufferedRespiration() async {
        let buffer = DataBuffer()
        await buffer.appendACC(xyz: Array(repeating: SIMD3<Int16>(1, 2, 3), count: 100))
        let fresh = await buffer.snapshot(ecgLive: true, accLive: true)
        XCTAssertEqual(fresh.accXYZ.count, 100)
        let stale = await buffer.snapshot(ecgLive: true, accLive: false)
        XCTAssertTrue(stale.accXYZ.isEmpty)
        XCTAssertTrue(stale.accZ.isEmpty)
    }

    func testRawJournalPreservesPacketBytesAcrossRestart() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = try RawPacketJournal(directory: directory)
        let payload = Data([0x00, 0xFF, 0x81, 0x42])
        try journal.append(stream: .ecg, payload: payload,
                                 receivedAt: Date(timeIntervalSince1970: 100),
                                 deviceTimestampNs: 42)
        try journal.seal()
        let reopened = try RawPacketJournal(directory: directory)
        let chunks = try reopened.pendingChunks()
        XCTAssertEqual(chunks.count, 1)
        let lines = try String(contentsOf: chunks[0], encoding: .utf8)
            .split(separator: "\n")
        XCTAssertEqual(lines.count, 1)
        let record = try JSONDecoder().decode(RawPacketRecord.self, from: Data(lines[0].utf8))
        XCTAssertEqual(record.payload, payload)
        XCTAssertEqual(record.deviceTimestampNs, 42)
        try reopened.acknowledge(chunks[0])
        let remaining = try reopened.pendingChunks()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testRawJournalTruncatesInterruptedFinalPacket() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let orphan = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("open")
        try Data("{\"ok\":true}\n{\"partial\"".utf8).write(to: orphan)
        let recovered = try RawPacketJournal(directory: directory)
        let chunks = try recovered.pendingChunks()
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(try String(contentsOf: chunks[0], encoding: .utf8), "{\"ok\":true}\n")
    }

    func testRawUploadRequestIdentifiesImmutableChunkAndDigest() throws {
        let id = UUID()
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(id.uuidString).appendingPathExtension("ready")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("abc\n".utf8).write(to: file)
        let request = try APIClient(baseURL: URL(string: "https://example.test")!)
            .rawChunkRequest(file, userID: "device-1")
        XCTAssertEqual(request.url?.path, "/v1/raw/chunks/\(id.uuidString)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-User-ID"), "device-1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Chunk-SHA256"),
                       "edeaaff3f1774ad2888673770c6d64097e391bc362d7d6fb34982ddf0efd18cb")
        XCTAssertNil(request.httpBody)
    }

    // MARK: - ECG packet parsing

    func testECGFrameParsing() {
        // Minimal synthetic ECG PMD frame:
        //   byte 0:   frame type = 0x00 (ECG)
        //   bytes 1–8: timestamp = 12345678 ns LE
        //   byte 9:   frame info (ignored)
        //   bytes 10–12: sample 1 = 1000 µV (0x0003E8 LE)
        //   bytes 13–15: sample 2 = -500 µV (0xFFFE0C LE → sign-extended)
        var data = Data(count: 16)
        data[0] = 0x00   // ECG frame type
        // Timestamp: 12345678 = 0x00BC614E LE
        let ts: UInt64 = 12345678
        withUnsafeBytes(of: ts.littleEndian) { buf in
            data.replaceSubrange(1..<9, with: buf)
        }
        data[9] = 0x00   // frame info
        // Sample 1: 1000 = 0x0003E8 → bytes [0xE8, 0x03, 0x00]
        data[10] = 0xE8; data[11] = 0x03; data[12] = 0x00
        // Sample 2: -500 = 0xFFFE0C → bytes [0x0C, 0xFE, 0xFF]
        data[13] = 0x0C; data[14] = 0xFE; data[15] = 0xFF

        let frame = PolarH10Profile.parseECGFrame(data)
        XCTAssertNotNil(frame)
        XCTAssertEqual(frame?.samplesUV.count, 2)
        XCTAssertEqual(frame?.samplesUV[0],  1000)
        XCTAssertEqual(frame?.samplesUV[1], -500)
        XCTAssertEqual(frame?.timestampNs, 12345678)
    }

    func testHRFrameWithRR() {
        // Heart Rate GATT packet: flags=0x10 (RR present, 8-bit HR)
        // HR = 72 bpm, two RR values: 834 raw = 815 ms, 818 raw = 799 ms
        var data = Data()
        data.append(0x10)   // flags: RR present, 8-bit HR
        data.append(72)     // BPM
        // RR 1: 834 = 0x0342 LE
        data.append(0x42); data.append(0x03)
        // RR 2: 818 = 0x0332 LE
        data.append(0x32); data.append(0x03)

        let frame = PolarH10Profile.parseHRFrame(data)
        XCTAssertNotNil(frame)
        XCTAssertEqual(frame?.bpm, 72)
        XCTAssertEqual(frame?.rrIntervalsMs.count, 2)
        // 834 * 1000 / 1024 = 814
        XCTAssertEqual(frame?.rrIntervalsMs[0], 834 * 1000 / 1024)
    }

    func testACCFrameParsing() {
        var data = Data(count: 22)
        data[0] = 0x02   // ACC frame type
        let ts: UInt64 = 99999
        withUnsafeBytes(of: ts.littleEndian) { buf in data.replaceSubrange(1..<9, with: buf) }
        data[9] = 0x00   // frame info
        // Sample 1: X=100, Y=200, Z=-300 (mg)
        let x: Int16 = 100;  let y: Int16 = 200;  let z: Int16 = -300
        withUnsafeBytes(of: x.littleEndian) { b in data.replaceSubrange(10..<12, with: b) }
        withUnsafeBytes(of: y.littleEndian) { b in data.replaceSubrange(12..<14, with: b) }
        withUnsafeBytes(of: z.littleEndian) { b in data.replaceSubrange(14..<16, with: b) }
        // Sample 2: X=0, Y=0, Z=1000
        let x2: Int16 = 0; let y2: Int16 = 0; let z2: Int16 = 1000
        withUnsafeBytes(of: x2.littleEndian) { b in data.replaceSubrange(16..<18, with: b) }
        withUnsafeBytes(of: y2.littleEndian) { b in data.replaceSubrange(18..<20, with: b) }
        withUnsafeBytes(of: z2.littleEndian) { b in data.replaceSubrange(20..<22, with: b) }

        let frame = PolarH10Profile.parseACCFrame(data)
        XCTAssertNotNil(frame)
        XCTAssertEqual(frame?.samples.count, 2)
        XCTAssertEqual(frame?.samples[0].x, 100)
        XCTAssertEqual(frame?.samples[0].z, -300)
        XCTAssertEqual(frame?.samples[1].z, 1000)
    }

    // MARK: - ACC watchdog retry policy (pure, no CoreBluetooth)
    //
    // PMDWatchdogPolicy.decide is the retry policy extracted from the ACC
    // watchdog so it can be tested without a real peripheral — see BLEService's
    // PMDWatchdogPolicy and evaluatePMDWatchdog for the CoreBluetooth plumbing
    // that samples state and acts on this decision.

    func testACCWatchdogFiresWhenECGFlowsButACCSilent() {
        let action = PMDWatchdogPolicy.decide(
            isConnected: true, inStandby: false, ecgFlowing: true, rrFlowing: true,
            timeSinceLastACCSample: 6, timeSinceLastRetry: nil,
            retriesUsed: 0, stallThreshold: 5, retryGap: 5, maxRetries: 3, slowRetryGap: 60)
        XCTAssertEqual(action, .retryACCStart)
    }

    func testACCWatchdogStaysQuietWhenBothStreamsSilent() {
        // RR is also missing, so connection/RR recovery owns the outage.
        let action = PMDWatchdogPolicy.decide(
            isConnected: true, inStandby: false, ecgFlowing: false, rrFlowing: false,
            timeSinceLastACCSample: 30, timeSinceLastRetry: nil,
            retriesUsed: 0, stallThreshold: 5, retryGap: 5, maxRetries: 3, slowRetryGap: 60)
        XCTAssertEqual(action, .keepWaiting)
    }

    func testACCWatchdogStaysQuietInStandby() {
        let action = PMDWatchdogPolicy.decide(
            isConnected: true, inStandby: true, ecgFlowing: true, rrFlowing: true,
            timeSinceLastACCSample: 30, timeSinceLastRetry: nil,
            retriesUsed: 0, stallThreshold: 5, retryGap: 5, maxRetries: 3, slowRetryGap: 60)
        XCTAssertEqual(action, .keepWaiting)
    }

    func testACCWatchdogStaysQuietWhenDisconnected() {
        let action = PMDWatchdogPolicy.decide(
            isConnected: false, inStandby: false, ecgFlowing: true, rrFlowing: true,
            timeSinceLastACCSample: 30, timeSinceLastRetry: nil,
            retriesUsed: 0, stallThreshold: 5, retryGap: 5, maxRetries: 3, slowRetryGap: 60)
        XCTAssertEqual(action, .keepWaiting)
    }

    func testACCWatchdogWaitsBelowStallThreshold() {
        // Below the threshold is normal jitter or a brief hiccup, not a stall.
        let action = PMDWatchdogPolicy.decide(
            isConnected: true, inStandby: false, ecgFlowing: true, rrFlowing: true,
            timeSinceLastACCSample: 3, timeSinceLastRetry: nil,
            retriesUsed: 0, stallThreshold: 5, retryGap: 5, maxRetries: 3, slowRetryGap: 60)
        XCTAssertEqual(action, .keepWaiting)
    }

    func testACCWatchdogRespectsRetryGap() {
        // Just retried a second ago — give it time to take effect before
        // trying again, even though ACC is still silent.
        let action = PMDWatchdogPolicy.decide(
            isConnected: true, inStandby: false, ecgFlowing: true, rrFlowing: true,
            timeSinceLastACCSample: 20, timeSinceLastRetry: 1,
            retriesUsed: 1, stallThreshold: 5, retryGap: 5, maxRetries: 3, slowRetryGap: 60)
        XCTAssertEqual(action, .keepWaiting)
    }

    func testACCWatchdogRetriesAgainAfterGapElapses() {
        let action = PMDWatchdogPolicy.decide(
            isConnected: true, inStandby: false, ecgFlowing: true, rrFlowing: true,
            timeSinceLastACCSample: 20, timeSinceLastRetry: 6,
            retriesUsed: 1, stallThreshold: 5, retryGap: 5, maxRetries: 3, slowRetryGap: 60)
        XCTAssertEqual(action, .retryACCStart)
    }

    func testACCWatchdogRespectsRetryBudget() {
        let action = PMDWatchdogPolicy.decide(
            isConnected: true, inStandby: false, ecgFlowing: true, rrFlowing: true,
            timeSinceLastACCSample: 20, timeSinceLastRetry: 6,
            retriesUsed: 3, stallThreshold: 5, retryGap: 5, maxRetries: 3, slowRetryGap: 60)
        // Budget spent, last retry only 6 s ago: too soon for the slow lane.
        XCTAssertEqual(action, .keepWaiting)
    }

    func testExhaustedBudgetDropsToSlowRetryInsteadOfGivingUp() {
        // The 2026-08-07 outage: after ~20 s of fast retries the old policy
        // cancelled itself for the rest of the session. Now the stall keeps
        // being retried on a slow cadence indefinitely.
        let action = PMDWatchdogPolicy.decide(
            isConnected: true, inStandby: false, ecgFlowing: true, rrFlowing: true,
            timeSinceLastACCSample: 200, timeSinceLastRetry: 61,
            retriesUsed: 3, stallThreshold: 5, retryGap: 5, maxRetries: 3, slowRetryGap: 60)
        XCTAssertEqual(action, .slowRetry(both: false))
    }

    func testPMDStallWithLiveRRRetriesBothStreams() {
        // ECG and ACC both silent while RR still flows: the link is provably
        // alive, so this is a PMD-level stall — the branch the old ecgFlowing
        // guard vetoed, leaving nobody retrying. Both starts get reissued.
        let action = PMDWatchdogPolicy.decide(
            isConnected: true, inStandby: false, ecgFlowing: false, rrFlowing: true,
            timeSinceLastACCSample: 30, timeSinceLastRetry: nil,
            retriesUsed: 0, stallThreshold: 5, retryGap: 5, maxRetries: 3, slowRetryGap: 60)
        XCTAssertEqual(action, .retryBothPMD)
    }

    func testExhaustedPMDStallSlowRetriesBoth() {
        let action = PMDWatchdogPolicy.decide(
            isConnected: true, inStandby: false, ecgFlowing: false, rrFlowing: true,
            timeSinceLastACCSample: 300, timeSinceLastRetry: 120,
            retriesUsed: 3, stallThreshold: 5, retryGap: 5, maxRetries: 3, slowRetryGap: 60)
        XCTAssertEqual(action, .slowRetry(both: true))
    }

    func testACCWatchdogNoStallImmediatelyAfterRecovery() {
        // An ACC sample just arrived (time-since ~0) — no stall regardless of
        // retry history. PMDStreamRecovery resets only ACC's retry budget
        // on that arrival; the independent ECG budget stays intact.
        let action = PMDWatchdogPolicy.decide(
            isConnected: true, inStandby: false, ecgFlowing: true, rrFlowing: true,
            timeSinceLastACCSample: 0, timeSinceLastRetry: 6,
            retriesUsed: 2, stallThreshold: 5, retryGap: 5, maxRetries: 3, slowRetryGap: 60)
        XCTAssertEqual(action, .keepWaiting)
    }

    // MARK: - PMD settings parsing (control-point GET response)
    //
    // Canonical H10 responses from the Polar Measurement Data spec. Byte 4 is
    // the "more frames" flag — the TLV payload starts at byte 5, and reading it
    // one byte early produced garbage start commands the strap rejected with
    // ERROR_INVALID_PARAMETER (the "PMD start error type=0x2 status=0x5" bug).

    // Captured verbatim from a real H10 (C061602F) on 2026-08-16 — note the
    // GET op code is 0x01, which the profile had swapped with STOP for the
    // app's whole life.
    private static let ecgSettingsResponse = Data([
        0xF0, 0x01, 0x00, 0x00, 0x00,              // CP resp, GET, ECG, SUCCESS, more=0
        0x00, 0x01, 0x82, 0x00,                    // SAMPLE_RATE: [130]
        0x01, 0x01, 0x0E, 0x00,                    // RESOLUTION:  [14]
    ])

    private static let accSettingsResponse = Data([
        0xF0, 0x01, 0x02, 0x00, 0x00,              // CP resp, GET, ACC, SUCCESS, more=0
        0x00, 0x04, 0x19, 0x00, 0x32, 0x00, 0x64, 0x00, 0xC8, 0x00,  // RATE: [25,50,100,200]
        0x01, 0x01, 0x10, 0x00,                    // RESOLUTION: [16]
        0x02, 0x03, 0x02, 0x00, 0x04, 0x00, 0x08, 0x00,              // RANGE: [2,4,8]
    ])

    func testOpCodesMatchTheRealProtocol() {
        // 0x01 GET / 0x02 START / 0x03 STOP — verified on hardware. Swapping
        // GET and STOP is precisely the bug that stopped live streams and
        // produced bare STARTs answered with INVALID_PARAMETER.
        XCTAssertEqual(PolarH10Profile.cmdGetECGSettings, Data([0x01, 0x00]))
        XCTAssertEqual(PolarH10Profile.cmdGetACCSettings, Data([0x01, 0x02]))
        XCTAssertEqual(PolarH10Profile.cmdECGStop,        Data([0x03, 0x00]))
        XCTAssertEqual(PolarH10Profile.cmdACCStop,        Data([0x03, 0x02]))
    }

    func testStopResponseIsNotMistakenForSettings() {
        // A successful STOP answers F0 03 <type> 00 00 — with the corrected
        // op codes this must parse as nil, never as "empty settings" (which
        // used to cascade into a parameterless START → status 0x5).
        XCTAssertNil(PolarH10Profile.parseAvailableSettings(Data([0xF0, 0x03, 0x00, 0x00, 0x00])))
    }

    func testEmptySettingsFallBackToDocumentedDefaults() {
        XCTAssertEqual(PolarH10Profile.buildStartCommand(
            measurementType: PolarH10Profile.typeECGMeas, from: [:]),
            PolarH10Profile.cmdECGStart)
        XCTAssertEqual(PolarH10Profile.buildStartCommand(
            measurementType: PolarH10Profile.typeACCMeas, from: [:]),
            PolarH10Profile.cmdACCStart)
    }

    func testParseECGSettingsSkipsMoreByte() {
        let parsed = PolarH10Profile.parseAvailableSettings(Self.ecgSettingsResponse)
        XCTAssertEqual(parsed?.measType, PolarH10Profile.typeECGMeas)
        XCTAssertEqual(parsed?.settings[0x00], [130])
        XCTAssertEqual(parsed?.settings[0x01], [14])
    }

    func testParseACCSettingsSkipsMoreByte() {
        let parsed = PolarH10Profile.parseAvailableSettings(Self.accSettingsResponse)
        XCTAssertEqual(parsed?.measType, PolarH10Profile.typeACCMeas)
        XCTAssertEqual(parsed?.settings[0x00], [25, 50, 100, 200])
        XCTAssertEqual(parsed?.settings[0x01], [16])
        XCTAssertEqual(parsed?.settings[0x02], [2, 4, 8])
    }

    func testParseSettingsRejectsErrorStatus() {
        var bad = Self.accSettingsResponse
        bad[3] = 0x03   // ERROR_NOT_SUPPORTED
        XCTAssertNil(PolarH10Profile.parseAvailableSettings(bad))
    }

    func testBuiltACCStartMatchesCanonicalCommand() {
        // Max of each queried setting must reproduce the documented start
        // command byte-for-byte — the same bytes as the hardcoded fallback.
        let parsed = PolarH10Profile.parseAvailableSettings(Self.accSettingsResponse)!
        let cmd = PolarH10Profile.buildStartCommand(
            measurementType: PolarH10Profile.typeACCMeas, from: parsed.settings)
        XCTAssertEqual(cmd, PolarH10Profile.cmdACCStart)
    }

    func testBuiltStartCommandIgnoresNonStartableTypes() {
        // Some firmware advertises CHANNELS (0x04) / FACTOR (0x05) in GET —
        // echoing those into START is rejected as an invalid parameter.
        let settings: [UInt8: [UInt16]] = [0x00: [200], 0x01: [16], 0x02: [8],
                                           0x04: [3], 0x05: [1]]
        let cmd = PolarH10Profile.buildStartCommand(
            measurementType: PolarH10Profile.typeACCMeas, from: settings)
        XCTAssertEqual(cmd, PolarH10Profile.cmdACCStart)
    }

    // MARK: - Connection failure pattern (possible multi-app contention)
    //
    // Repeated failures may accompany contention, but do not identify it.
    // Apps on one iPhone do not each consume a separate physical BLE slot.
    // Invalid request parameters must never trigger the competing-app hint.
    func testConnectionFailurePatternIsQuietOnAFirstFailure() {
        XCTAssertFalse(ConnectionFailurePattern.looksLikeContention(
            recentFailureCount: 1, windowSeconds: 20))
    }

    func testConnectionFailurePatternFlagsARapidRun() {
        XCTAssertTrue(ConnectionFailurePattern.looksLikeContention(
            recentFailureCount: 3, windowSeconds: 20))
    }

    func testConnectionFailurePatternIgnoresFailuresSpreadOverTime() {
        // Three failures is only informative if they were fast — spread
        // across an hour they are just as consistent with "nobody's home."
        XCTAssertFalse(ConnectionFailurePattern.looksLikeContention(
            recentFailureCount: 3, windowSeconds: 3600))
    }

    // MARK: - Discovery retry policy
    //
    // `didDiscoverServices` and `didDiscoverCharacteristicsFor` used to print
    // their error and return — no retry, state left at `.connected`, nothing
    // user-visible. A transient CoreBluetooth discovery error (documented to
    // happen, especially right after a background state-restoration connect)
    // left the strap connected forever with no characteristics ever
    // subscribed: no HR, no PMD, nothing recorded, until something external
    // (a manual reconnect, an app kill) intervened. This is a second, distinct
    // way to reproduce "the strap shows connected but nothing is happening" —
    // DiscoveryRetryPolicy is the decision; BLEService wires it to a few
    // retries, then forces a disconnect so the existing, already-tested
    // pending-reconnect path takes over rather than staying silently stuck.

    func testDiscoveryRetryPolicyRetriesBelowTheLimit() {
        XCTAssertEqual(DiscoveryRetryPolicy.decide(retriesUsed: 0), .retry)
        XCTAssertEqual(DiscoveryRetryPolicy.decide(retriesUsed: 1), .retry)
    }

    func testDiscoveryRetryPolicyGivesUpAtTheLimit() {
        XCTAssertEqual(DiscoveryRetryPolicy.decide(retriesUsed: DiscoveryRetryPolicy.maxRetries),
                       .giveUpAndReconnect)
        XCTAssertEqual(DiscoveryRetryPolicy.decide(retriesUsed: DiscoveryRetryPolicy.maxRetries + 5),
                       .giveUpAndReconnect, "must not retry forever on a wedged peripheral")
    }

    // MARK: - Standby policy (contact bit optional in BOTH directions)

    func testLiveRRWithUnknownContactCannotBeStoppedByStaleQuality() {
        // The background path used the last foreground-only quality tick.
        // Even if that tick is poor and the contact bit is wrong, fresh RR
        // is evidence that recording must continue.
        XCTAssertEqual(StandbyPolicy.offBodyScore(
            contact: nil, ecgPoor: true, rrBad: true, still: true,
            rrLive: true, ecgLive: false), 0)
        XCTAssertGreaterThanOrEqual(StandbyPolicy.offBodyScore(
            contact: false, ecgPoor: true, rrBad: true, still: true,
            rrLive: false, ecgLive: false), 3)
    }

    func testOffBodyECGPacketsCannotOverrideMissingHeartbeatAndContact() {
        // The removed strap still sends electrical noise and may be moving.
        XCTAssertGreaterThanOrEqual(StandbyPolicy.offBodyScore(
            contact: false, ecgPoor: false, rrBad: true, still: false,
            rrLive: false, ecgLive: true), 3)
    }

    func testFreshHeartbeatProtectsWornStrapDuringRRSubscriptionGap() {
        XCTAssertEqual(StandbyPolicy.offBodyScore(contact: true, ecgPoor: false,
            rrBad: true, still: true, rrLive: false, ecgLive: true, heartbeatLive: true), 0)
    }

    func testLiveECGWithoutExplicitOffBodyLeavesRRRecoveryInCharge() {
        for contact: Bool? in [nil, true] {
            XCTAssertEqual(StandbyPolicy.offBodyScore(contact: contact, ecgPoor: false,
                rrBad: true, still: true, rrLive: false, ecgLive: true), 0)
        }
    }

    func testStaleNegativeContactCannotPauseWornStrapBeforeRRRecovery() {
        let contact = SensorContactObservation(contact: false, uptime: 100)
        var gate = StandbyEntryGate()
        var recovery = RRStreamRecovery()
        recovery.beginConnection(at: recoveryStart, uptime: 100)
        _ = recovery.receivedHeartRate(HRFrame(bpm: 60, rrIntervalsMs: [1000], contact: false),
            at: recoveryStart, uptime: 100, inStandby: false, ecgLive: true)
        // Dry electrodes reported false alongside a real heartbeat. Then the
        // HR subscription stalls but ECG callbacks keep arriving in any app phase.
        for second in 1...15 {
            let now = 100 + Double(second)
            let heartbeatLive = second < 4
            let current = contact.current(at: now)
            let score = StandbyPolicy.offBodyScore(contact: current, ecgPoor: false,
                rrBad: !heartbeatLive, still: true, rrLive: heartbeatLive,
                ecgLive: true, heartbeatLive: heartbeatLive)
            XCTAssertFalse(gate.shouldEnterStandby(score: score, connected: true,
                generation: 1, uptime: now), "stale contact at second \(second)")
            XCTAssertEqual(SkinContactPolicy.isOffBody(contact: current, rrLive: heartbeatLive,
                heartbeatLive: heartbeatLive, inStandby: false), second < 4)
            let action = recovery.receivedPacket(at: recoveryStart.addingTimeInterval(Double(second)), uptime: now)
            XCTAssertEqual(action, second == 15 ? .refreshHeartRate : .wait)
        }
    }

    func testFreshNegativeHRBeaconsStillPauseDespiteContinuousECGNoise() {
        var gate = StandbyEntryGate()
        for second in 1...9 {
            let now = 100 + Double(second)
            let contact = SensorContactObservation(contact: false, uptime: now)
            let heartbeatLive = second < 4
            let score = StandbyPolicy.offBodyScore(contact: contact.current(at: now),
                ecgPoor: false, rrBad: !heartbeatLive, still: false,
                rrLive: heartbeatLive, ecgLive: true, heartbeatLive: heartbeatLive)
            XCTAssertEqual(gate.shouldEnterStandby(score: score, connected: true,
                generation: 1, uptime: now), second == 6)
        }
    }

    func testContactObservationExpiresAndRejectsFutureReceipt() {
        let contact = SensorContactObservation(contact: false, uptime: 100)
        XCTAssertEqual(contact.current(at: 103.9), false)
        XCTAssertNil(contact.current(at: 104))
        XCTAssertNil(contact.current(at: 99))
    }

    func testContinuedOffBodyECGCallbacksReachStandbyWithoutMetrics() {
        var gate = StandbyEntryGate()
        for second in 100...105 {
            let score = StandbyPolicy.offBodyScore(contact: false, ecgPoor: false,
                rrBad: true, still: false, rrLive: false, ecgLive: true)
            XCTAssertEqual(gate.shouldEnterStandby(score: score, connected: true,
                generation: 1, uptime: Double(second)), second == 105)
        }
    }

    func testStandbyDwellResetsForFreshHeartbeatConnectionAndGeneration() {
        var gate = StandbyEntryGate()
        XCTAssertFalse(gate.shouldEnterStandby(score: 4, connected: true, generation: 1, uptime: 100))
        XCTAssertFalse(gate.shouldEnterStandby(score: 0, connected: true, generation: 1, uptime: 104))
        XCTAssertFalse(gate.shouldEnterStandby(score: 4, connected: true, generation: 1, uptime: 105))
        XCTAssertFalse(gate.shouldEnterStandby(score: 4, connected: false, generation: 1, uptime: 109))
        XCTAssertFalse(gate.shouldEnterStandby(score: 4, connected: true, generation: 1, uptime: 110))
        XCTAssertFalse(gate.shouldEnterStandby(score: 4, connected: true, generation: 2, uptime: 114))
        XCTAssertFalse(gate.shouldEnterStandby(score: 4, connected: true, generation: 2, uptime: 118))
        XCTAssertTrue(gate.shouldEnterStandby(score: 4, connected: true, generation: 2, uptime: 119))
    }

    func testBorderlineEvidenceWaitsFortyFiveSecondsAndBackwardUptimeResets() {
        var gate = StandbyEntryGate()
        XCTAssertFalse(gate.shouldEnterStandby(score: 2, connected: true, generation: 1, uptime: 100))
        for second in 101...144 {
            XCTAssertFalse(gate.shouldEnterStandby(score: 2, connected: true, generation: 1, uptime: Double(second)))
        }
        XCTAssertTrue(gate.shouldEnterStandby(score: 2, connected: true, generation: 1, uptime: 145))
        XCTAssertFalse(gate.shouldEnterStandby(score: 4, connected: true, generation: 1, uptime: 200))
        XCTAssertFalse(gate.shouldEnterStandby(score: 4, connected: true, generation: 1, uptime: 10))
        XCTAssertFalse(gate.shouldEnterStandby(score: 4, connected: true, generation: 1, uptime: 14))
        XCTAssertTrue(gate.shouldEnterStandby(score: 4, connected: true, generation: 1, uptime: 15))
    }

    func testStandbyDoesNotCountUnobservedTimeAsOffBodyEvidence() {
        var gate = StandbyEntryGate()
        XCTAssertFalse(gate.shouldEnterStandby(score: 4, connected: true, generation: 1, uptime: 100))
        // The process/actor could not evaluate during this interval. A single
        // stale callback after the delay cannot justify stopping a live ECG.
        XCTAssertFalse(gate.shouldEnterStandby(score: 4, connected: true, generation: 1, uptime: 160))
        for second in 161...164 {
            XCTAssertFalse(gate.shouldEnterStandby(score: 4, connected: true, generation: 1, uptime: Double(second)))
        }
        XCTAssertTrue(gate.shouldEnterStandby(score: 4, connected: true, generation: 1, uptime: 165))
    }

    func testQueuedHealthyReceiptsPreventFalseStandbyAndRRRecovery() {
        let source = NSObject()
        let health = BLEReceiptHealth()
        health.bind([.rr, .heartbeat], source: ObjectIdentifier(source), since: 100)
        // The BLE queue receives beats while MainActor is busy with other work.
        health.received(.rr, source: ObjectIdentifier(source), uptime: 159)
        health.received(.heartbeat, source: ObjectIdentifier(source), uptime: 159)
        let live = health.isLive(.rr, at: 160, maxAge: 4)
        XCTAssertTrue(live)
        XCTAssertEqual(StandbyPolicy.offBodyScore(contact: nil, ecgPoor: true,
            rrBad: true, still: true, rrLive: live), 0)
        var recovery = RRStreamRecovery()
        recovery.beginConnection(at: recoveryStart, uptime: 100)
        XCTAssertEqual(recovery.evaluate(at: recoveryStart, uptime: 160,
            rrReceiptUptime: health.lastUptime(.rr)), .wait)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart, uptime: 160,
            rrReceiptUptime: health.lastUptime(.rr)), .wait)
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart, uptime: 164,
            rrReceiptUptime: health.lastUptime(.rr)), .wait,
            "A receipt five seconds ago cannot justify a fifteen-second RR-gap reset")
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart, uptime: 130,
            evaluationUptime: 164, rrReceiptUptime: health.lastUptime(.rr)), .wait,
            "Queued older PMD callbacks must use processing time to assess newer RR receipts")
        XCTAssertEqual(recovery.receivedPacket(at: recoveryStart, uptime: 174,
            rrReceiptUptime: health.lastUptime(.rr)), .refreshHeartRate)
    }

    func testRRReceiptOutsideCurrentClockOrConnectionCannotSuppressRecovery() {
        for receipt in [99.0, 131.0, Double.nan, Double.infinity] {
            var recovery = RRStreamRecovery()
            recovery.beginConnection(at: recoveryStart, uptime: 100)
            XCTAssertEqual(recovery.receivedPacket(at: recoveryStart, uptime: 130,
                rrReceiptUptime: receipt), .refreshHeartRate)
        }
    }

    func testQueuedHealthyPolarHRAndStandbyBeaconsDoNotTriggerRecoveryThemselves() {
        for inStandby in [false, true] {
            var recovery = RRStreamRecovery()
            recovery.beginConnection(at: recoveryStart, uptime: 100)
            let frame = HRFrame(bpm: inStandby ? 0 : 75,
                                rrIntervalsMs: inStandby ? [] : [800], contact: false)
            XCTAssertEqual(recovery.receivedHeartRate(frame, at: recoveryStart, uptime: 130,
                inStandby: inStandby, ecgLive: false,
                evaluationUptime: 164), .wait)
            XCTAssertEqual(recovery.evaluate(at: recoveryStart, uptime: 164), .probe,
                "A separate current-time watchdog still recovers actual subsequent silence")
        }
    }

    func testReceiptEvidenceRejectsReplacedSourcesOlderEpochsAndFutureTime() {
        let old = NSObject(), current = NSObject()
        let health = BLEReceiptHealth()
        health.bind([.ecg, .acc], source: ObjectIdentifier(old), since: 100)
        health.received(.ecg, source: ObjectIdentifier(old), uptime: 110)
        XCTAssertTrue(health.isLive(.ecg, at: 111, maxAge: 5))
        health.bind([.ecg, .acc], source: ObjectIdentifier(current), since: 120)
        health.received(.ecg, source: ObjectIdentifier(old), uptime: 121)
        health.received(.ecg, source: ObjectIdentifier(current), uptime: 119)
        XCTAssertFalse(health.isLive(.ecg, at: 122, maxAge: 5))
        health.received(.ecg, source: ObjectIdentifier(current), uptime: 122)
        health.received(.ecg, source: ObjectIdentifier(current), uptime: 121)
        XCTAssertEqual(health.lastUptime(.ecg), 122)
        XCTAssertFalse(health.isLive(.ecg, at: 121, maxAge: 5))
        XCTAssertFalse(health.isLive(.acc, at: 123, maxAge: 5))
        health.clear()
        health.received(.ecg, source: ObjectIdentifier(current), uptime: 124)
        XCTAssertFalse(health.isLive(.ecg, at: 124, maxAge: 5))
    }

    func testQueuedPMDReceiptProtectsOnlyItsOwnStream() {
        var recovery = PMDStreamRecovery()
        recovery.begin(at: recoveryStart, uptime: 100)
        XCTAssertEqual(recovery.evaluate(at: recoveryStart, uptime: 130,
            isConnected: true, inStandby: false, rrFlowing: true,
            ecgReceiptUptime: 129, accReceiptUptime: 129), .keepWaiting)
        XCTAssertEqual(recovery.evaluate(at: recoveryStart, uptime: 136,
            isConnected: true, inStandby: false, rrFlowing: true,
            ecgReceiptUptime: 129, accReceiptUptime: 135), .retryECGStart)
        recovery.begin(at: recoveryStart, uptime: 200)
        XCTAssertEqual(recovery.evaluate(at: recoveryStart, uptime: 206,
            isConnected: true, inStandby: false, rrFlowing: true,
            ecgReceiptUptime: 199, accReceiptUptime: 999), .retryBothPMD,
            "A prior session or future receipt cannot manufacture liveness")
    }

    func testDelayedDeliveryDiagnosticsAreBoundedAndDoNotExposePayloads() {
        let source = NSObject()
        let health = BLEReceiptHealth()
        health.bind([.rr], source: ObjectIdentifier(source), since: 100)
        XCTAssertNil(health.processed(.rr, source: ObjectIdentifier(source), received: 100, now: 101))
        XCTAssertNotNil(health.processed(.rr, source: ObjectIdentifier(source), received: 100, now: 130))
        XCTAssertNil(health.processed(.rr, source: ObjectIdentifier(source), received: 101, now: 131))
        XCTAssertNotNil(health.processed(.rr, source: ObjectIdentifier(source), received: 120, now: 160))
    }

    func testOffBodyPresentationMasksQualityAndPlausibleNoise() {
        XCTAssertTrue(SkinContactPolicy.isOffBody(contact: false, rrLive: false,
            heartbeatLive: false, inStandby: false))
        XCTAssertTrue(SkinContactPolicy.isOffBody(contact: nil, rrLive: false,
            heartbeatLive: false, inStandby: true))
        XCTAssertTrue(SkinContactPolicy.isOffBody(contact: false, rrLive: true,
            heartbeatLive: false, inStandby: false))
        XCTAssertTrue(SkinContactPolicy.isOffBody(contact: false, rrLive: false,
            heartbeatLive: true, inStandby: false))
        XCTAssertFalse(SkinContactPolicy.isOffBody(contact: nil, rrLive: false,
            heartbeatLive: false, inStandby: false))
    }

    @MainActor
    func testStandbyClearsOldScopeAndResumeStartsWithNewSamples() {
        let ble = BLEService()
        ble.state = .connected(name: "Polar H10")
        let scope = StreamScope(ble: ble)
        ble.ecgSubject.send([1, 2, 3])
        ble.accSubject.send([SIMD3<Int16>(0, 0, 1000), SIMD3<Int16>(100, 0, 1000)])
        XCTAssertEqual(scope.ecg, [1, 2, 3])
        XCTAssertEqual(scope.accMag.count, 2)
        ble.diagnosticStateSubject.send()
        XCTAssertEqual(scope.ecg, [1, 2, 3], "A diagnostic update without a connection transition preserves the trace")
        ble.state = .standby(name: "Polar H10")
        XCTAssertTrue(scope.ecg.isEmpty, "A paused trace must not look like current ECG")
        XCTAssertTrue(scope.accMag.isEmpty)
        ble.ecgSubject.send([7])
        ble.accSubject.send([SIMD3<Int16>(1, 2, 3)])
        XCTAssertTrue(scope.ecg.isEmpty, "A callback already being published when standby begins must not refill the scope")
        XCTAssertTrue(scope.accMag.isEmpty)
        ble.state = .connected(name: "Polar H10")
        ble.ecgSubject.send([9])
        XCTAssertEqual(scope.ecg, [9], "Do not join old off-body noise to the resumed waveform")
    }

    func testOffBodyScoreContactAuthoritative() {
        XCTAssertGreaterThanOrEqual(StandbyPolicy.offBodyScore(
            contact: false, ecgPoor: false, rrBad: false, still: false), 3)
        XCTAssertGreaterThanOrEqual(StandbyPolicy.offBodyScore(
            contact: false, ecgPoor: true, rrBad: true, still: false), 3)
        XCTAssertEqual(StandbyPolicy.offBodyScore(
            contact: true, ecgPoor: true, rrBad: true, still: true), 2)
    }

    func testOffBodyScoreWorksWithoutContactBit() {
        // The C061602F case: no contact bit ever. Signal cues alone must reach
        // the threshold, including when streams are DEAD (nil quality), not
        // merely poor.
        XCTAssertEqual(StandbyPolicy.offBodyScore(
            contact: nil, ecgPoor: true, rrBad: true, still: true), 3)
        XCTAssertEqual(StandbyPolicy.offBodyScore(
            contact: nil, ecgPoor: false, rrBad: false, still: true), 0,
            "stillness with a live heartbeat is sleep, and carries no off-body weight at all")
    }

    func testStillSleeperWithLiveHeartbeatIsNotOffBody() {
        // The overnight case. A sleeper is motionless for hours, and electrode
        // contact degrades across a night (dry textile electrodes: ~45% of an
        // overnight recording is class 1–2). ECG quality dips while RR stays
        // good — a live heartbeat. A strap on a bedside table has no heartbeat
        // at all, so stillness here means asleep, not doffed.
        XCTAssertLessThan(StandbyPolicy.offBodyScore(
            contact: nil, ecgPoor: true, rrBad: false, still: true), 2,
            "a motionless sleeper with good RR must not be dropped into standby")
    }

    func testPoorContactCannotBeOverruledByNumericRR() {
        XCTAssertGreaterThanOrEqual(StandbyPolicy.offBodyScore(
            contact: false, ecgPoor: true, rrBad: false, still: true), 3)
    }

    func testStillnessStillCountsWhenTheHeartbeatIsGone() {
        // Doffed and set down: no RR, no ECG, dead still. Unchanged.
        XCTAssertGreaterThanOrEqual(StandbyPolicy.offBodyScore(
            contact: nil, ecgPoor: true, rrBad: true, still: true), 3)
    }

    // Shorthand: a physiologically-consistent frame (rr ≈ 60000/bpm).
    private func plausible(_ gate: inout StandbyResumeGate, bpm: Int,
                           at seconds: TimeInterval) -> Bool {
        gate.step(contact: nil, bpm: bpm, rrIntervalsMs: [60000 / bpm],
                  secondsInStandby: seconds)
    }

    func testResumeGateContactFastPath() {
        var gate = StandbyResumeGate()
        XCTAssertTrue(gate.step(contact: true, bpm: 62, rrIntervalsMs: [950],
                                secondsInStandby: 1),
                      "the authoritative bit resumes instantly, even inside the grace window")
    }

    func testResumeGateNeedsARunOfPlausibleFramesWithoutContact() {
        var gate = StandbyResumeGate()
        XCTAssertFalse(plausible(&gate, bpm: 64, at: 20))
        XCTAssertFalse(plausible(&gate, bpm: 66, at: 21))
        XCTAssertFalse(plausible(&gate, bpm: 65, at: 22))
        XCTAssertTrue (plausible(&gate, bpm: 65, at: 23))
    }

    func testResumeGateImplausibleFrameResetsTheRun() {
        var gate = StandbyResumeGate()
        _ = plausible(&gate, bpm: 64, at: 20)
        _ = gate.step(contact: nil, bpm: 0, rrIntervalsMs: [],
                      secondsInStandby: 21)   // off-body beacon frame
        _ = plausible(&gate, bpm: 64, at: 22)
        _ = plausible(&gate, bpm: 65, at: 23)
        XCTAssertFalse(plausible(&gate, bpm: 65, at: 24),
                       "run restarted — only three plausible frames since the reset")
    }

    // MARK: - Diagnostics export visibility
    //
    // `BLEDiag` has written real evidence to a durable file since the ACC
    // watchdog work — connect failures, PMD start results, raw CP bytes —
    // and none of it was ever retrievable. Every report so far (Kate's
    // included) has been reverse-engineered from a chart screenshot because
    // there was no way to see what the BLE stack actually did. This is the
    // visibility gate for the Settings row that fixes that: hidden when
    // there's nothing to share, so a fresh install or a freshly-rotated log
    // doesn't offer an empty file.

    func testDiagExportIsHiddenWhenTheFileHasNeverBeenWritten() {
        XCTAssertFalse(BLEDiagExport.isAvailable(fileSize: nil))
    }

    func testDiagExportIsHiddenForAnEmptyFile() {
        XCTAssertFalse(BLEDiagExport.isAvailable(fileSize: 0))
    }

    func testDiagExportIsAvailableOnceSomethingHasBeenLogged() {
        XCTAssertTrue(BLEDiagExport.isAvailable(fileSize: 42))
    }

    // MARK: - Standby resume: genuine gap vs continuous data
    //
    // Forwarding plausible RR during standby (above) stopped a brief
    // misclassification from costing data — but it also means a GENUINE
    // standby, where the strap really was off for real minutes, now bridges
    // that real gap silently: the last beat before removal and the first
    // beat after re-donning sit directly adjacent in the RR array, with no
    // marker between them. PRSA reads that seam as one ordinary beat-to-beat
    // step, and with few beats yet in the post-gap window, that one
    // artificial jump can dominate Vagal Tone/Throttle's average — exactly
    // the spike reported right where a "no signal" band ends.
    //
    // The fix distinguishes the two cases by the one signal that actually
    // tells them apart: whether a beat was forwarded recently. Continuous
    // misclassification keeps forwarding throughout, so the gap since the
    // last one stays tiny. A genuine standby forwards nothing for the whole
    // real gap, so it doesn't.

    func testStandbyGapPolicyDoesNotClearAfterContinuousForwarding() {
        // ~1 Hz cadence; a couple of seconds since the last beat is normal.
        XCTAssertFalse(StandbyGapPolicy.shouldClearOnResume(secondsSinceLastForwardedBeat: 2))
    }

    func testStandbyGapPolicyClearsAfterARealGap() {
        XCTAssertTrue(StandbyGapPolicy.shouldClearOnResume(secondsSinceLastForwardedBeat: 180))
    }

    func testStandbyGapPolicyClearsWhenNothingWasEverForwarded() {
        // First connection of a session, or a buffer that was already empty —
        // clearing is a safe no-op, and treating "unknown" as "assume a gap"
        // is the conservative direction to be wrong in.
        XCTAssertTrue(StandbyGapPolicy.shouldClearOnResume(secondsSinceLastForwardedBeat: nil))
    }

    // MARK: - Single-frame plausibility (forwarding during standby)
    //
    // `StandbyResumeGate.isPlausible` decides "has standby genuinely ended,"
    // and rightly demands a RUN of good frames so a burst of doffing noise
    // can't fake a resume. But that same bar was, until now, also the reason
    // real beats from a worn-and-misclassified strap were thrown away one
    // frame at a time: `didUpdateValueFor` returned before ever forwarding
    // RR while `inStandby`, so a stretch of perfectly good data was deleted
    // the instant the (possibly wrong) classification fired.
    //
    // `isPhysiologicallyPlausible` is the single-frame half of that check —
    // the one that needs no history — so it can gate "is this frame worth
    // keeping" independently of "has standby actually ended."

    func testSingleFramePlausibilityAcceptsAnOrdinaryRestingBeat() {
        XCTAssertTrue(StandbyResumeGate.isPhysiologicallyPlausible(bpm: 65, rr: [923]))
    }

    func testSingleFramePlausibilityRejectsAZeroBPMFrame() {
        // The H10's tell for doffed: bpm reports 0 within seconds.
        XCTAssertFalse(StandbyResumeGate.isPhysiologicallyPlausible(bpm: 0, rr: []))
    }

    func testSingleFramePlausibilityRejectsRRThatDoesNotExplainTheBPM() {
        // 60 bpm implies ~1000 ms RR; 400 ms is a different heart entirely —
        // the signature of noise, not a slow or fast real beat.
        XCTAssertFalse(StandbyResumeGate.isPhysiologicallyPlausible(bpm: 60, rr: [400]))
    }

    func testSingleFramePlausibilityRejectsNonHumanRRIntervals() {
        XCTAssertFalse(StandbyResumeGate.isPhysiologicallyPlausible(bpm: 70, rr: [50]))
    }

    func testResumeGateExplicitOffBodyNeverResumes() {
        var gate = StandbyResumeGate()
        for i in 0..<6 {
            XCTAssertFalse(gate.step(contact: false, bpm: 70, rrIntervalsMs: [857],
                                     secondsInStandby: TimeInterval(20 + i)),
                           "contact=false is authoritative — plausible-looking noise loses")
        }
    }

    func testNegativeContactResetsUnknownContactResumeRun() {
        var gate = StandbyResumeGate()
        for second in 20...22 { XCTAssertFalse(plausible(&gate, bpm: 70, at: Double(second))) }
        XCTAssertFalse(gate.step(contact: false, bpm: 70, rrIntervalsMs: [857], secondsInStandby: 23))
        for second in 24...26 { XCTAssertFalse(plausible(&gate, bpm: 70, at: Double(second))) }
        XCTAssertTrue(plausible(&gate, bpm: 70, at: 27))
    }

    /// The override must not rescue a strap that is actually off. A doffed
    /// H10 stops reporting a human heart within seconds, so there is no run
    /// of plausible frames for it to accumulate.
    func testADoffedStrapIsNeverRescuedByTheOverride() {
        var gate = StandbyResumeGate()
        for i in 0..<60 {
            XCTAssertFalse(gate.step(contact: false, bpm: 0, rrIntervalsMs: [],
                                     secondsInStandby: TimeInterval(20 + i)),
                           "no heartbeat, no resume")
        }
    }

    func testResumeGateIgnoresNoiseDuringEntryGrace() {
        // Doffing produces seconds of electrode noise that can masquerade as
        // beats — the flapping Alex saw. Non-contact evidence inside the grace
        // window counts for nothing, not even toward the run.
        var gate = StandbyResumeGate()
        XCTAssertFalse(plausible(&gate, bpm: 64, at: 1))
        XCTAssertFalse(plausible(&gate, bpm: 64, at: 3))
        XCTAssertFalse(plausible(&gate, bpm: 64, at: 5))
        XCTAssertFalse(plausible(&gate, bpm: 64, at: 9),
                       "first counted frame is after the grace — run is 1, not 4")
    }

    func testResumeGateRejectsBeatsThatDontExplainTheBPM() {
        // Noise RR wanders independently of the reported bpm; real straps agree.
        var gate = StandbyResumeGate()
        for i in 0..<6 {
            XCTAssertFalse(gate.step(contact: nil, bpm: 65, rrIntervalsMs: [400],
                                     secondsInStandby: TimeInterval(20 + i)),
                           "rr 400 ms claims 150 bpm while the frame says 65 — noise")
        }
    }

    func testResumeGateRejectsErraticBPMJumps() {
        var gate = StandbyResumeGate()
        _ = plausible(&gate, bpm: 60,  at: 20)
        _ = plausible(&gate, bpm: 130, at: 21)   // +70 bpm in one second: not a heart
        _ = plausible(&gate, bpm: 129, at: 22)
        _ = plausible(&gate, bpm: 128, at: 23)
        XCTAssertFalse(plausible(&gate, bpm: 127, at: 24),
                       "the jump frame resets the run — three consistent frames since is not enough")
        XCTAssertTrue(plausible(&gate, bpm: 126, at: 25),
                      "four consistent frames after the jump resume")
    }

    // MARK: - Skin contact display (strap may not report the flag)

    func testSkinContactLabels() {
        XCTAssertEqual(SkinContactPolicy.label(contact: true,  ecgLive: false), "on skin")
        XCTAssertEqual(SkinContactPolicy.label(contact: false, ecgLive: true),  "off-body")
        XCTAssertEqual(SkinContactPolicy.label(contact: nil,   ecgLive: true),  "not reported")
        XCTAssertEqual(SkinContactPolicy.label(contact: nil,   ecgLive: false), "not reported")
    }

    // MARK: - Device ranking (nearest-first scan list)

    func testDeviceRankingAppendsNewDevicesSortedByRSSI() {
        let far = UUID(), near = UUID()
        var list = DeviceRanking.merge([], id: far, name: "Polar H10 A", rssi: -60)
        list = DeviceRanking.merge(list, id: near, name: "Polar H10 B", rssi: -40)
        XCTAssertEqual(list.map(\.id), [near, far], "Strongest signal must be first")
    }

    func testDeviceRankingSmoothsRepeatReadings() {
        let id = UUID()
        var list = DeviceRanking.merge([], id: id, name: "Polar H10", rssi: -60)
        list = DeviceRanking.merge(list, id: id, name: "Polar H10", rssi: -30)
        // EMA (α = 0.3): -60 × 0.7 + -30 × 0.3 = -51, not a raw jump to -30
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0].rssi, -51)
    }

    func testDeviceRankingResortsWhenUpdatedDeviceOvertakes() {
        let stable = UUID(), approaching = UUID()
        var list = DeviceRanking.merge([], id: stable, name: "A", rssi: -40)
        list = DeviceRanking.merge(list, id: approaching, name: "B", rssi: -70)
        XCTAssertEqual(list.first?.id, stable)
        // The phone moves toward B: strong readings pull its EMA past A's -40.
        for _ in 0..<4 {
            list = DeviceRanking.merge(list, id: approaching, name: "B", rssi: -20)
        }
        XCTAssertEqual(list.first?.id, approaching,
                       "List must re-sort when an updated device becomes strongest")
        XCTAssertEqual(list.count, 2)
    }

    func testDeviceRankingIgnoresInvalidRSSI() {
        // CoreBluetooth reports 127 when RSSI is unavailable.
        let known = UUID(), unknown = UUID()
        var list = DeviceRanking.merge([], id: known, name: "A", rssi: -50)
        list = DeviceRanking.merge(list, id: known, name: "A", rssi: 127)
        XCTAssertEqual(list[0].rssi, -50, "Invalid reading must not disturb the EMA")
        list = DeviceRanking.merge(list, id: unknown, name: "B", rssi: 127)
        XCTAssertEqual(list.count, 1, "A device with no valid reading yet cannot be ranked")
    }

    // MARK: - Battery alert (below 5% → warn once a day)

    func testBatteryAlertFiresBelowThreshold() {
        XCTAssertTrue(BatteryAlertPolicy.shouldNotify(
            level: 4, lastNotified: nil, now: Date(timeIntervalSince1970: 1_000_000)))
    }

    func testBatteryAlertQuietAtOrAboveThreshold() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertFalse(BatteryAlertPolicy.shouldNotify(level: 5, lastNotified: nil, now: now),
                       "5% is not below 5%")
        XCTAssertFalse(BatteryAlertPolicy.shouldNotify(level: 80, lastNotified: nil, now: now))
    }

    func testBatteryAlertThrottledWithinADay() {
        // Background reconnects re-read the battery char every cycle — without
        // the throttle a dying cell would ping on every reconnect.
        let now = Date(timeIntervalSince1970: 1_000_000)
        let anHourAgo = now.addingTimeInterval(-3600)
        XCTAssertFalse(BatteryAlertPolicy.shouldNotify(level: 3, lastNotified: anHourAgo, now: now))
    }

    func testBatteryAlertFiresAgainAfterADay() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let overADayAgo = now.addingTimeInterval(-86_401)
        XCTAssertTrue(BatteryAlertPolicy.shouldNotify(level: 3, lastNotified: overADayAgo, now: now))
    }

    func testBatteryCriticalClassification() {
        XCTAssertTrue(BatteryAlertPolicy.isCritical(4))
        XCTAssertFalse(BatteryAlertPolicy.isCritical(5))
        XCTAssertFalse(BatteryAlertPolicy.isCritical(nil), "No reading yet is not an alert")
    }

    // MARK: - DataBuffer

    @MainActor
    func testDataBufferArtifactRejection() async {
        let buf = DataBuffer()
        // Append both valid and artifact RR intervals
        await buf.appendRR([800, 200, 800, 2500, 800])   // 200 and 2500 are artifacts
        let snap = await buf.snapshot()
        XCTAssertEqual(snap.rr.count, 3, "Artifacts should be rejected on append")
    }
}

/// A system relaunch for Bluetooth state restoration starts the app in the
/// background with no scene phase change to follow. The foreground flag must
/// come from the launch state, or the app runs its on-screen workload in the
/// background until iOS stops it.
final class LaunchForegroundTests: XCTestCase {
    func testBackgroundLaunchIsNotForeground() {
        XCTAssertFalse(LaunchForeground.isForeground(.background))
    }

    func testNormalColdLaunchIsForeground() {
        // A tap-to-open cold launch is still `.inactive` while `init` runs.
        XCTAssertTrue(LaunchForeground.isForeground(.inactive))
        XCTAssertTrue(LaunchForeground.isForeground(.active))
    }
}
