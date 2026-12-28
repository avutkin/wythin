# Russian and Italian app languages

## Intent and authorization

Alex asked to translate Wythin into Italian and Russian and add a language selector in Settings. Implement the feature in the existing isolated checkout. The request authorizes the implementation and verification; a new TestFlight release is not part of this change.

## Approach

Use native iOS localization resources with English source strings, Russian and Italian translations, and a persisted in-app language override. Standard SwiftUI localized literals use the root locale environment. A small `L10n` helper resolves dynamically produced app copy against the same selected language. Avoid Bundle swizzling and view identity resets: the former affects unrelated frameworks and the latter could interrupt ongoing sessions. System-only per-app settings would not satisfy the requested in-app selection.

## Behavior

- Settings offers System Default, English, Русский and Italiano, with native language names. Default follows the device's preferred supported language; unsupported languages fall back to English. Invalid stored choices fall back to System Default.
- Selection persists and updates visible UI without relaunch, reconstructing AppEnvironment, restarting BLE, resetting navigation, or stopping a timed practice.
- Translate app-owned labels, onboarding, consent copy, error/status messages, activity and metric explanations, practice instructions, prompts and notifications. Keep brand names, technical identifiers, URLs, diagnostic exports and scientific citation titles unchanged. Existing user-entered notes, activity names and stored AI prose retain their original text.
- Use presentation translations for canonical activity names/subtypes: never mutate persisted raw values, practice IDs, telemetry, cloud schemas or server metric names.
- Native permission prompts have localized InfoPlist resources selected by iOS. In-app selection governs Wythin's own UI; it does not change device settings.
- Locale formatting respects the chosen language while preserving the device region and timezone. Language changes must not shift timestamps or change elapsed time.
- New AI insights request the selected language through an allowlisted request header. Server defaults to English for old clients. In-memory insight caches distinguish language and do not accept a late response into a different language's display. Existing saved insights are not rewritten or silently sent for translation.
- Persisted Track macro reads are derived caches, not immutable activity/night records: preserve legacy keys as English and store separate language variants. Locale changes may generate a new read from existing metrics under the existing AI consent; never overwrite the historical English cache with another language.

## Implementation contracts

- `AppLanguage: String, CaseIterable` cases `system`, `english = "en"`, `russian = "ru"`, `italian = "it"`; storage key `appLanguage`.
- `L10n.languageCode` resolves the effective supported language; `L10n.locale` and `L10n.bundle` match it.
- `L10n.text(_ key: String) -> String` looks up a static English app-owned key with English fallback. It must never be applied indiscriminately to user-provided text.
- `L10n.format(_ key: String, _ arguments: CVarArg...) -> String` uses localized format strings and `L10n.locale`. Format specifiers must match across translations; use numbered placeholders if reordered.
- Preserve static English model seed data; translate at display boundaries or computed display properties. Use `L10n.text` before case conversion.
- Catalog translations are authored in independent JSON shards (`key: {ru: ..., it: ...}`) and merged into a native Localizable.xcstrings resource with an auditable tool. Swift compiler `.stringsdata` supplies literal/interpolated SwiftUI keys; manually localized dynamic keys are also included. Missing keys, empty translations, duplicate conflicts and placeholder mismatches fail verification.

## Verification

Use runtime tests for language resolution, persistence, switching/fallback, real bundled translations and parameter formatting. Verify stored identifiers and timestamps remain invariant. Test server language allowlist/default and every insight mode. Build the app and run complete iOS and relevant server suites, then inspect representative Russian/Italian screens for truncation and retained state on switching. Full overnight BLE endurance is outside simulator validation.
