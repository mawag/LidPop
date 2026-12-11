import SwiftUI

// 场景分发与几个场景共用的绘制片段。

/// 渲染器类型。以后要接整套不同的画法（SVG 分层、3D 模型等），在这里加一个 case 即可
enum HeroScene: Equatable {
    case earbudsCase(EarbudsCaseSpec)
    case overEar(OverEarSpec)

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

/// 声场微光：降噪是向内收的靛蓝波纹，通透是向外散的青绿波纹，关闭只留中性柔光
enum AcousticAura {
    static func draw(
        in ctx: inout GraphicsContext,
        cx: Double,
        cy: Double,
        strength: Double,
        time t: Double,
        isDark: Bool,
        mode: HeroAuraMode,
        reduceMotion: Bool
    ) {
        guard strength > 0.01 else { return }

        let baseColor: Color
        let maxAlpha: Double
        switch mode {
        case .off:
            baseColor = Color(red: 0.39, green: 0.45, blue: 0.55)
            maxAlpha = isDark ? 0.14 : 0.11
        case .anc:
            baseColor = isDark ? Color(hex: 0x6384FF) : Color(hex: 0x4F70F5)
            maxAlpha = isDark ? 0.24 : 0.17
        case .transparency:
            baseColor = isDark ? Color(hex: 0x2DD4BF) : Color(hex: 0x0EA5A4)
            maxAlpha = isDark ? 0.24 : 0.17
        }

        let glowRect = CGRect(x: cx - 135, y: cy - 141, width: 270, height: 270)
        ctx.fill(
            Path(ellipseIn: glowRect),
            with: .radialGradient(
                Gradient(stops: [
                    .init(color: baseColor.opacity(maxAlpha * 0.95 * strength), location: 0),
                    .init(color: baseColor.opacity(maxAlpha * 0.35 * strength), location: 0.55),
                    .init(color: .clear, location: 1)
                ]),
                center: CGPoint(x: cx, y: cy - 6),
                startRadius: 12,
                endRadius: 135
            )
        )

        if mode != .off && !reduceMotion {
            for i in 0..<3 {
                let rawPhase = (t * 0.36 + Double(i) / 3.0).truncatingRemainder(dividingBy: 1.0)
                let p = (mode == .anc) ? (1.0 - rawPhase) : rawPhase
                let radius = 58.0 + p * 84.0
                let fade = sin(p * .pi)
                let alpha = fade * (isDark ? 0.22 : 0.18) * strength
                let ringRect = CGRect(x: cx - radius, y: cy - 8 - radius, width: radius * 2, height: radius * 2)
                ctx.stroke(Path(ellipseIn: ringRect), with: .color(baseColor.opacity(alpha)), lineWidth: 1.2 + (1 - p) * 0.9)
            }
        }
    }
}
