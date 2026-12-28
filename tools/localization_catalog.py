#!/usr/bin/env python3
"""Merge reviewed translation shards and validate native catalog coverage.

Run with --stringsdata <Wythin.build/Objects-normal/arm64> after an app build
to include SwiftUI's compiler-extracted interpolation keys in the coverage audit.
"""
import argparse
from collections import Counter
import json
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
LOCALIZATION = ROOT / "ios/Wythin/Localization"
TRANSLATION_LANGUAGES = ("ru", "it", "es", "zh-Hans")
FORMAT = re.compile(r"%(?:(\d+)\$)?([-+#0]*\d*(?:\.\d+)?(?:hh|ll|[hlLzjt])?[@diuoxXfFeEgGaAcCsSp])")


def placeholders(text):
    implicit = 0
    result = Counter()
    for match in FORMAT.finditer(text.replace("%%", "")):
        position, spec = match.groups()
        if position is None:
            implicit += 1
            position = str(implicit)
        result[(position, spec)] += 1
    return result


def swift_literal(value):
    value = re.sub(r"\\u\{([0-9a-fA-F]+)\}", lambda match: chr(int(match[1], 16)), value)
    return json.loads('"' + value.replace("\\'", "'") + '"')


def main():
    parser = argparse.ArgumentParser(__doc__)
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--stringsdata", type=Path)
    parser.add_argument("--allow-incomplete", action="store_true", help="Bootstrap only; final checks must omit this")
    args = parser.parse_args()
    translations = {}
    errors = []
    for path in sorted((LOCALIZATION / "Translations").glob("*.json")):
        for key, values in json.loads(path.read_text()).items():
            if key in translations and translations[key] != values:
                errors.append(f"Conflicting translation: {key!r} ({path.name})")
                continue
            for language in TRANSLATION_LANGUAGES:
                value = values.get(language)
                if not isinstance(value, str) or (key and not value):
                    errors.append(f"Missing {language}: {key!r}")
                elif placeholders(key) != placeholders(value):
                    errors.append(f"Placeholder mismatch {language}: {key!r} -> {value!r}")
            translations[key] = values

    required = set()
    for path in (ROOT / "ios/Wythin").rglob("*.swift"):
        for match in re.finditer(r'L10n\.(?:text|format)\(\s*"((?:\\.|[^"\\])*)"', path.read_text()):
            if "\\(" in match[1]:
                errors.append(f"Interpolated lookup key in {path.relative_to(ROOT)}: {match[1]}")
                continue
            required.add(swift_literal(match[1]))
    # Metric help is passed as String data and localized at the display boundary.
    # SwiftUI compiler extraction cannot see these dynamic lookups.
    for path in (ROOT / "ios/Wythin/UI").rglob("*.swift"):
        for body in re.findall(r'MetricInfo\(\s*\n(.*?)\n\s*\)', path.read_text(), re.S):
            for literal in re.findall(r'"((?:\\.|[^"\\])*)"', body):
                if "\\(" not in literal:
                    required.add(swift_literal(literal))
    if args.stringsdata:
        files = list(args.stringsdata.rglob("*.stringsdata"))
        if not files:
            errors.append("No compiler .stringsdata found")
        for path in files:
            data = json.loads(path.read_text())
            if "/Wythin/" not in data.get("source", ""):
                continue
            required.update(entry["key"] for entry in data.get("tables", {}).get("Localizable", []))
    missing = sorted(required - translations.keys())
    if missing and not args.allow_incomplete:
        errors.extend(f"Untranslated source key: {key!r}" for key in missing)

    catalog = {"sourceLanguage": "en", "strings": {}, "version": "1.0"}
    for key, values in sorted(translations.items()):
        catalog["strings"][key] = {
            "extractionState": "manual",
            "localizations": {lang: {"stringUnit": {"state": "translated", "value": value}}
                              for lang, value in {"en": key, **values}.items()},
        }
    destination = LOCALIZATION / "Localizable.xcstrings"
    if args.check:
        actual = json.loads(destination.read_text())["strings"]
        for key, entry in catalog["strings"].items():
            for language in TRANSLATION_LANGUAGES:
                if actual.get(key, {}).get("localizations", {}).get(language) != entry["localizations"].get(language):
                    errors.append(f"Catalog out of date: {language} {key!r}")
        for key in actual.keys() - translations.keys():
            errors.append(f"Catalog key has no reviewed translations: {key!r}")
    elif not errors:
        destination.write_text(json.dumps(catalog, ensure_ascii=False, indent=2) + "\n")
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    print(f"Validated {len(translations)} keys in Russian, Italian, Spanish and Simplified Chinese; {len(required)} source keys checked.")
    if missing:
        print(f"Bootstrap: {len(missing)} source keys still pending.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
