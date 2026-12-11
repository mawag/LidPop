import LidPopFFI
import SwiftUI

// MARK: - 弹窗主视觉舞台

/// 弹窗中间的主视觉区域：开盖动画 + 声场微光，充电时右下角叠一个闪电角标。
/// 造型由 `HeadphoneVisualCatalog` 解析好再传进来，这里不关心是哪个品牌。
struct HeadphoneStageView: View {
    let profile: HeadphoneVisualProfile
    let noiseMode: FfiAncMode?
    let isCharging: Bool
    let isOpen: Bool
    let isActive: Bool
    /// 每次全新弹出递增
    let appearanceToken: Int
    /// 用户点「重播」递增
    let replayToken: Int
    let reduceMotion: Bool

    var body: some View {
        HeadphoneHeroView(
            scene: profile.scene,
            auraMode: noiseMode?.heroAuraMode ?? .off,
            isOpen: isOpen,
            isActive: isActive,
            replayTrigger: appearanceToken &+ replayToken,
            reduceMotion: reduceMotion
        )
        .overlay(alignment: .center) {
            if isCharging {
                Image(systemName: "bolt.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.white, LidPopPalette.batteryGreen)
                    .shadow(color: LidPopPalette.batteryGreen.opacity(0.4), radius: 4)
                    .offset(x: 62, y: 58)
                    .transition(.scale.combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
    }
}
