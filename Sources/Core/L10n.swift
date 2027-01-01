import Foundation

enum AppLanguage: String, Codable, CaseIterable, Identifiable, Sendable {
    case system
    case zhHans = "zh-Hans"
    case english = "en"

    var id: String { rawValue }

    var lprojName: String? {
        switch self {
        case .system: return nil
        case .zhHans: return "zh-Hans"
        case .english: return "en"
        }
    }

    var menuTitle: String {
        switch self {
        case .system: return L10n.tr("跟随系统")
        case .zhHans: return "简体中文"
        case .english: return "English"
        }
    }
}

/// Thread-safe runtime localization helper supporting macOS System Language, Simplified Chinese (`zh-Hans`),
/// and English (`en`), with live UI switching and graceful fallback to the Chinese source key in standalone
/// headless `swiftc` test binaries where `Bundle.main` contains no `.lproj` resources.
enum L10n {
    static let preferenceDefaultsKey = "OpenWB.AppLanguage.v1"

    private struct BundleCacheKey: Hashable, Sendable {
        let basePath: String
        let lproj: String
    }

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var loaded = false
        var language: AppLanguage = .system
        var revertedToSystemInProcess = false
        var bundleOverride: Bundle? = nil
        var bundleGeneration: UInt64 = 0
        var resolvedBundles: [BundleCacheKey: Bundle] = [:]
        var dateFormatters: [String: DateFormatter] = [:]
    }

    private static let state = State()

    static var currentLanguage: AppLanguage {
        state.lock.lock()
        defer { state.lock.unlock() }
        if !state.loaded {
            if let raw = UserDefaults.standard.string(forKey: preferenceDefaultsKey),
               let parsed = AppLanguage(rawValue: raw) {
                state.language = parsed
            } else {
                state.language = .system
            }
            state.loaded = true
        }
        return state.language
    }

    static func setLanguage(_ language: AppLanguage, defaults: UserDefaults = .standard) {
        state.lock.lock()
        let wasExplicit = state.language != .system
        state.language = language
        state.loaded = true
        if language == .system && wasExplicit {
            state.revertedToSystemInProcess = true
        } else if language != .system {
            state.revertedToSystemInProcess = false
        }
        state.lock.unlock()

        defaults.set(language.rawValue, forKey: preferenceDefaultsKey)
        switch language {
        case .system:
            defaults.removeObject(forKey: "AppleLanguages")
        case .zhHans:
            defaults.set(["zh-Hans"], forKey: "AppleLanguages")
        case .english:
            defaults.set(["en"], forKey: "AppleLanguages")
        }
    }

    /// Used by automated tests to point `L10n` at a compiled `.app` or `.bundle` containing `.lproj` resources.
    static func setBundleOverride(_ bundle: Bundle?) {
        state.lock.lock()
        state.bundleOverride = bundle
        state.bundleGeneration &+= 1
        state.resolvedBundles.removeAll()
        state.lock.unlock()
    }

    private static var defaultBaseBundle: Bundle {
        state.lock.lock()
        let override = state.bundleOverride
        state.lock.unlock()
        return override ?? .main
    }

    static func systemPreferredLanguages(defaults: UserDefaults = .standard) -> [String] {
        state.lock.lock()
        let reverted = state.revertedToSystemInProcess
        state.lock.unlock()
        // When reverting from an explicit in-app override back to System inside the same process,
        // Locale.preferredLanguages still caches the launch-time AppleLanguages override.
        if reverted,
           let global = defaults.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String],
           !global.isEmpty {
            return global
        }
        // Otherwise honor macOS per-app language settings, -AppleLanguages launch args, and system order.
        if let appLangs = defaults.stringArray(forKey: "AppleLanguages"), !appLangs.isEmpty {
            return appLangs
        }
        return Locale.preferredLanguages
    }

    static func resolvedLocalization(
        in baseBundle: Bundle? = nil,
        for language: AppLanguage? = nil,
        systemLanguages: [String]? = nil
    ) -> String {
        let bundle = baseBundle ?? defaultBaseBundle
        let lang = language ?? currentLanguage
        if let explicit = lang.lprojName {
            return explicit
        }
        let prefs = (systemLanguages?.isEmpty == false) ? systemLanguages! : systemPreferredLanguages()
        let bundleLocs = bundle.localizations.filter { $0 != "Base" && !$0.isEmpty }
        let supported = bundleLocs.isEmpty ? ["en", "zh-Hans"] : bundleLocs
        if let matched = Bundle.preferredLocalizations(from: supported, forPreferences: prefs).first,
           !matched.isEmpty {
            return matched
        }
        return "en"
    }

    static func effectiveLocale(
        for language: AppLanguage? = nil,
        in baseBundle: Bundle? = nil,
        systemLanguages: [String]? = nil
    ) -> Locale {
        let langID = resolvedLocalization(in: baseBundle, for: language, systemLanguages: systemLanguages)
        return Locale(identifier: langID)
    }

    static func activeBundle(
        in baseBundle: Bundle? = nil,
        for language: AppLanguage? = nil,
        systemLanguages: [String]? = nil
    ) -> Bundle {
        let bundle = baseBundle ?? defaultBaseBundle
        let lproj = resolvedLocalization(in: bundle, for: language, systemLanguages: systemLanguages)
        let key = BundleCacheKey(basePath: bundle.bundlePath, lproj: lproj)

        state.lock.lock()
        let generation = state.bundleGeneration
        if let cached = state.resolvedBundles[key] {
            state.lock.unlock()
            return cached
        }
        state.lock.unlock()

        let resolved: Bundle
        if let path = bundle.path(forResource: lproj, ofType: "lproj"),
           let lprojBundle = Bundle(path: path) {
            resolved = lprojBundle
        } else {
            let fallbackPrefix = lproj.split(separator: "-").prefix(2).joined(separator: "-")
            if !fallbackPrefix.isEmpty,
               let path = bundle.path(forResource: fallbackPrefix, ofType: "lproj"),
               let lprojBundle = Bundle(path: path) {
                resolved = lprojBundle
            } else {
                resolved = bundle
            }
        }

        state.lock.lock()
        if state.bundleGeneration == generation {
            state.resolvedBundles[key] = resolved
        }
        state.lock.unlock()
        return resolved
    }

    static func tr(
        _ key: String,
        defaultValue: String? = nil,
        bundle: Bundle? = nil,
        language: AppLanguage? = nil,
        systemLanguages: [String]? = nil
    ) -> String {
        activeBundle(in: bundle, for: language, systemLanguages: systemLanguages)
            .localizedString(forKey: key, value: defaultValue ?? key, table: nil)
    }

    static func fmt(
        _ key: String,
        _ args: CVarArg...,
        bundle: Bundle? = nil,
        language: AppLanguage? = nil,
        systemLanguages: [String]? = nil
    ) -> String {
        let lang = language ?? currentLanguage
        let template = tr(key, bundle: bundle, language: lang, systemLanguages: systemLanguages)
        let locale = effectiveLocale(for: lang, in: bundle, systemLanguages: systemLanguages)
        return String(format: template, locale: locale, arguments: args)
    }

    static func formatDate(_ date: Date, language: AppLanguage? = nil) -> String {
        let locale = effectiveLocale(for: language)
        let localeID = locale.identifier
        state.lock.lock()
        defer { state.lock.unlock() }
        let formatter: DateFormatter
        if let cached = state.dateFormatters[localeID] {
            formatter = cached
        } else {
            let created = DateFormatter()
            created.locale = locale
            created.timeZone = .autoupdatingCurrent
            created.dateStyle = .medium
            created.timeStyle = .short
            state.dateFormatters[localeID] = created
            formatter = created
        }
        return formatter.string(from: date)
    }
}
