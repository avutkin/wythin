# Background CPU and activity speed implementation plan

> Execute Health synchronization inline and the independent projection/detail domains with dispatched agents; one final independent whole-branch review. Use TDD for each reproducible failure.

**Goal:** Stop demonstrated background CPU kills and make live/recovery activity opening responsive, then release the verified build.
**Architecture:** Bounded incremental Health synchronization, foreground-only historical preparation, efficient date coding, exact targeted projection queries and asynchronous activity snapshots.
**Tech stack:** SwiftData, Swift concurrency, SwiftUI, HealthKit, XCTest.
**Spec:** ../specs/2026-12-12-background-cpu-and-activity-speed.md

## Global constraints
- Preserve history, source anchors, upload acknowledgments, formulas, chart gaps and recording continuity rules.
- Keep iOS 17 compatibility. Do not claim recovery of samples never captured.
- One isolated worktree; no changes to other sessions. Only tools/ship.sh installs or archives.

## Review focus
- Locking during a read: optional work must stop cooperatively without advancing an uncommitted anchor.
- Same snapshot, deleted workout, edited dates and late Polar records must not produce stale activity admission.
- Active detail ends at current time; finishing/editing invalidates outstanding preparation.
- Recovery updates must neither block MainActor nor apply stale worker values to an edited entry.
- Cloud pause/deletion, retries and failures retain durable queues and eventual foreground completion.

### Task 1: Health CPU repair (root)
Files: HealthSyncCoordinator.swift, HealthRepository.swift, HealthTypes.swift; HealthSyncTests.swift, HealthRepositoryTests.swift, HealthMappingTests.swift.
- [x] Run existing baseline tests.
- [x] RED for background delta-only behavior, phase/budget interruption and large date/history coding cost.
- [x] Bound background work, defer context/analysis/presentation/archive, remove duplicate bootstrap and repeated formatter construction; preserve wire compatibility and transactional state.
- [x] Focused GREEN, record measurements.

### Task 2: Polar/Health projection CPU (projection_cpu)
Files: HealthActivityProjector.swift, ActivityWindowMaintenance.swift and tests.
- [x] RED for distant workouts with dense unrelated history, repeat/late-write correctness.
- [x] Exact targeted bounded reads, coalesced refresh and safe invalidation.
- [x] GREEN and performance evidence.

### Task 3: Activity tap and recovery latency (activity_speed)
Files: activity detail views, ActivitiesView/ActivityLogging, narrow reserveSpan code, new preparation helper/tests.
- [x] Trace tap through synchronous reads/rendering; RED responsiveness and live-window/stale-result tests.
- [x] Worker-owned contexts, merged snapshot reads, prepared metrics/charts, coalesced live/recovery updates and lazy rendering.
- [x] GREEN and opening/preparation measurements.

### Task 4: Integration and release (root)
- [x] Independent review; resolve findings with regressions.
- [x] Full WythinTests, git diff checks and successful Release archive validation through ship.sh.
- [x] Fetch/reconcile origin/main, commit/push verified changes, tools/ship.sh testflight and phone.
- [x] Verify actual build/version, processing, phone state; record endurance limitations.

## Evidence ledger
Base 9bc4e57, branch codex/background-lifecycle-audit. Device evidence under /private/tmp/wythin-lifecycle-evidence. Build166 HealthRepository.entries/HealthCoding.decoder; build168 HealthActivityProjector.recordedWorkoutIDs. Fifteen recording launches in 09:12–09:25 on December12. User explicitly authorized fixes and release; no repeated approval needed for integration and internal release. External tester assignment excluded unless separately authorized.

Task1 baseline: 35 focused tests, 0 failures (/private/tmp/wythin-health-baseline.log). Initial RED: background historical analysis/presentation, burst coalescing and foreground cancellation failed; date roundtrip took 0.854 s for 4000 dates. Budget RED: 2 tests, 5 assertions failed for expired-page commit/anchors. Final locked cached legacy formatters preserve millisecond rounding/parsing and finish the same performance fixture in 0.090 s. Wire variants, fractional precision and second carry are covered.


Final Health focus: 54 tests / 0 failures in /private/tmp/wythin-health-final-focused.log. Review-added regressions covered actual query cancellation (50ms injected budget), persisted scheduling fairness after a slow indivisible page, context marker atomicity on disconnect, expired recovery analysis continuation, cloud detail cancellation/cleanup and successful-send acknowledgment on lock. Foreground budget is a scheduling limit between atomic units; background uses a hard cooperative 2-second deadline and 30-second burst coalescing.

Projection: 22 tests / 0 failures, /private/tmp/wythin-projection-final-2.xcresult. Dense-gap four-pass fixture (120,000 irrelevant rows) completed in 0.020s; the original 70.9s run was under noisy simulator network retry load and is not an uncontaminated speedup ratio. The 1,001-workout/100,000-history case is 0.102s.

Activity: initial 76 focused tests passed; live windows, cancellable off-main preparation, coalesced recovery, preserved scoring windows. Timeline review added raw pre-bucket HR gaps and independent DC gaps; 21 timeline/detail tests passed. Finish/cancellation regressions reproduced and 30 focused tests passed. Final review found that asynchronous finish also needs a durable upload/insight barrier; this was completed before release with a durable optional marker, chronological upload barrier, insight gate, retry backoff and a persisted upload-selection revision for edits.

Integration snapshot: full suite passed 2,085 tests with 2 intentional skips and 0 failures in /private/tmp/wythin-lifecycle-full.log before final presentation generation and finish upload barrier changes. A fresh full run is required on the final tree before merge.


Final reviewed tree: full WythinTests passed 2,089 tests with 2 opt-in skips and 0 failures (72.1s test time), /private/tmp/wythin-lifecycle-release-full.log. The skips are RecordingBackgroundSmokeTests, requiring a loopback receiver and external app-background action; they were not claimed as run. Final paused-transport edit regression and sleep persistence: 23 tests / 0 failures, /private/tmp/wythin-watermark-edit-green.log. Disk-reopen, automatic retry and insight transport gates passed. Independent review reports no remaining blockers. No physical-device latency or long-duration background endurance claim is made from simulator tests.


## Release verification — December 12, 2026

- Fix commit: `0d163db`; monotonic build-number commit: `c9a9db7` on origin/main.
- `tools/ship.sh testflight` and `tools/ship.sh phone` both completed successfully, each running the full suite again without failures. Version is **1.1 (169)**.
- App Store Connect build `7f5b8cc6-9f8e-414b-b071-8f9023d51003`: `processingState=VALID`, `usesNonExemptEncryption=false`, `internalBuildState=IN_BETA_TESTING`, `autoNotifyEnabled=true`. External beta state remains `READY_FOR_BETA_SUBMISSION`; no external tester assignment was performed.
- Release archive `/tmp/wythin-ship-169.xcarchive` succeeded; arm64 dSYM UUID `7605FB6A-1669-38D0-93BC-3219845D60F9`.
- Device inventory independently confirmed bundle `com.alexutkin.wythin`, version `1.1`, build `169`. Process inventory confirmed Wythin running (PID 4963 at verification).
- Shipping logs: `/private/tmp/wythin-lifecycle-testflight.log` and `/private/tmp/wythin-lifecycle-phone.log`.
- Simulator performance/regressions, installation and launch are verified. Physical tap latency and long-duration locked-screen recording have not been measured in this release session.
