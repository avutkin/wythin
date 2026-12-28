"""Exercise catalog validation with isolated translation and catalog fixtures."""
from contextlib import redirect_stderr, redirect_stdout
import importlib.util
from io import StringIO
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("localization_catalog", Path(__file__).resolve().parents[1] / "localization_catalog.py")
catalog = importlib.util.module_from_spec(spec)
spec.loader.exec_module(catalog)


class LocalizationCatalogTests(unittest.TestCase):
    def check(self, values, catalog_values=None):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            localization = root / "ios/Wythin/Localization"
            translations = localization / "Translations"
            translations.mkdir(parents=True)
            (translations / "sample.json").write_text(json.dumps({"Samples: %lld": values}))
            entries = catalog_values if catalog_values is not None else values
            (localization / "Localizable.xcstrings").write_text(json.dumps({"strings": {
                "Samples: %lld": {"localizations": {language: {"stringUnit": {
                    "state": "translated", "value": value}} for language, value in entries.items()}}
            }}))
            output, errors = StringIO(), StringIO()
            with patch.object(catalog, "ROOT", root), patch.object(catalog, "LOCALIZATION", localization), \
                 patch("sys.argv", ["localization_catalog.py", "--check"]), \
                 redirect_stdout(output), redirect_stderr(errors):
                result = catalog.main()
            return result, errors.getvalue()

    def values(self):
        return {"ru": "Отсчёты: %lld", "it": "Campioni: %lld", "es": "Muestras: %lld", "zh-Hans": "样本数：%lld"}

    def test_all_supported_languages_validate(self):
        self.assertEqual(self.check(self.values()), (0, ""))

    def test_missing_new_language_fails_validation_without_crashing(self):
        for language in ["es", "zh-Hans"]:
            with self.subTest(language=language):
                values = self.values()
                del values[language]
                result, errors = self.check(values)
                self.assertEqual(result, 1)
                self.assertIn(f"Missing {language}", errors)

    def test_new_language_placeholder_mismatch_fails_validation(self):
        values = self.values()
        values["zh-Hans"] = "样本数：%@"
        result, errors = self.check(values)
        self.assertEqual(result, 1)
        self.assertIn("Placeholder mismatch zh-Hans", errors)

    def test_stale_new_language_catalog_fails_validation(self):
        stale = self.values()
        stale["es"] = "Anterior: %lld"
        result, errors = self.check(self.values(), stale)
        self.assertEqual(result, 1)
        self.assertIn("Catalog out of date: es", errors)


if __name__ == "__main__":
    unittest.main()
