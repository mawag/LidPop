import LidPopFFI

/// 一套可选的主视觉造型
struct HeadphoneVisualProfile: Identifiable, Equatable {
    /// 稳定 id，会写进用户偏好，改名要做迁移
    let id: String
    /// 设置页里给用户看的名字本地化 key
    let titleKey: String
    let formFactor: FfiFormFactor
    let scene: HeroScene

    var title: String {
        L10n.t(titleKey)
    }
}

/// 造型目录与解析。品牌/型号判断都收在这里，弹窗卡片只拿解析结果，不写品牌分支。
///
/// 解析优先级（命中即停）：
/// 1. 用户在设置里为这台设备手动选的造型
/// 2. 核心层下发的 `animationPath`（目前一直是 nil，按造型 id 解释，留给声明式插件以后直接指定）
/// 3. `(brand, modelId)` 精确表
/// 4. 品牌 / 设备名关键词
/// 5. 按形态兜底
///
/// 任何一步给出的造型和设备形态（入耳 / 头戴）对不上，都会跳过。
enum HeadphoneVisualCatalog {
    static let xiaomiWhite = HeadphoneVisualProfile(
        id: "xiaomi_white", titleKey: "visual.profile.xiaomi_white", formFactor: .twsWithCase, scene: .earbudsCase(.xiaomiWhite)
    )
    static let xiaomiBlack = HeadphoneVisualProfile(
        id: "xiaomi_black", titleKey: "visual.profile.xiaomi_black", formFactor: .twsWithCase, scene: .earbudsCase(.xiaomiBlack)
    )
    static let airPodsPro = HeadphoneVisualProfile(
        id: "airpods_pro", titleKey: "visual.profile.airpods_pro", formFactor: .twsWithCase, scene: .earbudsCase(.airPodsPro)
    )
    static let airPodsMaxMidnight = HeadphoneVisualProfile(
        id: "airpods_max_midnight", titleKey: "visual.profile.airpods_max_midnight", formFactor: .overEarSingle, scene: .overEar(.airPodsMaxMidnight)
    )
    static let airPodsMaxSilver = HeadphoneVisualProfile(
        id: "airpods_max_silver", titleKey: "visual.profile.airpods_max_silver", formFactor: .overEarSingle, scene: .overEar(.airPodsMaxSilver)
    )
    static let beatsSandstone = HeadphoneVisualProfile(
        id: "beats_sandstone", titleKey: "visual.profile.beats_sandstone", formFactor: .overEarSingle, scene: .overEar(.beatsSandstone)
    )
    static let beatsBlack = HeadphoneVisualProfile(
        id: "beats_black", titleKey: "visual.profile.beats_black", formFactor: .overEarSingle, scene: .overEar(.beatsBlack)
    )

    static let all: [HeadphoneVisualProfile] = [
        xiaomiWhite, xiaomiBlack, airPodsPro,
        airPodsMaxSilver, airPodsMaxMidnight, beatsSandstone, beatsBlack
    ]

    /// 精确型号表，key 为 "brand|modelId"（品牌小写，型号按核心层格式如 0x506C）
    private static let modelTable: [String: String] = [
        "xiaomi|0x506C": xiaomiWhite.id,       // Redmi Buds 5 Pro
        "apple|0x0220": airPodsPro.id,         // AirPods 1
        "apple|0x0F20": airPodsPro.id,         // AirPods 2
        "apple|0x1320": airPodsPro.id,         // AirPods 3
        "apple|0x1920": airPodsPro.id,         // AirPods 4
        "apple|0x1B20": airPodsPro.id,         // AirPods 4 (ANC)
        "apple|0x0E20": airPodsPro.id,         // AirPods Pro
        "apple|0x1420": airPodsPro.id,         // AirPods Pro 2
        "apple|0x2420": airPodsPro.id,         // AirPods Pro 2 (USB-C)
        "apple|0x1120": airPodsPro.id,         // Beats Studio Buds
        "apple|0x1220": airPodsPro.id,         // Beats Fit Pro
        "apple|0x1620": airPodsPro.id,         // Beats Studio Buds+
        // 头戴式的广播里没有颜色，先按官方首发色给默认值，其他颜色在设置里手动选
        "apple|0x0A20": airPodsMaxSilver.id,   // AirPods Max
        "apple|0x1F20": airPodsMaxMidnight.id, // AirPods Max (USB-C)
        "apple|0x1720": beatsSandstone.id,     // Beats Studio Pro
        "apple|0x0920": beatsBlack.id,         // Beats Studio3
        "apple|0x0C20": beatsBlack.id,         // Beats Solo Pro
    ]

    static func profile(id: String) -> HeadphoneVisualProfile? {
        all.first { $0.id == id }
    }

    /// 某个形态下可选的造型，设置页用
    static func profiles(for formFactor: FfiFormFactor) -> [HeadphoneVisualProfile] {
        all.filter { $0.formFactor == formFactor }
    }

    static func resolve(device: FfiHeadphoneState, overrideId: String?) -> HeadphoneVisualProfile {
        let form = device.capabilities.formFactor

        func matching(_ id: String?) -> HeadphoneVisualProfile? {
            guard let id, let p = profile(id: id), p.formFactor == form else { return nil }
            return p
        }

        if let p = matching(overrideId) { return p }
        if let p = matching(device.animationPath) { return p }

        let brand = device.brand.lowercased()
        if let modelId = device.modelId, let p = matching(modelTable["\(brand)|\(modelId)"]) {
            return p
        }

        // 严禁按设备名称判断品牌或颜色，仅按 (brand, formFactor) 兜底
        if form == .overEarSingle {
            return brand == "apple" ? beatsSandstone : beatsBlack
        }
        if brand == "apple" {
            return airPodsPro
        }
        return xiaomiWhite
    }
}

extension FfiAncMode {
    /// 映射到主视觉声场：自适应独立呈现，自定义预设按降噪处理
    var heroAuraMode: HeroAuraMode {
        switch self {
        case .off: return .off
        case .transparency: return .transparency
        case .adaptive: return .adaptive
        case .noiseCancellation, .custom: return .anc
        }
    }
}
