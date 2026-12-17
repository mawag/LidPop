import Foundation
import HalBridge

/// 应用界面语言选项（支持跟随系统与手工切换中英双语）
enum AppLanguage: String, CaseIterable, Identifiable {
    case system = "system"
    case zhHans = "zh-Hans"
    case en = "en"

    var id: String { rawValue }

    var displayTitle: String {
        switch self {
        case .system: return L10n.t("language.follow_system")
        case .zhHans: return "简体中文" // i18n-ignore
        case .en: return "English"
        }
    }

    /// 实际解析出的资源目录语言码（非中文环境一律回落到英文）
    var resolvedCode: String {
        switch self {
        case .zhHans:
            return "zh-Hans"
        case .en:
            return "en"
        case .system:
            for lang in Locale.preferredLanguages {
                if lang.hasPrefix("zh") {
                    return "zh-Hans"
                }
                if lang.hasPrefix("en") {
                    return "en"
                }
            }
            return "en"
        }
    }

    private static let defaultsKey = "lidpop.appLanguage"

    static var current: AppLanguage {
        get {
            guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
                  let lang = AppLanguage(rawValue: raw) else {
                return .system
            }
            return lang
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
        }
    }
}

/// 本地化字符串查找与格式化工具（基于 .app/Contents/Resources/*.lproj，不依赖 Bundle.module）
enum L10n {
    private static let lock = NSLock()
    private static var _currentLanguage: AppLanguage = AppLanguage.current
    private static let missingSentinel = "__LIDPOP_L10N_MISSING__"

    static var currentLanguage: AppLanguage {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _currentLanguage
        }
        set {
            lock.lock()
            _currentLanguage = newValue
            lock.unlock()
        }
    }

    private static func bundle(for code: String) -> Bundle? {
        guard let path = Bundle.main.path(forResource: code, ofType: "lproj") else {
            return nil
        }
        return Bundle(path: path)
    }

    /// 查询本地化文案：优先命中当前语言对应的 .lproj，缺失时回落到英文基准资源
    static func t(_ key: String) -> String {
        let code = currentLanguage.resolvedCode
        if let langBundle = bundle(for: code) {
            let val = langBundle.localizedString(forKey: key, value: missingSentinel, table: nil)
            if val != missingSentinel {
                return val
            }
        }
        if code != "en", let enBundle = bundle(for: "en") {
            let val = enBundle.localizedString(forKey: key, value: missingSentinel, table: nil)
            if val != missingSentinel {
                return val
            }
        }
        return Bundle.main.localizedString(forKey: key, value: key, table: nil)
    }

    /// 带参数本地化格式化（使用当前语言对应的 Locale）
    static func f(_ key: String, _ args: CVarArg...) -> String {
        let format = t(key)
        let locale = Locale(identifier: currentLanguage.resolvedCode)
        return String(format: format, locale: locale, arguments: args)
    }
}

/// 为 HalBridge 的日志级别补充本地化显示标题与说明（保持 HalBridge 零 UI 文案耦合）
extension LidPopLogLevel {
    var localizedTitle: String {
        switch self {
        case .error: return L10n.t("log.level.error")
        case .info: return L10n.t("log.level.info")
        case .debug: return L10n.t("log.level.debug")
        }
    }

    var localizedHint: String {
        switch self {
        case .error: return L10n.t("log.level.error.hint")
        case .info: return L10n.t("log.level.info.hint")
        case .debug: return L10n.t("log.level.debug.hint")
        }
    }
}
