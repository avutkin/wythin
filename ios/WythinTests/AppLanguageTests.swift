import XCTest
@testable import Wythin

final class AppLanguageTests: XCTestCase {
    func testSystemLanguageResolvesRegionalPreferencesAndUnsupportedFallback() {
        XCTAssertEqual(AppLanguage.system.resolved(preferredLanguages: ["it-CH", "en-US"]), .italian)
        XCTAssertEqual(AppLanguage.system.resolved(preferredLanguages: ["ru-RU"]), .russian)
        XCTAssertEqual(AppLanguage.system.resolved(preferredLanguages: ["de-DE", "it-IT"]), .italian)
        XCTAssertEqual(AppLanguage.system.resolved(preferredLanguages: ["ja-JP"]), .english)
        XCTAssertEqual(AppLanguage.english.resolved(preferredLanguages: ["ru-RU"]), .english)
    }

    func testSystemLanguageResolvesSpanishAndSimplifiedChineseVariants() {
        for identifier in ["es", "es-MX", "es-ES", "es_AR"] {
            XCTAssertEqual(AppLanguage.system.resolved(preferredLanguages: [identifier]).rawValue, "es")
        }
        for identifier in ["zh", "zh-CN", "zh-SG", "zh-Hans", "zh-Hans-CN", "zh_Hans_SG"] {
            XCTAssertEqual(AppLanguage.system.resolved(preferredLanguages: [identifier]).rawValue, "zh-Hans")
        }
        for identifier in ["zh-Hant", "zh-TW", "zh-HK", "zh-MO", "zh-Hant-CN"] {
            XCTAssertEqual(AppLanguage.system.resolved(preferredLanguages: [identifier, "it-IT"]), .italian)
        }
        XCTAssertEqual(AppLanguage.system.resolved(preferredLanguages: ["zh-TW"]), .english)
    }

    func testNewLanguagePreferencesPreserveRegionAndScript() throws {
        let name = "AppLanguageTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        for (code, region, expectedLanguage) in [("es", "MX", "es"), ("zh-Hans", "SG", "zh")] {
            defaults.set(code, forKey: AppLanguage.storageKey)
            let choice = AppLanguage.preference(in: try XCTUnwrap(UserDefaults(suiteName: name)))
            XCTAssertEqual(choice.rawValue, code)
            XCTAssertEqual(choice.resolved(preferredLanguages: ["en-US"]).rawValue, code)
            let locale = choice.locale(region: region)
            XCTAssertEqual(locale.language.languageCode?.identifier, expectedLanguage)
            XCTAssertEqual(locale.region?.identifier, region)
            if code == "zh-Hans" { XCTAssertEqual(locale.language.script?.identifier, "Hans") }
        }
    }

    func testPreferenceSurvivesReloadAndInvalidValueUsesSystem() throws {
        let name = "AppLanguageTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(AppLanguage.preference(in: defaults), .system)
        defaults.set(AppLanguage.italian.rawValue, forKey: AppLanguage.storageKey)
        XCTAssertEqual(AppLanguage.preference(in: try XCTUnwrap(UserDefaults(suiteName: name))), .italian)
        defaults.set("obsolete", forKey: AppLanguage.storageKey)
        XCTAssertEqual(AppLanguage.preference(in: defaults), .system)
    }

    func testSelectedLanguagePreservesRegionAndDoesNotModifyDate() {
        let instant = Date(timeIntervalSince1970: 1_798_837_200)
        let russian = AppLanguage.russian.locale(region: "AU", preferredLanguages: ["en-AU"])
        XCTAssertEqual(russian.language.languageCode?.identifier, "ru")
        XCTAssertEqual(russian.region?.identifier, "AU")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Australia/Sydney")!
        let before = calendar.dateComponents([.day, .hour], from: instant)
        calendar.locale = russian
        XCTAssertEqual(calendar.dateComponents([.day, .hour], from: instant), before)
    }

    func testExplicitTranslationsCanSwitchWithoutChangingStoredIdentifiers() {
        XCTAssertEqual(L10n.text("Settings", language: .russian), "Настройки")
        XCTAssertEqual(L10n.text("Settings", language: .italian), "Impostazioni")
        XCTAssertEqual(L10n.text("Settings", language: .spanish), "Configuración")
        XCTAssertEqual(L10n.text("Settings", language: .simplifiedChinese), "设置")
        XCTAssertEqual(L10n.text("Settings", language: .english), "Settings")
        XCTAssertEqual(L10n.text("Unregistered user content", language: .russian), "Unregistered user content")
        XCTAssertEqual(ActivityType.exercise.rawValue, "Exercise")
        XCTAssertEqual(ActivityType.exercise.subtypes.first, "Easy Run")
    }

    func testSensorErrorsFollowSelectedLanguageWithoutChangingDiagnosticDetails() {
        let source = "Could not connect: unknown error"
        XCTAssertEqual(L10n.sensorMessage(source, language: .russian),
                       "Не удалось подключиться: неизвестная ошибка")
        XCTAssertEqual(L10n.sensorMessage(source, language: .english), source)
        let opaque = "CBErrorDomain Code=6"
        XCTAssertEqual(L10n.sensorMessage("Could not connect: " + opaque, language: .russian),
                       "Не удалось подключиться: " + opaque)
    }

    func testLocalizedFormatPreservesArguments() {
        XCTAssertEqual(L10n.formatted("Samples: %lld", arguments: [42], language: .russian), "Отсчёты: 42")
        XCTAssertEqual(L10n.formatted("Samples: %lld", arguments: [42], language: .italian), "Campioni: 42")
    }

    func testCurrentActivityAndHealthScreensHaveRussianCopy() {
        for key in ["Loading activity readings", "Recording segment", "SUBTLE MOTION",
                    "Apple Health source & notes", "cost — economy of effort",
                    "How readily your heart speeds up — the accelerating half of the same machinery Vagal Tone measures. Vagal Tone is the brake; this is the throttle."] {
            let translated = L10n.text(key, language: .russian)
            XCTAssertNotEqual(translated, key, "Missing Russian UI copy: \(key)")
        }
    }

    func testApplicationBundlesAllSupportedSettingsTranslations() throws {
        for (code, expected) in [("ru", "Настройки"), ("it", "Impostazioni"), ("es", "Configuración"), ("zh-Hans", "设置")] {
            let path = try XCTUnwrap(Bundle.main.path(forResource: code, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            XCTAssertEqual(bundle.localizedString(forKey: "Settings", value: nil, table: nil), expected)
        }
    }

    @MainActor
    func testLanguageChangeHidesOldNarrativesWithoutResettingMeasurementStores() {
        let old = UserDefaults.standard.object(forKey: AppLanguage.storageKey)
        defer { UserDefaults.standard.set(old, forKey: AppLanguage.storageKey) }
        UserDefaults.standard.set("en", forKey: AppLanguage.storageKey)
        let live = LiveStateStore()
        let day = DayPotentialStore()
        let date = DayPotentialStore.PresentationDay(at: .now)
        day.preparePresentation(for: date)
        live.text = "English live read"
        day.insight = "English morning read"
        day.loadLine = "English load summary"
        for language in ["ru", "it", "es", "zh-Hans"] {
            UserDefaults.standard.set(language, forKey: AppLanguage.storageKey)
            XCTAssertNil(live.text)
            XCTAssertNil(day.insight)
            XCTAssertNil(day.loadLine)
            XCTAssertTrue(day.isCurrent(for: date))
        }
        UserDefaults.standard.set("en", forKey: AppLanguage.storageKey)
        XCTAssertEqual(live.text, "English live read")
        XCTAssertEqual(day.insight, "English morning read")
    }

    @MainActor
    func testMacroCacheKeepsLegacyEnglishSeparateFromTranslations() {
        let key = "v2|week|100|111|fingerprint"
        XCTAssertEqual(TrackCache.localizedMacroKey(key, language: "en"), key)
        let keys = ["en", "ru", "it", "es", "zh-Hans"].map { TrackCache.localizedMacroKey(key, language: $0) }
        XCTAssertEqual(Set(keys).count, 5)
    }

    func testInsightRequestSendsSelectedAndCapturedLanguage() async throws {
        let old = UserDefaults.standard.object(forKey: AppLanguage.storageKey)
        defer { UserDefaults.standard.set(old, forKey: AppLanguage.storageKey) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LanguageRequestProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let api = APIClient(baseURL: URL(string: "https://language.invalid")!, session: session)
        for language in ["ru", "it", "es", "zh-Hans", "en"] {
            UserDefaults.standard.set(language, forKey: AppLanguage.storageKey)
            let response = try await api.generateLiveStateInsight(.init(windowMinutes: 10, trends: [:]))
            XCTAssertEqual(response.text, language)
        }
        // A caller's cache key and request must use the same captured language,
        // even when the preference changes before the async client runs.
        UserDefaults.standard.set("it", forKey: AppLanguage.storageKey)
        let captured = try await api.generateLiveStateInsight(.init(windowMinutes: 10, trends: [:]), language: "ru")
        XCTAssertEqual(captured.text, "ru")
    }
}

private final class LanguageRequestProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "language.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let language = request.value(forHTTPHeaderField: "X-Wythin-Language") ?? "missing"
        XCTAssertEqual(request.url?.path, "/insights")
        XCTAssertEqual(request.httpMethod, "POST")
        let data = try! JSONSerialization.data(withJSONObject: ["text": language])
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
