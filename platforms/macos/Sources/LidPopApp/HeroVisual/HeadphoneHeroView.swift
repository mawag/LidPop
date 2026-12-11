import SwiftUI

/// 弹窗中间的主视觉：TimelineView 驱动 Canvas，每帧 tick 一次弹簧引擎再交给场景画。
/// `isActive` 为 false 时 TimelineView 暂停，弹窗收起后不再占用 CPU。
struct HeadphoneHeroView: View {
    let scene: HeroScene
    let auraMode: HeroAuraMode
    /// 开盖状态，false 时播放合盖序列
    let isOpen: Bool
    /// 弹窗是否正在显示
    let isActive: Bool
    /// 变化一次就从头重播开盖序列
    let replayTrigger: Int
    let reduceMotion: Bool
    var height: CGFloat = 178

    @Environment(\.colorScheme) private var colorScheme

    @StateObject private var engine = HeroMotionEngine()

    var body: some View {
        TimelineView(.animation(paused: !isActive)) { timeline in
            Canvas { ctx, size in
                engine.tick(now: timeline.date, reduceMotion: reduceMotion)
                var c = ctx
                scene.render(
                    in: &c,
                    size: size,
                    frame: engine.frame(isDark: colorScheme == .dark, reduceMotion: reduceMotion),
                    auraMode: auraMode
                )
            }
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .accessibilityHidden(true)
        .onAppear {
            if isOpen { engine.playOpen(reduceMotion: reduceMotion) }
            else { engine.playClose(reduceMotion: reduceMotion) }
        }
        .onChange(of: isOpen) { newValue in
            if newValue { engine.playOpen(reduceMotion: reduceMotion) }
            else { engine.playClose(reduceMotion: reduceMotion) }
        }
        .onChange(of: replayTrigger) { _ in
            engine.playOpen(reduceMotion: reduceMotion)
        }
        .onChange(of: isActive) { active in
            // 收起时回到起始姿态，下次弹出不会先闪一帧上次的画面
            if !active {
                engine.prepareForNextShow(reduceMotion: reduceMotion)
            }
        }
        .onChange(of: reduceMotion) { _ in
            if isOpen { engine.playOpen(reduceMotion: reduceMotion) }
        }
        .onChange(of: scene) { _ in
            if isOpen { engine.playOpen(reduceMotion: reduceMotion) }
        }
    }
}
