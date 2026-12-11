import SwiftUI

/// 弹窗中间的主视觉：TimelineView 驱动背景声场与前景硬件层，每帧 tick 一次弹簧引擎。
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
    /// 记录弹窗当前激活周期内已观测到的声学模式，避免首次显现时误触发切换脉冲
    @State private var lastObservedAuraMode: HeroAuraMode?

    var body: some View {
        TimelineView(.animation(paused: !isActive)) { timeline in
            let frame = engine.stepAndFrame(
                now: timeline.date,
                isDark: colorScheme == .dark,
                reduceMotion: reduceMotion
            )

            ZStack {
                // 背景：克制影棚背光 + 声学波纹（独立于前景 3D 俯仰和焦外模糊）
                Canvas { ctx, size in
                    var designCtx = HeroCanvas.designContext(from: ctx, size: size)
                    AcousticAura.draw(
                        in: &designCtx,
                        cx: 308.0,
                        cy: 178.0 + scene.auraYOffsetInDesignCanvas,
                        frame: frame,
                        mode: auraMode
                    )
                }

                // 前景：矢量渲染或皮肤贴图，叠加焦外拉清、3D 微倾归零与模式共振脉冲
                foregroundLayer(frame: frame)
                    .scaleEffect(frame.modePulse)
                    .rotation3DEffect(
                        .degrees(abs(frame.entryTiltX) > 0.02 ? frame.entryTiltX : 0),
                        axis: (x: 1, y: 0, z: 0),
                        perspective: 0.45
                    )
                    .rotation3DEffect(
                        .degrees(abs(frame.entryTiltY) > 0.02 ? frame.entryTiltY : 0),
                        axis: (x: 0, y: 1, z: 0),
                        perspective: 0.45
                    )
                    .blur(radius: frame.entryBlur > 0.08 ? frame.entryBlur : 0)
            }
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .accessibilityHidden(true)
        .onAppear {
            lastObservedAuraMode = isActive ? auraMode : nil
            if isOpen {
                engine.playOpen(reduceMotion: reduceMotion, isOverEar: scene.isOverEar)
            } else {
                engine.playClose(reduceMotion: reduceMotion)
            }
        }
        .onChange(of: isOpen) { newValue in
            if newValue {
                engine.playOpen(reduceMotion: reduceMotion, isOverEar: scene.isOverEar)
            } else {
                engine.playClose(reduceMotion: reduceMotion)
            }
        }
        .onChange(of: replayTrigger) { _ in
            engine.playOpen(reduceMotion: reduceMotion, isOverEar: scene.isOverEar)
        }
        .onChange(of: isActive) { active in
            if active {
                lastObservedAuraMode = auraMode
            } else {
                // 收起时回到起始姿态，下次弹出不会先闪一帧上次的画面
                lastObservedAuraMode = nil
                engine.prepareForNextShow(reduceMotion: reduceMotion, isOverEar: scene.isOverEar)
            }
        }
        .onChange(of: auraMode) { newMode in
            if isActive, let previous = lastObservedAuraMode, previous != newMode {
                engine.triggerModeSwitch(to: newMode, reduceMotion: reduceMotion)
            }
            if isActive {
                lastObservedAuraMode = newMode
            }
        }
        .onChange(of: reduceMotion) { _ in
            if isOpen {
                engine.playOpen(reduceMotion: reduceMotion, isOverEar: scene.isOverEar)
            }
        }
        .onChange(of: scene) { newScene in
            if isOpen {
                engine.playOpen(reduceMotion: reduceMotion, isOverEar: newScene.isOverEar)
            }
        }
    }

    @ViewBuilder
    private func foregroundLayer(frame: HeroFrame) -> some View {
        switch scene {
        case .sprite(let spec):
            HeroSpriteView(spec: spec, frame: frame)
        case .earbudsCase, .overEar:
            Canvas { ctx, size in
                var c = ctx
                scene.render(
                    in: &c,
                    size: size,
                    frame: frame,
                    auraMode: auraMode
                )
            }
        }
    }
}
