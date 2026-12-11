import SwiftUI

// 头戴式场景（移植自 LidPop-Motion-Kit v2）：和充电盒场景共用同一套弹簧时间轴，只是把每段动作换了个意思。
//   阶段 1 唤醒微浮 → 整体缩放上抬
//   阶段 2 阻尼翻盖 → 头梁展开（半圆头梁微微撑开）
//   阶段 3 双耳错峰 → 耳罩从收纳倾角舒展到常态倾角，伸缩杆微伸，金属流光扫过外壳
//   阶段 4 声场呼吸 → 声场渐显、整体轻浮
//
// 头梁有两种画法（OverEarBandStyle）：织网穹顶（AirPods Max）和整体弧梁（Beats Studio Pro），
// 耳罩共用一套画法，尺寸和配色全部来自 OverEarSpec。

struct OverEarScene {
    let spec: OverEarSpec

    func render(
        in ctx: inout GraphicsContext,
        size: CGSize,
        frame f: HeroFrame,
        auraMode: HeroAuraMode
    ) {
        var baseCtx = HeroCanvas.designContext(from: ctx, size: size)

        let geo = spec.geometry
        let cam = spec.camera
        let reduceMotion = f.reduceMotion

        let unfold = max(0, min(1.12, f.lid))
        let extend = max(0, min(1.08, (f.budL + f.budR) * 0.5))
        let auraP = max(0, min(1, f.aura))
        let showcaseP = max(0, min(1, f.showcase))
        let t = f.time

        let floatY = reduceMotion ? 0 : sin(t * 2.0) * cam.floatAmplitude * min(1, unfold)
        let cx = 308.0
        let cy = 178.0 + cam.centerYOffset + f.caseLift + floatY

        // L1 声场
        AcousticAura.draw(
            in: &baseCtx, cx: cx, cy: cy + cam.auraYOffset,
            strength: auraP, time: t, isDark: f.isDark,
            mode: auraMode, reduceMotion: reduceMotion
        )

        let rootScale = f.caseScale * geo.baseScale * (1.0 + showcaseP * 0.08)
        var root = baseCtx
        root.translateBy(x: cx, y: cy)
        root.scaleBy(x: rootScale, y: rootScale)

        // L2 地面接触阴影，头梁展开时略微放宽
        let shadowScale = 0.84 + 0.16 * min(1, unfold)
        let shadowHalfW = 104 * shadowScale
        root.fill(
            Path(ellipseIn: CGRect(x: -shadowHalfW, y: geo.shadowY - 12, width: shadowHalfW * 2, height: 24)),
            with: .radialGradient(
                // 比充电盒的阴影淡一点，头戴式是镂空的弧梁，阴影太重会显脏
                Gradient(stops: [
                    .init(color: f.isDark ? .black.opacity(0.56) : Color(red: 0.06, green: 0.09, blue: 0.16, opacity: 0.16), location: 0),
                    .init(color: f.isDark ? .black.opacity(0.18) : Color(red: 0.06, green: 0.09, blue: 0.16, opacity: 0.05), location: 0.55),
                    .init(color: .clear, location: 1)
                ]),
                center: CGPoint(x: 0, y: geo.shadowY),
                startRadius: 12,
                endRadius: shadowHalfW
            )
        )

        // 头梁几何：半圆头梁随展开进度微微撑开
        let spread = 0.94 + 0.06 * min(1.05, unfold)
        let archR = geo.archRadius * spread
        let archCy = geo.archCenterY
        let crownY = archCy - archR
        let collarX = archR - 6.75
        let collarY = geo.collarY
        let stemLen = geo.stemLength + geo.stemExtension * min(1, extend)
        let pivotY = collarY + stemLen

        // L3 头梁
        switch geo.band {
        case .knitCanopy:
            drawKnitBand(
                in: root, archR: archR, archCy: archCy, crownY: crownY,
                collarX: collarX, collarY: collarY, stemLen: stemLen
            )
        case .monobody:
            drawMonobodyBand(
                in: root, archR: archR, archCy: archCy, crownY: crownY,
                collarX: collarX, pivotY: pivotY
            )
        }

        // L4 左右耳罩
        let currentAngle = geo.foldAngle - (geo.foldAngle - geo.restAngle) * min(1.05, unfold)
        let sheen = f.sheen
        for side in [-1.0, 1.0] {
            var cup = root
            cup.translateBy(x: side * collarX, y: pivotY)
            cup.rotate(by: .degrees(side * currentAngle))
            // 左耳罩由右耳罩水平镜像得到
            cup.scaleBy(x: side, y: 1)
            drawCup(in: cup, isRight: side > 0, sheen: sheen, reduceMotion: reduceMotion)
        }
    }

    // MARK: - 头梁

    /// 织网穹顶 + 一笔闭合的双圆弧外框（顶部纤细、两侧加粗）+ 镜面金属伸缩杆
    private func drawKnitBand(
        in ctx: GraphicsContext,
        archR: Double, archCy: Double, crownY: Double,
        collarX: Double, collarY: Double, stemLen: Double
    ) {
        let pal = spec.palette
        let band = ctx

        // 端点锁定的织网穹顶，没有悬空的尖角
        let aL = Double.pi * 1.15
        let aR = Double.pi * 1.85
        let meshCy = archCy - 6.0
        let meshR = archR - 12.5
        let endX = cos(aL) * meshR
        let endY = meshCy + sin(aL) * meshR
        let topMidY = meshCy - meshR + 18.0
        let ctrlY = 2.0 * topMidY - endY

        let canopyPath = Path { p in
            p.addArc(center: CGPoint(x: 0, y: meshCy), radius: meshR, startAngle: .radians(aL), endAngle: .radians(aR), clockwise: false)
            p.addQuadCurve(to: CGPoint(x: endX, y: endY), control: CGPoint(x: 0, y: ctrlY))
            p.closeSubpath()
        }
        band.fill(canopyPath, with: .color(pal.canopy))

        var meshClip = band
        meshClip.clip(to: canopyPath)
        let weavePath = Path { p in
            var i = -130.0
            while i <= 130.0 {
                p.move(to: CGPoint(x: i, y: crownY))
                p.addLine(to: CGPoint(x: i + 42, y: crownY + 66))
                p.move(to: CGPoint(x: i + 42, y: crownY))
                p.addLine(to: CGPoint(x: i, y: crownY + 66))
                i += 4.6
            }
        }
        meshClip.stroke(weavePath, with: .color(pal.canopyMesh), lineWidth: 0.9)

        // 外框：两个偏心圆弧一笔闭合，顶部 7.5pt、两侧 13.5pt
        let framePath = Path { p in
            p.move(to: CGPoint(x: -archR, y: collarY))
            p.addLine(to: CGPoint(x: -archR, y: archCy))
            p.addArc(center: CGPoint(x: 0, y: archCy), radius: archR, startAngle: .radians(.pi), endAngle: .radians(.pi * 2), clockwise: false)
            p.addLine(to: CGPoint(x: archR, y: collarY))
            p.addLine(to: CGPoint(x: archR - 13.5, y: collarY))
            p.addLine(to: CGPoint(x: archR - 13.5, y: archCy - 6))
            p.addArc(center: CGPoint(x: 0, y: archCy - 6), radius: archR - 13.5, startAngle: .radians(.pi * 2), endAngle: .radians(.pi), clockwise: true)
            p.addLine(to: CGPoint(x: -archR + 13.5, y: collarY))
            p.closeSubpath()
        }
        band.fill(
            framePath,
            with: .linearGradient(
                Gradient(stops: [
                    .init(color: pal.archMid, location: 0),
                    .init(color: pal.archHigh, location: 0.14),
                    .init(color: pal.archTop, location: 0.5),
                    .init(color: pal.archHigh, location: 0.86),
                    .init(color: pal.archMid, location: 1)
                ]),
                startPoint: CGPoint(x: -archR, y: crownY),
                endPoint: CGPoint(x: archR, y: collarY)
            )
        )
        band.stroke(framePath, with: .color(pal.archStroke), lineWidth: 1.0)

        // 镜面金属领口和伸缩杆
        let rod = Gradient(stops: [
            .init(color: Color(hex: 0x5A6370), location: 0),
            .init(color: .white, location: 0.32),
            .init(color: Color(hex: 0x9CA3AF), location: 0.62),
            .init(color: Color(hex: 0x475569), location: 1)
        ])
        for side in [-1.0, 1.0] {
            let sx = side * collarX
            band.fill(
                Path(roundedRect: CGRect(x: sx - 3.4, y: collarY + 2, width: 6.8, height: stemLen + 10), cornerRadius: 2.5),
                with: .linearGradient(rod, startPoint: CGPoint(x: sx - 4.5, y: 0), endPoint: CGPoint(x: sx + 4.5, y: 0))
            )
            band.fill(
                Path(roundedRect: CGRect(x: sx - 7.8, y: collarY - 2.5, width: 15.6, height: 5.0), cornerRadius: 1.8),
                with: .linearGradient(rod, startPoint: CGPoint(x: sx - 7.8, y: 0), endPoint: CGPoint(x: sx + 7.8, y: 0))
            )
        }
    }

    /// 整体半圆弧梁 + 内侧软垫，没有分段接缝
    private func drawMonobodyBand(
        in ctx: GraphicsContext,
        archR: Double, archCy: Double, crownY: Double,
        collarX: Double, pivotY: Double
    ) {
        let pal = spec.palette
        let band = ctx

        let padPath = Path { p in
            p.addArc(center: CGPoint(x: 0, y: archCy + 2), radius: archR - 14, startAngle: .radians(.pi * 1.16), endAngle: .radians(.pi * 1.84), clockwise: false)
        }
        band.stroke(padPath, with: .color(pal.canopy), style: StrokeStyle(lineWidth: 11.5, lineCap: .round))

        let monoPath = Path { p in
            p.move(to: CGPoint(x: -collarX, y: pivotY + 10))
            p.addLine(to: CGPoint(x: -collarX, y: archCy))
            p.addArc(center: CGPoint(x: 0, y: archCy), radius: collarX, startAngle: .radians(.pi), endAngle: .radians(.pi * 2), clockwise: false)
            p.addLine(to: CGPoint(x: collarX, y: pivotY + 10))
        }
        band.stroke(
            monoPath,
            with: .linearGradient(
                Gradient(stops: [
                    .init(color: pal.archLow, location: 0),
                    .init(color: pal.archHigh, location: 0.22),
                    .init(color: pal.archTop, location: 0.5),
                    .init(color: pal.archHigh, location: 0.78),
                    .init(color: pal.archLow, location: 1)
                ]),
                startPoint: CGPoint(x: -archR, y: crownY),
                endPoint: CGPoint(x: archR, y: pivotY)
            ),
            style: StrokeStyle(lineWidth: 16.0, lineCap: .round)
        )
    }

    // MARK: - 耳罩

    /// 局部坐标以旋转枢轴为原点，向下是耳罩，向左（镜像前）是内侧耳垫。
    /// 耳垫和外壳上下严格齐平，所以 y 方向都是 0 到 cupHeight。
    private func drawCup(in ctx: GraphicsContext, isRight: Bool, sheen: Double, reduceMotion: Bool) {
        let geo = spec.geometry
        let pal = spec.palette
        let c = ctx

        let cupH = geo.cupHeight
        let shellW = geo.shellWidth
        let cushW = geo.cushionWidth
        let sX = -shellW * 0.45
        let cushX = sX - cushW + 6.0

        // 内侧加厚耳垫
        c.fill(
            Path(roundedRect: CGRect(x: cushX, y: 1.5, width: cushW, height: cupH - 3.0), cornerRadius: cushW * 0.5),
            with: .linearGradient(
                Gradient(stops: [
                    .init(color: pal.cushionLow, location: 0),
                    .init(color: pal.cushionHigh, location: 0.28),
                    .init(color: pal.cushionMid, location: 0.72),
                    .init(color: pal.cushionLow, location: 1)
                ]),
                startPoint: CGPoint(x: cushX, y: 0),
                endPoint: CGPoint(x: cushX + cushW, y: 0)
            )
        )

        // 外侧微凸枕形外壳
        let rCap = shellW * 0.52
        let shell = Path { p in
            p.move(to: CGPoint(x: sX + rCap, y: 0))
            p.addQuadCurve(to: CGPoint(x: sX + shellW, y: rCap), control: CGPoint(x: sX + shellW, y: 0))
            p.addQuadCurve(to: CGPoint(x: sX + shellW, y: cupH - rCap), control: CGPoint(x: sX + shellW + 4.5, y: cupH * 0.5))
            p.addQuadCurve(to: CGPoint(x: sX + rCap, y: cupH), control: CGPoint(x: sX + shellW, y: cupH))
            p.addQuadCurve(to: CGPoint(x: sX, y: cupH - rCap), control: CGPoint(x: sX, y: cupH))
            p.addQuadCurve(to: CGPoint(x: sX, y: rCap), control: CGPoint(x: sX - 1.5, y: cupH * 0.5))
            p.addQuadCurve(to: CGPoint(x: sX + rCap, y: 0), control: CGPoint(x: sX, y: 0))
            p.closeSubpath()
        }
        c.fill(
            shell,
            with: .linearGradient(
                Gradient(stops: [
                    .init(color: pal.cupLow, location: 0),
                    .init(color: pal.cupMid, location: 0.22),
                    .init(color: pal.cupSpecular, location: 0.50),
                    .init(color: pal.cupHigh, location: 0.76),
                    .init(color: pal.cupLow, location: 1)
                ]),
                startPoint: CGPoint(x: sX, y: 0),
                endPoint: CGPoint(x: sX + shellW, y: 0)
            )
        )

        // 阶段 3 的斜向金属流光，只在扫过的这段时间里画
        if !reduceMotion && sheen > 0.01 && sheen < 0.99 {
            var clip = c
            clip.clip(to: shell)
            let sweepY = -36.0 + sheen * (cupH + 84.0)
            clip.fill(
                Path(CGRect(x: sX - 2, y: -2, width: shellW + 8, height: cupH + 4)),
                with: .linearGradient(
                    Gradient(colors: [.clear, .white.opacity(pal.sheenOpacity), .clear]),
                    startPoint: CGPoint(x: sX, y: sweepY - 24),
                    endPoint: CGPoint(x: sX + shellW, y: sweepY + 24)
                )
            )
        }

        c.stroke(shell, with: .color(pal.cupStroke), lineWidth: 0.9)

        // 数码表冠，只有右耳罩有
        if isRight, let crown = pal.crown {
            var cc = c
            cc.translateBy(x: sX + shellW * 0.72, y: 4)
            cc.rotate(by: .radians(0.55))
            cc.fill(
                Path(roundedRect: CGRect(x: -7.0, y: -3.8, width: 14.0, height: 7.6), cornerRadius: 3.4),
                with: .linearGradient(
                    Gradient(colors: [crown.base, crown.highlight, crown.base]),
                    startPoint: CGPoint(x: -7, y: 0),
                    endPoint: CGPoint(x: 7, y: 0)
                )
            )
        }
    }
}
