# Additional app languages and TestFlight release

User request: publish the language selector in TestFlight, with Italian, Spanish and Chinese alongside Russian and English. Italian is already included in merged PR #11. Publication to the existing internal testing group is authorized.

Design: extend the existing native string catalog and language preference. Add Spanish (`es`, Español) and Simplified Chinese (`zh-Hans`, 简体中文). Simplified Chinese is the implementation choice stated to the user. Preserve immediate switching, stored preference, canonical data identifiers, user-written text and existing recordings. Keep language-specific insight caches isolated; extend the server language allowlist and prompts. No external testing group assignment.

Implementation and checks:

- [x] Translate every existing catalog key into Spanish and Simplified Chinese, retaining placeholders, units, uncertainty, brands and markup.
- [x] Extend language selection, automatic resolution, localized permission descriptions and server language support.
- [x] Validate complete catalog coverage and actual bundled translations; review representative UI and metric explanations.
- [x] Run focused language/server tests and the complete signed iOS suite.
- [x] Merge the verified change, release through tools/ship.sh testflight, and confirm Apple processing plus internal TestFlight availability.

Release preparation evidence: PR #11 merged as 56cdb09. All 2,109 iOS tests executed with 2 skipped and 0 failures after pinning the test scheme to English/US. Before that, existing English-text assertions inherited Russian simulator settings and failed; no product logic was bypassed. Current latest TestFlight build is 1.1 (170). Automatic CI runs for the superseded release were cancelled to prevent duplicate publication. The planned next build is 171, subject to the release script checking the latest build number again.

## Verification before release

- 2,188 complete translations per language. Catalog checks cover 973 compiler/dynamic source keys and preserve placeholders. All five compiled bundles exactly match every source translation and all four native permission descriptions.
- Full signed iOS suite: 2,111 executed, 2 skipped, 0 failures. Evidence: `/private/tmp/wythin-five-language-final.log`, `/private/tmp/wythin-five-language-final.xcresult`.
- Independent resource review sampled all 113 core/current-UI entries, 48 targeted safety/qualifier entries and 48 distributed longer text samples; structural checks covered all entries. Corrected Spanish incomplete-recovery wording to avoid implying a direction, and renamed the trend tab to Seguimiento. Focused AppLanguage tests after those copy corrections: 13 passed; final compiled-bundle comparison passed. Evidence: `/private/tmp/wythin-five-language-copy-check.log`.
- Server suite: 293 passed in an isolated PostgreSQL database, which was stopped. Four catalog-validator tests passed. Evidence: `/private/tmp/wythin-es-zh-server-tests.log`.
- Independent wiring review and scoped correction review found no remaining issues. Existing Russian/Italian values and English keys are unchanged.
- Visual inspection of the new languages could not be completed: the computer-use service repeatedly timed out selecting Simulator. The final app was installed/launched in a test simulator with a localhost server override; no visual pass is claimed. Earlier Russian switching was manually verified; new-language persistence, resolution, bundles, request headers and cache separation have automated coverage.
- Production preflight: clean `/opt/pulsar` prod branch at `21a6bac`; active `pulsar-api`. Its insight handler exactly matches pre-localization main `693604e`. The language-only patch applies cleanly. The legacy GitHub deploy workflow passed Python tests but failed before connecting because its SSH setup is incomplete; deployment will use the existing production service and preserve unrelated changes.

## Released — 2026-12-28 (America/Los_Angeles)

- PR #12 merged as `8cfae38`; the sanctioned release script recorded build **1.1 (171)** at main commit `52449e1`. Its mandatory full suite passed: 2,111 executed, 2 skipped, 0 failures. Archive and upload succeeded.
- The actual Release archive contains all 2,188 exact strings and four permission descriptions in English, Russian, Italian, Spanish and Simplified Chinese. Release resources match reviewed sources.
- App Store Connect build ID `7da08f96-9729-4455-ae59-8780b8b053a5`: **VALID**, export-compliance flag saved, **IN_BETA_TESTING** internally. Membership in the existing Internal group was verified. Testing notes saved and read back in all five languages. No external group assignment or external beta review submission was made.
- Matching backend language support deployed as production commit `795b92b`. Only `server/routers/insights.py` changed; its contents exactly match the reviewed handler (SHA-256 `39401e6143022bdf5ffceffefe284bbb81d69c625b802acd82b79b3a641eeae5`). Service active; public health endpoint returned 200 with status ok. No schema/configuration change.
- Duplicate GitHub iOS runs were cancelled to avoid a second upload; the release was built and uploaded solely through `tools/ship.sh testflight`. The unrelated legacy server deployment workflow remains unconfigured; the active production deployment above was verified separately.
- Final local evidence: `/private/tmp/wythin-171-asc-verification.json`, `/private/tmp/wythin-ship-tests.log`, `/private/tmp/wythin-ship-archive.log`, `/private/tmp/wythin-ship-upload.log`, `/private/tmp/wythin-ship-171.xcarchive`. New-language visual inspection on a physical phone remains for the user's TestFlight check; no such pass is claimed.
