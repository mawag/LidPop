import SwiftUI

// 入耳式 + 充电盒场景，移植自 LidPop-Motion-Kit 的 Canvas 渲染。
// 七层遮挡顺序：L1 声场 → L2 接触阴影 → L3 后盒盖与双凹槽 → L4 充电内腔
// → L5 耳机（在盒口上沿裁剪，看起来是从盒里升起来）→ L6 前壳与高光、LED → L7 合盖时的前盖。

struct EarbudsCaseScene {
    let spec: EarbudsCaseSpec

    func render(
        in ctx: inout GraphicsContext,
        size: CGSize,
        frame f: HeroFrame,
        auraMode: HeroAuraMode
    ) {
        var baseCtx = HeroCanvas.designContext(from: ctx, size: size)

        let shell = spec.shell
        let pal = spec.palette
        let cam = spec.camera
        let isDark = f.isDark
        let reduceMotion = f.reduceMotion

        let lidP = max(0, min(1.18, f.lid))
        let budLP = max(0, f.budL)
        let budRP = max(0, f.budR)
        let auraP = max(0, min(1, f.aura))
        let showcaseP = max(0, min(1, f.showcase))

        let t = f.time

        let floatWaveL = reduceMotion ? 0 : sin(t * 2.15) * cam.floatAmplitude * min(1, budLP)
        let floatWaveR = reduceMotion ? 0 : sin(t * 2.15 + 0.55) * cam.floatAmplitude * min(1, budRP)
        let caseBreathY = reduceMotion ? 0 : sin(t * 1.6) * cam.breathAmplitude * min(1, lidP)

        let cx = 308.0
        let cy = 178.0 + cam.centerYOffset + f.caseLift + caseBreathY

        // L1 声场微光
        AcousticAura.draw(
            in: &baseCtx, cx: cx, cy: cy + cam.auraYOffset,
            strength: auraP, time: t, isDark: isDark,
            mode: auraMode, reduceMotion: reduceMotion
        )

        // 盒体根变换
        let caseScale = f.caseScale * (1.0 - showcaseP * cam.showcase.caseShrink)
        let caseOffsetY = showcaseP * cam.showcase.caseDrop + f.closeBump * 3.5

        var caseCtx = baseCtx
        caseCtx.translateBy(x: cx, y: cy + caseOffsetY)
        caseCtx.scaleBy(x: caseScale, y: caseScale)

        let bodyW = shell.bodyWidth
        let bodyH = shell.bodyHeight
        let bodyX = -bodyW / 2.0
        let bodyY = -18.0
        let lidH = shell.lidHeight
        let bottomCorner = shell.bottomCorner

        // L2 地面接触阴影
        let shadowScale = 0.85 + 0.15 * f.caseScale - showcaseP * 0.08
        let shadowRect = CGRect(
            x: -118 * shadowScale,
            y: bodyY + bodyH + 12 - 18,
            width: 236 * shadowScale,
            height: 36
        )
        caseCtx.fill(
            Path(ellipseIn: shadowRect),
            with: .radialGradient(
                HeroCanvas.contactShadow(isDark: isDark),
                center: CGPoint(x: 0, y: bodyY + bodyH + 12),
                startRadius: 12,
                endRadius: 118 * shadowScale
            )
        )

        // L3 打开的后盒盖 + 双椭圆凹槽 + 金属铰链
        if lidP > 0.14 {
            let openRatio = min(1.0, (lidP - 0.14) / 0.86)
            let lidBackHeight = 16.0 + openRatio * 68.0
            let lidTopY = bodyY - lidBackHeight + 10.0

            let outerRect = CGRect(x: bodyX + 3, y: lidTopY, width: bodyW - 6, height: lidBackHeight + 18)
            let outerPath = Path(roundedRect: outerRect, cornerRadius: shell.backLidOuterRadius)
            caseCtx.fill(
                outerPath,
                with: .linearGradient(Gradient(stops: pal.backLidOuter), startPoint: CGPoint(x: 0, y: lidTopY), endPoint: CGPoint(x: 0, y: bodyY + 12))
            )

            let innerRect = CGRect(x: bodyX + 10, y: lidTopY + 6, width: bodyW - 20, height: lidBackHeight + 8)
            let innerPath = Path(roundedRect: innerRect, cornerRadius: shell.backLidInnerRadius)
            caseCtx.fill(
                innerPath,
                with: .linearGradient(Gradient(stops: pal.backLidInner), startPoint: CGPoint(x: 0, y: lidTopY + 6), endPoint: CGPoint(x: 0, y: bodyY + 10))
            )

            // 盒盖内侧左右对称的椭圆凹槽
            if openRatio > 0.25 {
                let domeAlpha = min(1.0, (openRatio - 0.25) / 0.55)
                var domeCtx = caseCtx
                domeCtx.opacity = domeAlpha
                let domeY = lidTopY + lidBackHeight * 0.52 + 4
                let domeRy = max(8.0, lidBackHeight * 0.36)
                for dx in [-45.0, 45.0] {
                    let domeRect = CGRect(x: dx - 40, y: domeY - domeRy, width: 80, height: domeRy * 2)
                    domeCtx.fill(
                        Path(ellipseIn: domeRect),
                        with: .radialGradient(Gradient(stops: pal.lidDome), center: CGPoint(x: dx, y: domeY + 6), startRadius: 4, endRadius: 40)
                    )
                }
            }

            if shell.hasCenterHinge && openRatio > 0.2 {
                let hingeRect = CGRect(x: -38, y: bodyY - 12, width: 76, height: 14)
                caseCtx.fill(
                    Path(roundedRect: hingeRect, cornerRadius: 4),
                    with: .linearGradient(
                        Gradient(colors: pal.hinge),
                        startPoint: CGPoint(x: -38, y: bodyY - 12),
                        endPoint: CGPoint(x: 38, y: bodyY + 2)
                    )
                )
            }

            caseCtx.stroke(outerPath, with: .color(pal.backLidStroke), lineWidth: 1.4)
        }

        // L4 充电内腔
        if lidP > 0.04 {
            let cavityOpen = min(1.0, lidP * 1.25)
            let cradleRect = CGRect(x: -(bodyW / 2 - 3), y: bodyY + 3 - 14 * cavityOpen, width: bodyW - 6, height: 28 * cavityOpen)
            caseCtx.fill(
                Path(ellipseIn: cradleRect),
                with: .linearGradient(Gradient(stops: pal.cradle), startPoint: CGPoint(x: 0, y: bodyY - 10), endPoint: CGPoint(x: 0, y: bodyY + 16))
            )

            for wx in [-44.0, 44.0] {
                let wellRect = CGRect(x: wx - 32, y: bodyY + 2 - 8 * cavityOpen, width: 64, height: 16 * cavityOpen)
                caseCtx.fill(Path(ellipseIn: wellRect), with: .color(pal.cradleWell))
            }
        }

        // L5 耳机（裁掉盒口以下部分）
        let sc = cam.showcase
        let liftDist = cam.budLift + showcaseP * sc.extraLift
        let spreadX = cam.budSpread + budLP * cam.budSpreadGrow + showcaseP * sc.extraSpread
        let budScaleBase = cam.budScale + showcaseP * sc.extraScale

        let lx = -spreadX
        let ly = bodyY + 22 - budLP * liftDist + floatWaveL
        let lRot = -cam.budTiltDegrees * min(1, budLP) - showcaseP * sc.extraTiltDegrees

        let rx = spreadX
        let ry = bodyY + 22 - budRP * liftDist + floatWaveR
        let rRot = cam.budTiltDegrees * min(1, budRP) + showcaseP * sc.extraTiltDegrees

        if lidP > 0.08 || budLP > 0.02 {
            var budsCtx = caseCtx
            budsCtx.clip(to: Path(CGRect(x: -616, y: -356, width: 1232, height: 356 + bodyY + 8)))
            drawEarbud(in: &budsCtx, side: -1, x: lx, y: ly, scale: budScaleBase, rotDeg: lRot)
            drawEarbud(in: &budsCtx, side:  1, x: rx, y: ry, scale: budScaleBase, rotDeg: rRot)
        }

        // L6 前壳
        let bodyPath = Path { p in
            p.move(to: CGPoint(x: bodyX, y: bodyY + 3))
            if shell.flatTopRim {
                p.addLine(to: CGPoint(x: bodyX + bodyW, y: bodyY + 3))
            } else {
                p.addQuadCurve(to: CGPoint(x: bodyX + bodyW, y: bodyY + 3), control: CGPoint(x: 0, y: bodyY + 7.5))
            }
            p.addLine(to: CGPoint(x: bodyX + bodyW, y: bodyY + bodyH - bottomCorner))
            p.addQuadCurve(to: CGPoint(x: bodyX + bodyW - bottomCorner, y: bodyY + bodyH), control: CGPoint(x: bodyX + bodyW, y: bodyY + bodyH))
            p.addLine(to: CGPoint(x: bodyX + bottomCorner, y: bodyY + bodyH))
            p.addQuadCurve(to: CGPoint(x: bodyX, y: bodyY + bodyH - bottomCorner), control: CGPoint(x: bodyX, y: bodyY + bodyH))
            p.closeSubpath()
        }
        caseCtx.fill(
            bodyPath,
            with: .linearGradient(Gradient(stops: pal.body), startPoint: CGPoint(x: bodyX, y: bodyY), endPoint: CGPoint(x: bodyX + bodyW, y: bodyY + bodyH))
        )

        // 两侧竖向釉面高光
        let flank = pal.flankHighlight
        var shellClip = caseCtx
        shellClip.clip(to: bodyPath)
        shellClip.fill(
            Path(CGRect(x: bodyX, y: bodyY, width: 34, height: bodyH)),
            with: .linearGradient(
                Gradient(stops: [
                    .init(color: .white.opacity(flank.leftEdge), location: 0),
                    .init(color: .white.opacity(flank.leftPeak), location: 0.45),
                    .init(color: .clear, location: 1)
                ]),
                startPoint: CGPoint(x: bodyX, y: 0),
                endPoint: CGPoint(x: bodyX + 34, y: 0)
            )
        )
        shellClip.fill(
            Path(CGRect(x: bodyX + bodyW - 34, y: bodyY, width: 34, height: bodyH)),
            with: .linearGradient(
                Gradient(stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .white.opacity(flank.rightPeak), location: 0.55),
                    .init(color: .white.opacity(flank.rightEdge), location: 1)
                ]),
                startPoint: CGPoint(x: bodyX + bodyW - 34, y: 0),
                endPoint: CGPoint(x: bodyX + bodyW, y: 0)
            )
        )

        // 状态灯
        switch shell.led {
        case .bar(let offsetY):
            let barY = bodyY + offsetY
            let barPath = Path(roundedRect: CGRect(x: -18, y: barY - 1.6, width: 36, height: 3.2), cornerRadius: 1.6)
            caseCtx.fill(barPath, with: .color(pal.led))
        case .dot(let offsetY):
            let ledPulse = reduceMotion ? 0.9 : (0.78 + 0.22 * sin(t * 2.8))
            let ledY = bodyY + offsetY
            caseCtx.fill(
                Path(ellipseIn: CGRect(x: -16, y: ledY - 16, width: 32, height: 32)),
                with: .radialGradient(
                    Gradient(colors: [pal.led.opacity(0.55 * ledPulse), .clear]),
                    center: CGPoint(x: 0, y: ledY),
                    startRadius: 1,
                    endRadius: 15 * ledPulse
                )
            )
            caseCtx.fill(Path(ellipseIn: CGRect(x: -4, y: ledY - 4, width: 8, height: 8)), with: .color(pal.led))
        }

        // L7 合盖时的前盖
        if lidP < 0.52 {
            let closeRatio = max(0, 1.0 - lidP / 0.48)
            let capH = lidH * closeRatio
            let capPath = Path { p in
                p.move(to: CGPoint(x: bodyX, y: bodyY + 3))
                p.addLine(to: CGPoint(x: bodyX, y: bodyY + 3 - capH + min(38, capH)))
                p.addQuadCurve(to: CGPoint(x: bodyX + 46, y: bodyY + 3 - capH), control: CGPoint(x: bodyX, y: bodyY + 3 - capH))
                p.addLine(to: CGPoint(x: bodyX + bodyW - 46, y: bodyY + 3 - capH))
                p.addQuadCurve(to: CGPoint(x: bodyX + bodyW, y: bodyY + 3 - capH + min(38, capH)), control: CGPoint(x: bodyX + bodyW, y: bodyY + 3 - capH))
                p.addLine(to: CGPoint(x: bodyX + bodyW, y: bodyY + 3))
                if !shell.flatTopRim {
                    p.addQuadCurve(to: CGPoint(x: bodyX, y: bodyY + 3), control: CGPoint(x: 0, y: bodyY + 7.5))
                }
                p.closeSubpath()
            }
            caseCtx.fill(
                capPath,
                with: .linearGradient(Gradient(colors: pal.frontLidCap), startPoint: CGPoint(x: bodyX, y: bodyY - capH), endPoint: CGPoint(x: bodyX + bodyW, y: bodyY + 4))
            )
        }
    }

    // MARK: - 单只耳机

    private func drawEarbud(in ctx: inout GraphicsContext, side: Double, x: Double, y: Double, scale: Double, rotDeg: Double) {
        let bud = spec.bud
        let pal = spec.palette

        var budCtx = ctx
        budCtx.translateBy(x: x, y: y)
        budCtx.rotate(by: .degrees(rotDeg))
        budCtx.scaleBy(x: scale * side, y: scale)

        // A. 粗短耳机柄
        let stemPath = Path { p in
            p.move(to: CGPoint(x: 3.5, y: -18))
            p.addQuadCurve(to: CGPoint(x: 20.5, y: -6), control: CGPoint(x: 20.5, y: -18))
            p.addLine(to: CGPoint(x: 19.6, y: 32.0))
            p.addQuadCurve(to: CGPoint(x: 11.5, y: 42.0), control: CGPoint(x: 19.4, y: 42.0))
            p.addQuadCurve(to: CGPoint(x: 3.5, y: 32.0), control: CGPoint(x: 3.6, y: 42.0))
            p.closeSubpath()
        }
        budCtx.fill(
            stemPath,
            with: .linearGradient(Gradient(stops: pal.stem), startPoint: CGPoint(x: 2, y: 0), endPoint: CGPoint(x: 21, y: 0))
        )

        // B. 饱满的声学腔体
        var headCtx = budCtx
        headCtx.translateBy(x: bud.headOffset.x, y: bud.headOffset.y)
        headCtx.rotate(by: .radians(bud.headRotation))
        let headPath = Path(ellipseIn: bud.headRect)
        headCtx.fill(headPath, with: .radialGradient(Gradient(stops: pal.head), center: CGPoint(x: 4, y: -9), startRadius: 3, endRadius: 28))
        headCtx.stroke(headPath, with: .color(pal.headStroke), lineWidth: 1.0)

        // AirPods 黑色出音网
        if bud.hasMeshVent {
            var ventCtx = budCtx
            ventCtx.translateBy(x: 5.2, y: -31.0)
            ventCtx.rotate(by: .radians(-0.45))
            ventCtx.fill(Path(roundedRect: CGRect(x: -6.2, y: -3.2, width: 12.4, height: 6.4), cornerRadius: 3.2), with: .color(pal.meshVent))
        }

        // C. 硅胶耳塞
        if let tip = bud.earTip {
            var tipCtx = budCtx
            tipCtx.translateBy(x: -17.5, y: -16.5)
            tipCtx.rotate(by: .radians(-0.48))
            let tipPath = Path { p in
                p.move(to: CGPoint(x: 4.0, y: -14.2))
                p.addCurve(to: CGPoint(x: -15.2, y: 0), control1: CGPoint(x: -4.5, y: -15.8), control2: CGPoint(x: -14.5, y: -11.5))
                p.addCurve(to: CGPoint(x: 4.0, y: 14.2), control1: CGPoint(x: -14.5, y: 11.5), control2: CGPoint(x: -4.5, y: 15.8))
                p.addCurve(to: CGPoint(x: 4.0, y: -14.2), control1: CGPoint(x: 1.2, y: 7.2), control2: CGPoint(x: 1.2, y: -7.2))
                p.closeSubpath()
            }
            tipCtx.fill(
                tipPath,
                with: .radialGradient(Gradient(colors: tip.colors), center: CGPoint(x: -4.5, y: -5.5), startRadius: 2, endRadius: 17)
            )
            if let hole = tip.innerHole {
                tipCtx.fill(Path(ellipseIn: CGRect(x: -13.8, y: -5.3, width: 7.2, height: 11.6)), with: .color(hole))
            }
        }
    }
}
