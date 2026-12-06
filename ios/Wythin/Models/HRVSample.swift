import Foundation
import SwiftData

/// Automatic capture is a continuous stream, not a session with an end time.
/// Keep its samples independently queryable so a multi-day recording does not
/// retain an ever-growing `HRVSession.samples` relationship in memory. An
/// explicitly started session still owns its samples for session upload.
@MainActor
enum MetricSampleStore {
    static func persist(_ sample: HRVSample, session: HRVSession?,
                        context: ModelContext) throws {
        if let session {
            session.samples.append(sample)
        } else {
            context.insert(sample)
        }
        try context.save()
    }
}

/// One metrics tick (~2 s snapshot) within a session.
@Model
final class HRVSample {
    /// Phone zone at capture; nil means historical location is unknown.
    var timezone:       String?
    var timestamp:      Date
    /// nil = legacy cursor migration, 0 = pending, 1 = server acknowledged.
    /// New rows are identified independently of wall-clock timestamp ordering.
    var cloudUploadState: Int?
    var meanBPM:        Float?
    var hrvMeanBPM:     Float? // optional for additive SwiftData migration
    var rmssd:          Float?
    var sdnn:           Float?
    var pnn50:          Float?
    var lfHF:           Float?
    /// Captured 0–100 dial. Optional for stores predating this field.
    var stressBalance:  Float?
    var rsaMs:          Float?
    var rsaIdx:         Float?
    var coherence:      Float?
    var cbi:            Float?
    var breathBPM:      Float?
    var ieRatio:        Float?   // BreathPhases.meanIE
    var dfa1:           Float?
    var signalQuality:  Float?
    var rrInvalidRate:   Float?   // fraction of RR dropped as implausible
    var rrCorrectedRate: Float?   // fraction of RR interpolated (missed/extra beat)
    var ecgQualityTier:  Int?     // SignalQualityTier.rawValue (0 poor…2 good)
    var rcmse:          Float?
    var pip:            Float?
    var ials:           Float?
    /// HR Fragmentation: % of beats in short segments, and Heart Rate
    /// Asymmetry (Guzik's Index, %). Optional attributes on a plain @Model, so
    /// SwiftData migrates existing stores — nil on every sample recorded
    /// before these existed. Not synced, so a cloud restore leaves them nil.
    var pss:            Float?
    var hra:            Float?
    /// QT Variability Index. Optional attribute, so SwiftData migrates.
    var qtvi:           Float?
    var dc:             Float?
    /// Acceleration Capacity (ms), DC's mirror. Optional attribute on a plain
    /// @Model, so SwiftData migrates existing stores automatically — nil on
    /// every sample recorded before this existed. Not synced to the server
    /// yet, so a cloud restore leaves it nil; can be added without migration.
    var ac:             Float?
    var motion:         Float?   // SD of ACC vector magnitude (mg) — stillness
    /// Body position from the gravity direction (`BodyPosition.rawValue`), and
    /// the confidence of that call. Optional so existing stores migrate without
    /// a schema break; nil on every sample recorded before this existed and on
    /// any window the sensor was moving through.
    var bodyPositionRaw:    Int?
    var positionConfidence: Float?
    var vti:            Float?   // ln(RMSSD)
    var ulfPower:       Float?   // ms²  (ULF < 0.003 Hz)
    var vlfPower:       Float?   // ms²  (VLF 0.003–0.04 Hz)
    var lfPower:        Float?   // ms²
    var hfPower:        Float?   // ms²
    /// `BreathSource.rawValue` — which channel produced `breathBPM` (0 = ACC
    /// measured, 1 = EDR estimated). Optional attribute on a plain @Model, so
    /// SwiftData migrates existing stores automatically. Deliberately not
    /// synced to the server yet; can be added later without a migration.
    var breathSourceRaw: Int?

    init(from tick: MetricsTick, timezone: String? = TimeZone.autoupdatingCurrent.identifier) {
        self.timezone = timezone
        self.cloudUploadState = 0
        self.timestamp  = tick.timestamp
        self.meanBPM    = tick.meanBPM
        self.hrvMeanBPM = tick.hrvMeanBPM
        self.rmssd      = tick.rmssd
        self.sdnn       = tick.sdnn
        self.pnn50      = tick.pnn50
        self.lfHF       = tick.lfHF
        self.stressBalance = AutonomicCompute.compute(tick: tick, baseline: nil).map { $0.sns * 100 }
        self.rsaMs      = tick.rsaMs
        self.rsaIdx     = tick.rsaIdx
        self.coherence  = tick.coherenceScore
        self.cbi        = tick.cbi
        self.breathBPM  = tick.breathBPM
        self.ieRatio    = tick.breathPhases?.meanIE
        self.dfa1          = tick.dfa1
        self.signalQuality = tick.signalQuality
        self.rrInvalidRate   = tick.rrInvalidRate
        self.rrCorrectedRate = tick.rrCorrectedRate
        self.ecgQualityTier  = tick.ecgQuality?.tier.rawValue
        self.rcmse         = tick.rcmse
        self.pip           = tick.pip
        self.ials          = tick.ials
        self.pss           = tick.pss
        self.hra           = tick.hra
        self.qtvi          = tick.qtvi
        self.dc            = tick.dc
        self.ac            = tick.ac
        self.motion        = tick.motion
        self.bodyPositionRaw    = tick.bodyPosition?.rawValue
        self.positionConfidence = tick.positionConfidence
        self.vti        = tick.vti
        self.breathSourceRaw = tick.breathSource?.rawValue
        self.ulfPower   = tick.ulfPower
        self.vlfPower   = tick.vlfPower
        self.lfPower    = tick.lfPower
        self.hfPower    = tick.hfPower
    }

    /// Restore initializer: exactly the fields continuous sync uploads, so a
    /// cloud read-back round-trips to the same shape it left in. Everything
    /// sync never carried (powers, position…) stays nil — restored history is
    /// chart-and-baseline grade, not raw-signal grade.
    ///
    /// `motion` and the quality triad are the exceptions, and default to nil
    /// so a page uploaded before they were carried still restores. Motion is
    /// here because the sleep pipeline cannot be reproduced without it; the
    /// quality fields are here because without them a restored night cannot
    /// be told apart from a garbage one — the whole point of carrying them.
    init(cloudTs: Date,
         meanBPM: Float?, rmssd: Float?, sdnn: Float?, pnn50: Float?,
         lfHF: Float?, rsaMs: Float?, coherence: Float?, cbi: Float?,
         breathBPM: Float?, dfa1: Float?, rcmse: Float?, pip: Float?,
         dc: Float?, vti: Float?, motion: Float? = nil,
         signalQuality: Float? = nil, rrInvalidRate: Float? = nil, ecgQualityTier: Int? = nil, timezone: String? = nil, stressBalance: Float? = nil, hrvMeanBPM: Float? = nil) {
        self.timezone = timezone
        self.cloudUploadState = 1
        self.timestamp = cloudTs
        self.meanBPM   = meanBPM
        self.hrvMeanBPM = hrvMeanBPM
        self.rmssd     = rmssd
        self.sdnn      = sdnn
        self.pnn50     = pnn50
        self.lfHF      = lfHF
        self.stressBalance = stressBalance
        self.rsaMs     = rsaMs
        self.coherence = coherence
        self.cbi       = cbi
        self.breathBPM = breathBPM
        self.dfa1      = dfa1
        self.rcmse     = rcmse
        self.pip       = pip
        self.dc        = dc
        self.vti       = vti
        self.motion    = motion

        self.ac = nil
        self.rsaIdx = nil; self.ieRatio = nil
        self.signalQuality  = signalQuality
        self.breathSourceRaw = nil
        self.rrInvalidRate   = rrInvalidRate
        self.rrCorrectedRate = nil
        self.ecgQualityTier  = ecgQualityTier
        self.ials = nil
        self.pss = nil; self.hra = nil; self.qtvi = nil
        self.bodyPositionRaw = nil; self.positionConfidence = nil
        self.ulfPower = nil; self.vlfPower = nil; self.lfPower = nil; self.hfPower = nil
    }

    /// Older local rows can still upload the same dial their charts display.
    var stressBalanceValue: Float? {
        LiveMetric.stressBalance.value(MetricsHistoryPoint(from: self))
    }

    /// Convenience initializer covering the fields the anchor pipeline reads,
    /// mirroring `MetricsHistoryPoint.init(anchorTestTimestamp:)` — so
    /// `AnchorBackfill` can be exercised against a real store without standing
    /// up a whole `MetricsTick`. Unlisted fields stay nil.
    init(
        anchorTestTimestamp: Date,
        meanBPM: Float? = nil,
        vti: Float? = nil,
        rmssd: Float? = nil,
        sdnn: Float? = nil,
        dc: Float? = nil,
        pip: Float? = nil,
        dfa1: Float? = nil,
        breathBPM: Float? = nil,
        motion: Float? = nil,
        signalQuality: Float? = nil,
        rrInvalidRate: Float? = nil,
        ecgQualityTier: Int? = nil,
        timezone: String? = nil
    ) {
        self.timezone = timezone
        self.cloudUploadState = 0
        self.timestamp = anchorTestTimestamp
        self.meanBPM   = meanBPM
        self.vti       = vti
        self.rmssd     = rmssd
        self.sdnn      = sdnn
        self.dc        = dc
        self.ac        = nil
        self.pip       = pip
        self.dfa1      = dfa1
        self.breathBPM = breathBPM
        self.motion    = motion
        self.signalQuality  = signalQuality
        self.rrInvalidRate  = rrInvalidRate
        self.ecgQualityTier = ecgQualityTier

        self.pnn50 = nil; self.lfHF = nil; self.rsaMs = nil; self.rsaIdx = nil
        self.coherence = nil; self.cbi = nil; self.ieRatio = nil
        self.rrCorrectedRate = nil; self.rcmse = nil; self.ials = nil
        self.pss = nil; self.hra = nil; self.qtvi = nil
        self.breathSourceRaw = nil
        self.ulfPower = nil; self.vlfPower = nil; self.lfPower = nil; self.hfPower = nil
    }
}
