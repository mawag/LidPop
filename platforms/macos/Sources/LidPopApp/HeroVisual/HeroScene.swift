import SwiftUI

// 场景分发与几个场景共用的绘制片段。

/// 渲染器类型：矢量场景（充电盒 / 头戴式）与本地皮肤精灵层
enum HeroScene: Equatable {
    case earbudsCase(EarbudsCaseSpec)
    case overEar(OverEarSpec)
    case sprite(HeroSpriteSpec)

    var isOverEar: Bool {
        switch self {
        case .earbudsCase: return false
        case .overEar: return true
        case .sprite(let spec): return spec.isOverEar
        }
    }

    /// 616×356 设计画布内影棚声场的纵向偏移，让背光紧贴各形态主体中心
    var auraYOffsetInDesignCanvas: Double {
        switch self {
        case .earbudsCase: return 12.0
        case .overEar: return 8.0
        case .sprite: return 4.0
        }
    }

    func render(
        in ctx: inout GraphicsContext,
        size: CGSize,
        frame: HeroFrame,
        auraMode: HeroAuraMode
    ) {
        switch self {
        case .earbudsCase(let spec):
            EarbudsCaseScene(spec: spec).render(in: &ctx, size: size, frame: frame, auraMode: auraMode)
        case .overEar(let spec):
            OverEarScene(spec: spec).render(in: &ctx, size: size, frame: frame, auraMode: auraMode)
        case .sprite:
            // 精灵贴图由 HeroSpriteView 负责渲染，不走 Canvas 路径
            break
        }
    }
}

enum HeroCanvas {
    static let designSize = CGSize(width: 616, height: 356)

    /// 把 Canvas 坐标系换成 616×356 设计画布，等比缩放并居中
    static func designContext(from ctx: GraphicsContext, size: CGSize) -> GraphicsContext {
        let scaleFactor = min(size.width / designSize.width, size.height / designSize.height)
        var c = ctx
        c.translateBy(
            x: (size.width - designSize.width * scaleFactor) / 2.0,
            y: (size.height - designSize.height * scaleFactor) / 2.0
        )
        c.scaleBy(x: scaleFactor, y: scaleFactor)
        return c
    }

    /// 地面接触阴影的渐变，浅色和深色背景下浓度不同
    static func contactShadow(isDark: Bool) -> Gradient {
        Gradient(stops: [
            .init(color: isDark ? .black.opacity(0.58) : Color(red: 0.06, green: 0.09, blue: 0.16, opacity: 0.22), location: 0),
            .init(color: isDark ? .black.opacity(0.20) : Color(red: 0.06, green: 0.09, blue: 0.16, opacity: 0.07), location: 0.55),
            .init(color: .clear, location: 1)
        ])
    }
}

/// 克制影棚背光 + 声学波纹：
/// - 降噪：深邃青蓝背光 + 持续 2 道向内收敛波 + 切换时 3 重收束锁紧脉冲
/// - 通透：澄澈青碧背光 + 持续 2 道向外扩散波 + 切换时 3 重舒张扩散脉冲
/// - 自适应：智控澄蓝背光 + 2 道内外交替柔波 + 切换时 2 重交替脉冲
/// - 关闭：淡雾银冷灰柔光 + 切换时 1 道平滑消散波
enum AcousticAura {
    static func draw(
        in ctx: inout GraphicsContext,
        cx: Double,
        cy: Double,
        frame f: HeroFrame,
        mode: HeroAuraMode
    ) {
        let strength = max(0.0, min(1.0, f.aura))
        guard strength > 0.01 else { return }

        let isDark = f.isDark
        let reduceMotion = f.reduceMotion

        let coreColor: Color
        let midColor: Color
        let ringColor: Color
        let coreAlpha: Double
        let midAlpha: Double

        switch mode {
        case .anc:
            coreColor = Color(hex: 0x38BDF8)
            midColor = Color(hex: 0x3B82F6)
            ringColor = Color(hex: 0x38BDF8)
            coreAlpha = isDark ? 0.34 : 0.25
            midAlpha = isDark ? 0.14 : 0.10
        case .transparency:
            coreColor = Color(hex: 0x2DD4BF)
            midColor = Color(hex: 0x14B8A6)
            ringColor = Color(hex: 0x2DD4BF)
            coreAlpha = isDark ? 0.34 : 0.24
            midAlpha = isDark ? 0.14 : 0.09
        case .adaptive:
            coreColor = Color(hex: 0x60A5FA)
            midColor = Color(hex: 0x6366F1)
            ringColor = Color(hex: 0x60A5FA)
            coreAlpha = isDark ? 0.32 : 0.22
            midAlpha = isDark ? 0.13 : 0.09
        case .off:
            coreColor = Color(hex: 0x94A3B8)
            midColor = Color(hex: 0x94A3B8)
            ringColor = Color(hex: 0x94A3B8)
            coreAlpha = isDark ? 0.16 : 0.12
            midAlpha = isDark ? 0.05 : 0.04
        }

        // 切换模式或刚点亮背光时的温和亮度脉冲（0 ~ 0.72s）
        let modeBurst = (!reduceMotion && f.modeElapsed < 0.72)
            ? sin((f.modeElapsed / 0.72) * .pi)
            : 0.0
        let auraBreath = reduceMotion
            ? 1.0
            : (0.94 + 0.07 * sin(f.time * 1.85) + modeBurst * 0.14)
        let glowScale = auraBreath * (0.64 + 0.36 * strength)
        let glowRadius = 148.0 * glowScale
        let glowPower = strength * min(1.15, 0.90 + modeBurst * 0.25)

        let glowRect = CGRect(
            x: cx - glowRadius,
            y: cy - glowRadius,
            width: glowRadius * 2.0,
            height: glowRadius * 2.0
        )
        ctx.fill(
            Path(ellipseIn: glowRect),
            with: .radialGradient(
                Gradient(stops: [
                    .init(color: coreColor.opacity(coreAlpha * glowPower), location: 0.0),
                    .init(color: midColor.opacity(midAlpha * glowPower), location: 0.55),
                    .init(color: .clear, location: 1.0)
                ]),
                center: CGPoint(x: cx, y: cy),
                startRadius: 8,
                endRadius: glowRadius
            )
        )

        guard !reduceMotion else { return }

        let minR = 54.0
        let maxR = 148.0

        // 1. 持续态 2 道低透明度环境声波（降噪向内收束 / 通透向外扩散 / 自适应一收一放）
        if mode != .off {
            let period: Double
            switch mode {
            case .anc: period = 2.4
            case .transparency: period = 2.1
            case .adaptive: period = 2.5
            case .off: period = 2.4
            }

            for i in 0..<2 {
                let raw = (f.time / period + Double(i) / 2.0).truncatingRemainder(dividingBy: 1.0)
                let prog: Double
                switch mode {
                case .anc:
                    prog = 1.0 - raw
                case .transparency:
                    prog = raw
                case .adaptive:
                    prog = (i == 0) ? (1.0 - raw) : raw
                case .off:
                    prog = raw
                }
                let rad = minR + (maxR - minR) * prog
                let env = sin(raw * .pi)
                let alpha = env * (isDark ? 0.28 : 0.22) * strength
                let ringRect = CGRect(x: cx - rad, y: cy - rad, width: rad * 2.0, height: rad * 2.0)
                ctx.stroke(Path(ellipseIn: ringRect), with: .color(ringColor.opacity(alpha)), lineWidth: 2.2)
            }
        }

        // 2. 入场或切换聆听模式时的 3 重瞬态声学脉冲波（0 ~ 0.80s）
        if f.modeElapsed < 0.80 {
            let count: Int
            switch mode {
            case .off: count = 1
            case .adaptive: count = 2
            case .anc, .transparency: count = 3
            }

            for i in 0..<count {
                let delay = Double(i) * 0.085
                let local = (f.modeElapsed - delay) / 0.56
                if local <= 0 || local >= 1 { continue }

                let eased = 1.0 - pow(1.0 - local, 2.4)
                let prog: Double
                switch mode {
                case .anc:
                    prog = 1.0 - eased
                case .transparency:
                    prog = eased
                case .adaptive:
                    prog = (i % 2 == 0) ? (1.0 - eased) : eased
                case .off:
                    prog = 0.72 - eased * 0.28
                }

                let innerR = minR * 0.82
                let outerR = maxR * 1.06
                let rad = innerR + (outerR - innerR) * prog
                let alpha = sin(local * .pi) * (isDark ? 0.56 : 0.42) * (1.0 - Double(i) * 0.16) * strength
                let lineWidth = max(1.0, 3.4 - Double(i) * 0.6)
                let ringRect = CGRect(x: cx - rad, y: cy - rad, width: rad * 2.0, height: rad * 2.0)
                ctx.stroke(Path(ellipseIn: ringRect), with: .color(ringColor.opacity(alpha)), lineWidth: lineWidth)
            }
        }
    }
}
