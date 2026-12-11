import AppKit
import Foundation

// MARK: - 皮肤精灵描述符

/// 单个耳机造型在皮肤包内解析到的图片资源与微调参数
struct HeroSpriteSpec: Equatable {
    let profileId: String
    let isOverEar: Bool
    let fullImageURL: URL?
    let frontImageURL: URL?
    let upperImageURL: URL?
    let closedImageURL: URL?
    let scale: Double
    let offsetY: Double
    /// 聚合路径与文件修改时间，用于精确判断资源是否变更并失效图片缓存
    let fingerprint: String

    var hasLayeredSprites: Bool {
        frontImageURL != nil && upperImageURL != nil
    }
}

/// 可选弹窗皮肤包描述
struct HeroSkinPack: Identifiable, Equatable {
    let id: String
    let title: String
    let subtitle: String
    let author: String?
    let isBuiltIn: Bool
    let assetCount: Int
    let directoryURL: URL?
}

// MARK: - Manifest 描述

private struct SkinManifest: Decodable {
    let name: String?
    let author: String?
    let description: String?
    let models: [String: SkinModelEntry]?
}

private struct SkinModelEntry: Decodable {
    let full: String?
    let front: String?
    let upper: String?
    let closed: String?
    let scale: Double?
    let offsetY: Double?
}

// MARK: - 图片内存缓存

@MainActor
final class HeroImageCache {
    static let shared = HeroImageCache()
    private let cache = NSCache<NSString, NSImage>()

    private init() {
        cache.countLimit = 48
    }

    func image(for url: URL, fingerprint: String) -> NSImage? {
        let key = "\(url.path)#\(fingerprint)" as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        guard let img = NSImage(contentsOf: url) else {
            return nil
        }
        cache.setObject(img, forKey: key)
        return img
    }

    func invalidateAll() {
        cache.removeAllObjects()
    }
}

// MARK: - 本地皮肤管理器

/// 管理内置默认皮肤（无商标 3D 渲染图）、经典矢量与用户本地皮肤目录的发现、校验与回退
@MainActor
final class HeroSkinManager {
    static let defaultSkinId = "default"
    static let vectorSkinId = "vector"
    static let localPrefix = "local:"
    private static let selectedSkinKey = "lidpop.selectedSkinId"
    private static let supportedExtensions = ["png", "webp", "heic"]

    private(set) var availableSkins: [HeroSkinPack] = []
    private(set) var selectedSkinId: String

    /// 内置默认皮肤目录（打包在 .app/Contents/Resources/Skins/default）
    var builtInDefaultSkinURL: URL? {
        Bundle.main.resourceURL?
            .appendingPathComponent("Skins", isDirectory: true)
            .appendingPathComponent("default", isDirectory: true)
    }

    /// 用户本地皮肤根目录：~/Library/Application Support/LidPop/Skins
    var userSkinsRootURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("LidPop", isDirectory: true)
            .appendingPathComponent("Skins", isDirectory: true)
    }

    /// 缓存每个皮肤包下已扫描到的 Manifest 与目录映射
    private var localDirectories: [String: URL] = [:]
    private var manifests: [String: SkinManifest] = [:]

    init() {
        let saved = UserDefaults.standard.string(forKey: Self.selectedSkinKey)
        self.selectedSkinId = (saved?.isEmpty == false) ? saved! : Self.defaultSkinId
        reload()
    }

    func setSelectedSkin(_ skinId: String) {
        let valid = availableSkins.contains { $0.id == skinId }
        let target = valid ? skinId : Self.defaultSkinId
        selectedSkinId = target
        UserDefaults.standard.set(target, forKey: Self.selectedSkinKey)
    }

    /// 重新扫描内置与本地皮肤目录，并清理解码缓存
    func reload() {
        HeroImageCache.shared.invalidateAll()
        localDirectories.removeAll()
        manifests.removeAll()

        var packs: [HeroSkinPack] = []

        // 1. 内置默认皮肤（优先读取无商标 3D 渲染图，缺失机型自动回退经典矢量）
        var defaultCount = 0
        var defaultSubtitle = "无商标 3D 渲染皮肤占位，当前自动回退至内置矢量"
        if let defaultURL = builtInDefaultSkinURL, FileManager.default.fileExists(atPath: defaultURL.path) {
            let manifest = loadManifest(in: defaultURL)
            if let manifest {
                manifests[Self.defaultSkinId] = manifest
            }
            defaultCount = countKnownModels(in: defaultURL, manifest: manifest)
            if defaultCount > 0 {
                defaultSubtitle = "已内置 \(defaultCount) 款无商标 3D 渲染图，其余自动回退矢量"
            }
        }
        packs.append(
            HeroSkinPack(
                id: Self.defaultSkinId,
                title: "默认（无商标 3D 渲染）",
                subtitle: defaultSubtitle,
                author: "LidPop",
                isBuiltIn: true,
                assetCount: defaultCount,
                directoryURL: builtInDefaultSkinURL
            )
        )

        // 2. 经典纯代码矢量皮肤
        packs.append(
            HeroSkinPack(
                id: Self.vectorSkinId,
                title: "经典矢量",
                subtitle: "纯代码矢量绘制，开合盖动画完整",
                author: "LidPop",
                isBuiltIn: true,
                assetCount: HeadphoneVisualCatalog.all.count,
                directoryURL: nil
            )
        )

        // 3. 扫描用户本地皮肤目录
        let fm = FileManager.default
        if let subdirs = try? fm.contentsOfDirectory(
            at: userSkinsRootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            let sorted = subdirs.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            for dirURL in sorted {
                let isDir = (try? dirURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { continue }

                let folderName = dirURL.lastPathComponent
                let manifest = loadManifest(in: dirURL)
                let knownCount = countKnownModels(in: dirURL, manifest: manifest)
                guard manifest != nil || knownCount > 0 || containsAnyImageFile(in: dirURL) else {
                    continue
                }

                let skinId = Self.localPrefix + folderName
                localDirectories[skinId] = dirURL
                if let manifest {
                    manifests[skinId] = manifest
                }

                let title = manifest?.name?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedTitle = (title?.isEmpty == false) ? title! : folderName
                let desc = manifest?.description?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedSubtitle: String
                if let desc, !desc.isEmpty {
                    resolvedSubtitle = "\(desc)（已匹配 \(knownCount) 款，未配置回退默认）"
                } else {
                    resolvedSubtitle = "本地皮肤 · 已匹配 \(knownCount) 款机型（缺失回退默认）"
                }

                packs.append(
                    HeroSkinPack(
                        id: skinId,
                        title: resolvedTitle,
                        subtitle: resolvedSubtitle,
                        author: manifest?.author,
                        isBuiltIn: false,
                        assetCount: knownCount,
                        directoryURL: dirURL
                    )
                )
            }
        }

        availableSkins = packs

        if !packs.contains(where: { $0.id == selectedSkinId }) {
            selectedSkinId = Self.defaultSkinId
            UserDefaults.standard.set(Self.defaultSkinId, forKey: Self.selectedSkinKey)
        }
    }

    /// 打开本地皮肤目录（若不存在则自动创建并写入一份中文说明文件）
    func openUserSkinsDirectory() {
        let fm = FileManager.default
        let root = userSkinsRootURL
        if !fm.fileExists(atPath: root.path) {
            try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        }

        let readmeURL = root.appendingPathComponent("README.txt")
        if !fm.fileExists(atPath: readmeURL.path) {
            let guide = """
            LidPop 本地弹窗皮肤目录
            ========================

            在当前目录下新建一个子文件夹（例如 MyCustomSkin），即可作为一个独立皮肤包：
            - 支持直接按机型 id 命名 PNG / WebP / HEIC 透明图片：
              airpods_pro.png / airpods_pro_front.png + airpods_pro_upper.png / airpods_pro_closed.png
              xiaomi_white.png / xiaomi_white_front.png + xiaomi_white_upper.png
              xiaomi_black.png
              beats_black.png / beats_sandstone.png
              airpods_max_silver.png / airpods_max_midnight.png
            - 图片可直接放在皮肤包根目录，或放入其 png/、assets/ 子目录。
            - 可选添加 skin.json 声明名称、作者、缩放(scale)与纵向微调(offsetY)。
            - 放入后回到 LidPop「设置 → 设备管理 → 弹窗皮肤」点击刷新即可切换。
            """
            try? guide.write(to: readmeURL, atomically: true, encoding: .utf8)
        }

        NSWorkspace.shared.open(root)
    }

    /// 按皮肤包解析某款造型的最终渲染场景：本地皮肤 → 默认 3D 渲染皮肤 → 内置矢量
    func resolveScene(for profile: HeadphoneVisualProfile, skinId: String? = nil) -> HeroScene {
        let activeId = skinId ?? selectedSkinId
        if activeId == Self.vectorSkinId {
            return profile.scene
        }

        if activeId.hasPrefix(Self.localPrefix),
           let localURL = localDirectories[activeId],
           let localSpec = resolveSpriteSpec(profile: profile, in: localURL, manifest: manifests[activeId]) {
            return .sprite(localSpec)
        }

        if let defaultURL = builtInDefaultSkinURL,
           let defaultSpec = resolveSpriteSpec(profile: profile, in: defaultURL, manifest: manifests[Self.defaultSkinId]) {
            return .sprite(defaultSpec)
        }

        return profile.scene
    }

    // MARK: - 内部解析与校验

    private func loadManifest(in directory: URL) -> SkinManifest? {
        let url = directory.appendingPathComponent("skin.json")
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(SkinManifest.self, from: data)
    }

    private func countKnownModels(in directory: URL, manifest: SkinManifest?) -> Int {
        HeadphoneVisualCatalog.all.reduce(0) { acc, profile in
            acc + (resolveSpriteSpec(profile: profile, in: directory, manifest: manifest) != nil ? 1 : 0)
        }
    }

    private func containsAnyImageFile(in directory: URL) -> Bool {
        let fm = FileManager.default
        let searchDirs = candidateSearchDirs(base: directory)
        for dir in searchDirs {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
                continue
            }
            if files.contains(where: { Self.supportedExtensions.contains($0.pathExtension.lowercased()) }) {
                return true
            }
        }
        return false
    }

    private func candidateSearchDirs(base: URL) -> [URL] {
        [
            base,
            base.appendingPathComponent("png", isDirectory: true),
            base.appendingPathComponent("assets", isDirectory: true)
        ]
    }

    /// 严格校验相对路径：禁止绝对路径、~ 展开或目录穿越逃逸出皮肤目录
    private func safeSubfileURL(base: URL, relative: String) -> URL? {
        let trimmed = relative.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !trimmed.contains("\0") else {
            return nil
        }

        let normalizedRel = trimmed.replacingOccurrences(of: "\\", with: "/")
        let baseStd = base.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = baseStd.appendingPathComponent(normalizedRel).standardizedFileURL.resolvingSymlinksInPath()
        let prefix = baseStd.path.hasSuffix("/") ? baseStd.path : (baseStd.path + "/")
        guard candidate.path.hasPrefix(prefix) else {
            return nil
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        return candidate
    }

    /// 按约定文件名（<id> / <id>_front / <id>_upper / <id>_closed）在目录内自动发现贴图
    private func autoDiscoverFile(stem: String, in base: URL) -> URL? {
        let fm = FileManager.default
        for dir in candidateSearchDirs(base: base) {
            for ext in Self.supportedExtensions {
                let candidate = dir.appendingPathComponent("\(stem).\(ext)")
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue {
                    return candidate
                }
            }
        }
        return nil
    }

    private func resolveSpriteSpec(
        profile: HeadphoneVisualProfile,
        in directory: URL,
        manifest: SkinManifest?
    ) -> HeroSpriteSpec? {
        let entry = manifest?.models?[profile.id]

        func pick(_ manifestPath: String?, fallbackStem: String) -> URL? {
            if let manifestPath, let explicit = safeSubfileURL(base: directory, relative: manifestPath) {
                return explicit
            }
            return autoDiscoverFile(stem: fallbackStem, in: directory)
        }

        let fullURL = pick(entry?.full, fallbackStem: profile.id)
        let frontURL = pick(entry?.front, fallbackStem: "\(profile.id)_front")
        let upperURL = pick(entry?.upper, fallbackStem: "\(profile.id)_upper")
        let closedURL = pick(entry?.closed, fallbackStem: "\(profile.id)_closed")

        // 防止只放了单张 front 或 upper 导致半截残图；分层模式必须成对出现
        let validLayered = (frontURL != nil && upperURL != nil)
        guard fullURL != nil || validLayered || closedURL != nil else {
            return nil
        }

        let finalFront = validLayered ? frontURL : nil
        let finalUpper = validLayered ? upperURL : nil
        let scale = min(1.8, max(0.4, entry?.scale ?? 1.0))
        let offsetY = min(40.0, max(-40.0, entry?.offsetY ?? 0.0))

        let fp = buildFingerprint(
            urls: [fullURL, finalFront, finalUpper, closedURL],
            scale: scale,
            offsetY: offsetY
        )

        return HeroSpriteSpec(
            profileId: profile.id,
            isOverEar: profile.formFactor == .overEarSingle,
            fullImageURL: fullURL,
            frontImageURL: finalFront,
            upperImageURL: finalUpper,
            closedImageURL: closedURL,
            scale: scale,
            offsetY: offsetY,
            fingerprint: fp
        )
    }

    private func buildFingerprint(urls: [URL?], scale: Double, offsetY: Double) -> String {
        let fm = FileManager.default
        let parts = urls.compactMap { url -> String? in
            guard let url else { return nil }
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(url.lastPathComponent):\(Int(mtime))"
        }
        return (parts + ["s\(scale)", "y\(offsetY)"]).joined(separator: "|")
    }
}
