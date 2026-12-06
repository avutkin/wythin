# RR quality and continuity repair

Goal: repair the December 6 disappearance of recorded charts without accepting corrupt HRV.
Base: shipped build 166, e3624ac. No deployment is part of this change.

Approach: retain current pulse separately from the mean pulse of the cleaned RR window. Use the latter for the existing 0.30 plausibility rule; keep the legacy fallback for older samples. Carry the optional reference through local persistence and cloud sync/restore. Show pulse with its own finite/range gate. At ingestion, an RR receipt gap longer than the five-second freshness window starts a new RR/BPM window and excludes the boundary beat; preserve ECG/ACC and generation ordering.

Alternatives rejected: raising/removing the quality threshold would expose the previously caught artifacts; bridging lines would conceal missing observations. The sensor-side reason for the 08:53 outage remains unproven and requires ble-diag.log.

- [x] Reproduce mismatched-window rejection and RR-gap concatenation in tests; observe failure.
- [x] Add optional HRV window reference and carry through models, upload and restore.
- [x] Separate the pulse chart from the HRV gate.
- [x] Reset RR/BPM on short receipt discontinuities; exclude the boundary interval.
- [x] Verify focused tests, cloud roundtrip, existing artifact rejection, and full iOS suite.
- [x] Review diff and report residual sensor diagnostic requirement.


## Investigation and verification

- Dec 6 08:07:51 Los Angeles: current BPM jumped while the long-window RMSSD was effectively unchanged; the current-BPM plausibility gate excluded saved observations. RR, ECG and saves remained continuous. Legacy rows retain the conservative old rule because their matching window mean is not reconstructible.
- Read the paired owner's Wythin ble-diag.log and CaptureAudit directly, without installing or changing the phone app. At 08:53:33 decoded RR stopped; subsequent ten-second audit intervals still contained roughly 10 HR packets and 17–18 ECG packets but zero RR intervals. HR notification refreshes at 08:53:48 and subsequent reconnects did not immediately restore RR. First resumed saved observation: 08:55:43. This establishes a missing-RR episode, not a total BLE outage. Original notification bytes/waveform were not archived, so the reason the sensor omitted RR and the exact source of subsequent high variability remain unproven.
- Gap handling now excludes an uncertain boundary interval and resets RR/BPM for receipt discontinuities over five seconds without clearing independent ECG/ACC. This is a reproducible continuity defect repair, not a claim to cure the sensor's missing RR output.
- Pulse chart uses its own validity gate; the containing view also admits raw-history-only days.
- New optional same-window reference persists in SwiftData and uploads/exports/restores through the server. Server must be updated before release to retain this field in cloud copies; older server versions may ignore it. No production migration, release or phone install was performed.
- Red: three iOS regression tests failed on the original implementation; wire reference test failed before server change.
- Final iOS: 2050 tests, 2 skipped, 0 failures, signed simulator iOS 26.5. Initial unsigned simulator background transport failures disappeared with standard ad-hoc signing; both transport tests and the full suite then passed.
- Final server: 248 passed against a temporary isolated local PostgreSQL database.
- Independent review found and resolved the pulse-only-day chart container guard. No further confirmed issue.
