# Apple Health activities with Wythin recordings

User request: show only Health workouts recorded while Wythin was collecting
Polar H10 data, and emphasize the same before/during/after analysis as native
activities. This is a revision to the existing approved integration.

## Design and implementation choices

- Gate the journal projection on a persisted, plausible Polar heart-rate sample
  in `[workout.start, workout.end)`. A connection state, a Health measurement,
  or samples only before/after are insufficient. Partial recording is allowed;
  missing baseline/recovery remains missing. Use the existing pulse bounds
  (35–210 bpm); missing HRV must not erase evidence of recording.
- Reconcile existing projected entries by the same rule. Keep Health snapshots,
  annotations, source data and manual activities so later restored/delayed Polar
  recordings can make a workout eligible without re-importing Health history.
  This changes journal membership, not the separately consented Health archive.
- Keep filtering and calculations off the main actor. Use one timestamp-only,
  batched recording scan, preserve serialized maintenance/projection ordering, and coalesce
  updates after persisted Polar samples. Foreground and cloud restore recheck.
- Open the existing native activity detail (same measured classification), with
  an Apple Health source/notes sheet. Show the three Polar windows in the row.
  Health measurements remain separately labeled in the source sheet.

An import-time rejection would lose workouts when Polar restore arrives later;
a view-only filter would leave empty entries in journal queries and scores.
Projection reconciliation fits the existing storage separation.

## Steps

1. Add failing persistence tests for during-only admission, boundaries, missing
   pulse, old-row cleanup, annotation preservation and late recording arrival.
   Update pre-existing projection fixtures to include actual recorded data.
2. Implement shared eligibility checks in HealthActivityProjector; retain
   snapshots in ActivityWindowMaintenance and recheck when recording/restoration
   changes. Test reappearance, three-window calculations and stale-snapshot safety.
3. Reuse native detail views, expose Health source/notes secondarily, update row
   windows and settings copy. Update integration documentation.
4. Run focused Health/maintenance tests, whole WythinTests, independent review,
   and fix material findings. Publish and use tools/ship.sh phone if reachable.

## Review focus

No pre/post-only admission; no Apple Health samples in Polar tables; no lost
annotations when eligibility changes; late restore reopens settled summaries;
no main-thread scans or overlapping derived-data writers; existing manual and
sleep activities unchanged. Actual device data is not needed for unit tests.

## Evidence

- Initial admission/cleanup tests failed against the previous implementation;
  both pass with the filter. Late-recording test also failed before maintenance
  retained the Health snapshot and rechecked it.
- Review found per-workout full scans and an open-chart refresh gap before
  settlement. The on-disk benchmark reproduced **4.621 s** for 100,000 samples
  and 1,001 workouts. A single timestamp-only ordered enumeration replaces those
  lookups without changing the iOS 17 floor or migrating the schema.
- Regression tests reproduced missing observation notifications while
  `settledAt == nil`, and lost restore invalidation before Health bootstrap.
  Maintenance now publishes completion revisions and retains that invalidation.
- An unsigned full run executed 2,053 tests with two background NSURLSession
  failures (nsurlsessiond connection errors). Both affected transport tests
  passed with normal simulator signing. Final full verification uses signing.
- Final focused regressions passed; the same disk projection took **0.022 s**.
  The whole signed WythinTests suite then executed **2,056 tests**, **2 existing
  opt-in skips**, **0 failures**, including the background transport tests
  (`/tmp/wythin-health-polar-full-final.log`). Its disk benchmark took **0.018 s**.
- Independent review findings were addressed with the reproduced regressions;
  no deferred review findings. Published as **8bde7e1**, build **168**.
- `tools/ship.sh phone` repeated the full suite from main: **2,056 executed,
  2 existing skips, 0 failures**, then built and installed build 168 on the
  paired iPhone at **2026-12-07 19:32:23 America/Los_Angeles**. Build output and
  ship log confirm the artifact version and commit.
- Automatic launch was refused by the iPhone (the script suggests it may be
  locked). The user must open Wythin manually for startup reconciliation. Actual
  journal contents on the physical phone were not inspected in this session.
