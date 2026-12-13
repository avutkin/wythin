# Off-body Contact Authority Implementation Plan

> Execute inline; use an independent whole-change code review before merging.

**Goal:** Stop false recording and ECG/ACC streaming from a removed H10 even when it emits plausible HR/RR.
**Architecture:** Contact-first entry, admission and resume policies; invalidate measurement generations on negative contact; retain the HR control link.
**Tech Stack:** Swift, CoreBluetooth, Combine, XCTest.
**Spec:** ../specs/2026-12-12-off-body-contact-authority-design.md

## Global Constraints
- Preserve five-second strong and 45-second borderline dwell, four-second contact expiry and connection fencing.
- No data deletion, formula changes, fake historical reconstruction or unrelated worktree edits.
- Full WythinTests before merge; tools/ship.sh only for release and phone installation.

## Review Focus
- Continuous plausible off-body packets must neither block standby nor resume it.
- Pending metrics/queued samples may not survive the negative-contact transition.
- Control notifications continue while data admission stops, including in background.
- Old/replaced connection callbacks and expired negative contact cannot stop a healthy new connection.
- Unsupported-contact and motionless on-body recording still function.

### Task 1: Reproduce and repair
Files: BLEService.swift, AppEnvironment.swift, LiveView.swift, BLETests.swift.
- [x] RED: sustained negative contact with plausible HR/RR enters standby; one-hour noise cannot resume; presentation masks fresh-looking noise.
- [x] Implement contact-first decisions, no standby forwarding, immediate recording admission and generation invalidation; evaluate off-body on control callbacks independent of admitted measurements.
- [x] Test genuine publisher/scope and buffer generation behavior, supported contact regain, unknown contact and stale contact.
- [x] Focused GREEN and full suite; independent review and repair.

### Task 2: Release and physical verification
- [x] Merge/push reviewed source; ship TestFlight and phone through tools/ship.sh.
- [ ] Verify installed build; while H10 remains removed verify standby, stopped ECG/ACC and no new saved metrics.
- [ ] Verify actual rewear only with user confirmation of physical action. Record limits honestly.

## Verification ledger

- Core RED: all three new tests failed on build169 source; a one-hour plausible off-body fixture falsely resumed 224 times. Log: /private/tmp/wythin-offbody-authority-red.log.
- First focused execution was blocked twice by iOS Simulator Busy/preflight launch errors. Explicit simctl boot + bootstatus resolved the environment issue; these were not passing test runs.
- Focused code run: 178 tests, four assertions failed in one new integration fixture because real CBCentralManager changed state during its await. Moved all buffer awaits before constructing the real BLEService; publisher assertions now execute in one MainActor turn.
- Independent review found two important receipt/actor races: a false-to-true receipt could erase unprocessed contact loss, and a queued old positive could restart PMD after newer negative contact. Added a monotonic delegate contact-loss epoch, receipt-time admission token, and fresh/latest-contact resume guard.
- Review regressions verified RED with controlled local mutation: loss epoch and resume guard disabled, then 5 assertions failed across the three expected regression tests; scope/metric integration fixture passed. Log: /private/tmp/wythin-offbody-authority-review-red.log. Restored fix before any full suite or shipping.
- Ruling: explicit poor contact pauses recording even with plausible numbers, as required by the user; the old dry-electrode override is removed. Unknown contact retains the existing fallback.
- Deferred minor: optional raw archive source/session fencing predates this change and is dormant behind RawArchiveFeature.isAvailable=false. Contact/standby admission is applied, but raw rollout requires source fencing before enabling that feature.
- The earlier 18:03–19:03 endurance result was annotated with the user's confirmation that H10 had been removed at approximately 17:50. It is not evidence of valid on-body physiological capture.

- Final corrected tree: full WythinTests passed 2,098 tests, 2 opt-in skips, 0 failures; BLETests passed 179. Evidence: /private/tmp/wythin-offbody-authority-full.log. Both important review regressions are GREEN in that run.

## Release 170

- Fix source: 2dea1d6. Build-number commit: 9e32499. Both on origin/main.
- tools/ship.sh testflight and tools/ship.sh phone completed; each independently passed the full suite. Archive and export succeeded.
- Independent ASC verification: build 25dbcf36-16e6-4c40-833e-5e01e3242c1a is VALID, encryption=false, IN_BETA_TESTING internally, autoNotify=true. External state READY_FOR_BETA_SUBMISSION; no external group assignment.
- Device inventory confirms version 1.1 build 170. Installation succeeded, but launch was refused while iPhone was locked; physical verification awaits the user's one-time app opening.
- Logs: /private/tmp/wythin-offbody-authority-testflight.log, /private/tmp/wythin-offbody-authority-phone.log; ASC/device evidence: /private/tmp/wythin-offbody-physical-check.

- At 19:45 Los Angeles, process inventory confirms Wythin is not running yet after installation. The user has been asked to open it once, with H10 still removed, then lock the phone. No physical standby-success claim is made before that step. Prepared five-minute monitor: /private/tmp/wythin-offbody-physical-monitor.py (not started).
- Release dSYM UUID: 5FDB9F3E-C7D0-324A-BF3F-31086C932532.
