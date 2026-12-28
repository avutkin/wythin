# Russian language switch integration

Goal: bring the previously implemented language selector and Russian interface onto current main, preserving recording, Health and activity performance fixes.

Reference design: ../specs/2026-11-28-app-languages-design.md. The current request authorizes implementation and verification. Publication is separate.

- [x] Recover existing implementation c2683ad and create an isolated worktree from main 693604e.
- [x] Resolve integration conflicts, retaining current asynchronous activity loaders and prepared chart data.
- [x] Check compiler-extracted strings and app-owned dynamic copy; translate new UI since the original implementation.
- [x] Verify real bundled translations, preference persistence, language switching, unchanged user titles and current Health integration.
- [x] Run iOS suite, server language tests and catalog validation; review changes.

Decisions: retain previously requested Italian alongside System Default, English and Russian. Keep English storage IDs and user-written text intact. Do not reset root identity when switching language. The dormant Live Activity source is not a configured product target and is not part of the shipped UI.

Verification ledger: initial build exposed a missing locale dependency after HealthActivitySourceView was split from HealthActivityDetailView; added it to the actual presenting view. Initial catalog check exposed missing Recording segment. New real-bundle regression test covers recent Activity and Health copy.

## Final verification

- Catalog: 2,188 Russian/Italian entries, 973 compiler/dynamic source keys checked, no missing translations or placeholder mismatches. Coverage now decodes Swift Unicode escapes and reads dynamic MetricInfo help text; CI runs this check after the build.
- Real-bundle regressions reproduced missing current Activity/Health copy and metric-help text before the additions; both pass now. Sensor error wrapper test verifies language selection while retaining opaque OS diagnostic details.
- Full signed iOS suite: 2,109 executed, 2 skipped, 0 failures (2,107 passed). Evidence: /private/tmp/wythin-russian-switch-final.log and /private/tmp/wythin-russian-switch-final.xcresult.
- Server insight suite: 87 passed against an isolated temporary UTF-8 PostgreSQL database; no real AI calls. Evidence: /private/tmp/wythin-language-server-tests.log. Temporary database stopped after tests.
- An earlier unsigned simulator run failed two background transport tests because the background network service rejected the unsigned host. Both passed with the normal simulator signing configuration, followed by the clean full suite above.
- Independent review found missing dynamic metric-help keys and raw Health/chart labels/units. Fixed both, then ran the full suite. Also localized battery notification and canonical Bluetooth error wrappers without changing diagnostic/recovery values.
- Manual Simulator interaction: opened Settings, chose Русский from the actual picker, observed immediate translation in place with Settings still open; visited Live and verified translated metric names, weekday names, units, timescale buttons and tabs. Screenshots inspected for clipping; headings wrap correctly.
- Persistence and cache isolation are covered by AppLanguageTests. Physical BLE/timer continuity is not claimed as a device endurance test. Existing user text, historical AI prose and canonical identifiers are preserved. The dormant widget source remains excluded because there is no widget product target.
- No release, main-branch merge, phone installation or production-server deployment performed in this task.
