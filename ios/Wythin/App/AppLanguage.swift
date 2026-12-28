import Foundation

/// Presentation preference only. Never use translated copy as a persistence or wire identifier.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case english = "en"
    case russian = "ru"
    case italian = "it"
    case spanish = "es"
    case simplifiedChinese = "zh-Hans"

    static let storageKey = "appLanguage"
    var id: String { rawValue }

    static func preference(in defaults: UserDefaults = .standard) -> AppLanguage {
        defaults.string(forKey: storageKey).flatMap(AppLanguage.init(rawValue:)) ?? .system
    }

    func resolved(preferredLanguages: [String] = Locale.preferredLanguages) -> AppLanguage {
        guard self == .system else { return self }
        for identifier in preferredLanguages {
            let locale = Locale(identifier: identifier)
            let code = locale.language.languageCode?.identifier
            // Chinese must retain its script: languageCode alone is only "zh".
            // Foundation infers Hans for zh/CN/SG and Hant for TW/HK/MO.
            if code == "zh", locale.language.script?.identifier == "Hans" {
                return .simplifiedChinese
            }
            if let code, let language = AppLanguage(rawValue: code), language != .system {
                return language
            }
        }
        return .english
    }

    func locale(region: String? = Locale.current.region?.identifier,
                preferredLanguages: [String] = Locale.preferredLanguages) -> Locale {
        let code = resolved(preferredLanguages: preferredLanguages).rawValue
        return Locale(identifier: code + (region.map { "_" + $0 } ?? ""))
    }

    var displayName: String {
        switch self {
        case .system: return L10n.text("System Default")
        case .english: return "English"
        case .russian: return "Русский"
        case .italian: return "Italiano"
        case .spanish: return "Español"
        case .simplifiedChinese: return "简体中文"
        }
    }
}

/// Dynamic app-owned strings use the same selection as SwiftUI's locale environment.
/// Bundle lookup is explicit rather than swizzled, so system/framework UI and recording
/// services are unaffected. The preference is read at use time, including notifications.
enum L10n {
    static var languageCode: String { AppLanguage.preference().resolved().rawValue }
    static var locale: Locale { AppLanguage.preference().locale() }
    static var bundle: Bundle { localizedBundle(for: AppLanguage.preference().resolved()) }

    private static let bundles: [AppLanguage: Bundle] = Dictionary(uniqueKeysWithValues:
        AppLanguage.allCases.filter { $0 != .system }.compactMap { language in
            guard let url = Bundle.main.url(forResource: language.rawValue, withExtension: "lproj"),
                  let bundle = Bundle(url: url) else { return nil }
            return (language, bundle)
        })

    private static func localizedBundle(for language: AppLanguage) -> Bundle {
        bundles[language] ?? Bundle.main
    }

    static func text(_ key: String, language: AppLanguage? = nil) -> String {
        let resolved = (language ?? .preference()).resolved()
        // English is the source language. This also makes fallback independent
        // of the device's language when a particular resource is unavailable.
        guard resolved != .english, let bundle = bundles[resolved] else { return key }
        return bundle.localizedString(forKey: key, value: key, table: "Localizable")
    }

    /// Bluetooth stores canonical error text for diagnostics/retry decisions.
    /// Localize only Wythin's wrapper at render time; preserve OS error details.
    static func sensorMessage(_ source: String, language: AppLanguage? = nil) -> String {
        let prefix = "Could not connect: "
        let suffix = " — if another app is using this sensor, stop its recording and try again."
        guard source.hasPrefix(prefix) else { return text(source, language: language) }
        let hasAdvice = source.hasSuffix(suffix)
        var detail = String(source.dropFirst(prefix.count))
        if hasAdvice { detail = String(detail.dropLast(suffix.count)) }
        if detail == "unknown error" { detail = text(detail, language: language) }
        let message = formatted("Could not connect: %@", arguments: [detail], language: language)
        return message + (hasAdvice ? text(suffix, language: language) : "")
    }

    static func format(_ key: String, _ arguments: CVarArg...) -> String {
        formatted(key, arguments: arguments)
    }

    static func formatted(_ key: String, arguments: [CVarArg], language: AppLanguage? = nil) -> String {
        let choice = language ?? .preference()
        return String(format: text(key, language: choice), locale: choice.locale(), arguments: arguments)
    }
}
