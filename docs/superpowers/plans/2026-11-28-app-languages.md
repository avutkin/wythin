# App Languages Implementation Plan

> **For agentic workers:** Use focused parallel localization tasks with disjoint file ownership; root integrates and verifies the full app.

**Goal:** Russian and Italian Wythin UI with a persistent, immediate language selector in Settings.

**Architecture:** Native Localizable.xcstrings plus root SwiftUI locale and explicit dynamic-string localization. Stable English storage IDs remain unchanged. New insight requests carry an allowlisted language preference.

**Tech Stack:** SwiftUI, Foundation, Xcode string catalogs, XCTest; FastAPI/pytest for insight language support.

**Spec:** `docs/superpowers/specs/2026-11-28-app-languages-design.md`.

## Global constraints

- Support System Default, English, Русский and Italiano; preserve active recording, practice timers and stored identifiers.
- Localize app-owned text only; keep user content, diagnostics and existing saved AI prose unchanged.
- No dependency additions, Bundle swizzling, root `.id` resets or new release in this task.
- Shared helpers: `L10n.text(_ key: String)`, `L10n.format(_ key: String, _ arguments: CVarArg...)`, `L10n.languageCode`, `L10n.locale`, `L10n.bundle`.
- Each translation shard maps English key to `{ "ru": "…", "it": "…" }`. Keep compiler format placeholders intact and localization at display boundaries.

## Review focus

1. Switching in Settings must not recreate environment/session state or lose navigation.
2. Canonical activity/subtype IDs must remain stable across languages and cloud round trips.
3. Dynamic copy, uppercasing and interpolation must not bypass translation or corrupt placeholders.
4. Unsupported language/region settings and Sydney DST must preserve time semantics.
5. New AI responses must not cross language cache boundaries; old-client requests still work in English.

## Task 1: Core selection, resources and Settings

**Files:** new `ios/Wythin/App/AppLanguage.swift`, `ios/WythinTests/AppLanguageTests.swift`; `WythinApp.swift`, `SettingsView.swift`, `project.pbxproj`; new `Localization/Localizable.xcstrings`, `Localization/InfoPlist.xcstrings`, translation merge/validation tool.

- [x] Add and run a failing real-bundle test for Russian/Italian resources before implementation.
- [x] Add language resolution/persistence/fallback/formatting tests; implement helper and native resources.
- [x] Bind root locale and Settings picker without replacing view identity; translate root app copy.
- [x] Generate/validate resources with strict key, translation and format-placeholder checks.
- [x] Run AppLanguageTests and inspect representative Russian/Italian launch screens; record interactive-check limitations below.

## Task 2: Onboarding, Settings and Health copy

**Files:** `UI/Onboarding`, `UI/Settings`, `Health`; `Localization/Translations/settings-health.json`.

- [x] Translate compiler-extracted SwiftUI keys and app-owned dynamic copy in these files.
- [x] Add presentation lookup for dynamic labels, keeping server/protocol/log strings intact.
- [x] Verify permission copy, consent text and errors in both languages; no placeholders left as English.

## Task 3: Live, Activities and Track copy

**Files:** `UI/Live`, `UI/Activities`, `UI/Track`, `UI/Design`; `Metrics` presentation copy; `Localization/Translations/measurements.json`.

- [x] Translate UI literals and computed labels/explanations; preserve metric and diagnostic IDs.
- [x] Make cached/fallback app-generated prose language-aware at presentation without changing metrics.
- [x] Check interpolation, unit labels and long explanatory text; verify representative screens.

## Task 4: Practice library, sessions, check-ins and model display copy

**Files:** `Models`, `UI/Train`, `UI/Resonate`, `UI/Biofeedback`, `UI/CheckIn`; `Localization/Translations/practices.json`.

- [x] Translate descriptions/instructions and session prompts, plus model display labels.
- [x] Keep seed IDs/subtype strings stored in English; localize only presentation, preserving custom user text.
- [x] Review notification rescheduling and retained practice/session identity; inspect lengthy Russian/Italian copy. Physical BLE and interactive timer continuity remain outside the verified simulator scope.

## Task 5: AI language and final integration

**Files:** `Sync/APIClient.swift`, insight caches/generators, `server/routers/insights.py`, associated tests; remaining app/BLE user-facing messages and core shard.

- [x] Add failing API tests for English default, ru/it allowlist and unsupported header fallback across insight modes.
- [x] Propagate selected language, isolate live caches/in-flight results, keep stored historical prose unchanged.
- [x] Run full iOS suite, relevant server suite, translation completeness/placeholder checks and simulator visual checks.
- [x] Fresh independent whole-change review; fix material findings and rerun affected/full checks.
- [x] Prepare verified implementation for commit; report actual coverage and deployment limitations.

## Execution ledger

- Baseline `c440db1`, clean existing isolated worktree. No need for an additional worktree.
- User request directly authorizes translation and selector implementation. Builder choices stated in commentary; no additional approval flow is needed for reversible local implementation.
- Native resources and SwiftUI locale follow Apple's string catalog/localization APIs: https://developer.apple.com/documentation/xcode/localizing-and-varying-text-with-a-string-catalog and https://developer.apple.com/documentation/swiftui/environmentvalues/locale.
- Independent copy domains will be delegated under the dispatching-parallel-agents workflow; root owns core state, integration, API language and final verification.


## Verification results

- Localizable.xcstrings contains 2,132 keys with Russian and Italian translations. Strict catalog checks cover compiler-extracted SwiftUI keys and explicit dynamic lookup keys, reject conflicts/missing translations and validate printf argument parity. InfoPlist permission copy is localized separately.
- Real bundled-translation test failed before resources were added (`red-bundle.log`); server language cases failed before the allowlist implementation. Final AppLanguageTests cover bundle lookup, persisted/invalid choices, regional fallback, Sydney timestamp invariance, canonical IDs, formatting, narrative/cache isolation and captured request language.
- Full iOS run after integration and review fixes: 2,048 tests, 2 skipped, 0 failures (`/private/tmp/wythin-localization/final-full-ios.log`, English, AU region).
- Final layout-only adjustment: allow the long potential headline to wrap to two lines. Subsequent Italian/AU build and AppLanguageTests: 9 tests, 0 failures (`/private/tmp/wythin-localization/final-italian-tests.log`). Russian/AU focused run also passed (`final-russian-tests.log`).
- Full server suite: 270 passed on an isolated UTF-8 PostgreSQL database (`/private/tmp/wythin-localization/full-server-utf8.log`). The temporary database server was stopped afterward. Mock clients prevented real AI calls.
- Independent review fixes include keeping BodyPosition storage labels canonical, preserving custom subtype names, normalizing an invalid picker preference, guarding canceled Track responses during en→ru→en changes, translating warm-up durations and the TODAY/YESTERDAY navigation labels.
- Visual inspection: Russian Live dashboard and Italian splash/Live dashboard. Italian inspection found the long potential headline truncation, addressed by the layout change above. The native UI automation tool could not click inside the app (`windowNotFoundAtPosition`), although Simulator toolbar/OS controls worked. Therefore direct Settings-picker interaction and switching during a running practice are not claimed as manually verified; persistence/state isolation are covered by tests and source review.
- No release, production server deployment, physical-device installation or TestFlight update is included in this change. AI language support requires deploying the accompanying server change with the app release. Existing saved AI prose and user notes are retained.
