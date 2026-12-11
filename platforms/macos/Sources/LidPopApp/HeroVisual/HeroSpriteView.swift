import AppKit
import SwiftUI

/// 本地皮肤贴图渲染层：承接 `HeroFrame` 的弹簧动效与浮光磁悬呼吸感，
/// 支持单图、双层开盖（前壳前景遮罩 + 上盖平滑滑升）以及独立合盖贴图。
struct HeroSpriteView: View {
    let spec: HeroSpriteSpec
    let frame: HeroFrame

    private var floatY: Double {
        frame.reduceMotion ? 0 : sin(frame.time * 1.85) * 2.6 * min(1.0, frame.aura)
    }

    private var fullImage: NSImage? {
        spec.fullImageURL.flatMap { HeroImageCache.shared.image(for: $0, fingerprint: spec.fingerprint) }
    }

    private var frontImage: NSImage? {
        spec.frontImageURL.flatMap { HeroImageCache.shared.image(for: $0, fingerprint: spec.fingerprint) }
    }

    private var upperImage: NSImage? {
        spec.upperImageURL.flatMap { HeroImageCache.shared.image(for: $0, fingerprint: spec.fingerprint) }
    }

    private var closedImage: NSImage? {
        spec.closedImageURL.flatMap { HeroImageCache.shared.image(for: $0, fingerprint: spec.fingerprint) }
    }

    var body: some View {
        let stageScale = frame.caseScale * spec.scale
        let shadowScale = max(0.55, 0.74 + 0.26 * frame.caseScale - (floatY / 58.0))
        let shadowOpacity = max(0.0, min(1.0, frame.caseScale * 0.92))

        ZStack {
            // 底部接触阴影：随入场缩放与呼吸高度微幅联动
            Ellipse()
                .fill(
                    RadialGradient(
                        gradient: HeroCanvas.contactShadow(isDark: frame.isDark),
                        center: .center,
                        startRadius: 6,
                        endRadius: 74
                    )
                )
                .frame(width: 148 * shadowScale, height: 18)
                .blur(radius: 6)
                .opacity(shadowOpacity)
                .offset(y: 72)

            // 耳机贴图主体
            spriteBody
                .frame(width: 196, height: 162)
                .shadow(
                    color: Color.black.opacity(frame.isDark ? 0.28 : 0.12),
                    radius: 7,
                    y: 4
                )
                .scaleEffect(stageScale)
                .offset(y: spec.offsetY + frame.caseLift + floatY)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var spriteBody: some View {
        if !frame.isOpen, let closed = closedImage {
            // 显式提供了合盖图时直接切到合盖外观
            spriteImage(closed)
        } else if let front = frontImage, let upper = upperImage {
            if frame.isOpen {
                // 开盖双层滑升：前壳稳住作前景遮罩，上盖从前壳后方平滑升起并轻微舒展（避免极端压扁穿帮）
                let p = max(0.0, min(1.06, frame.lid))
                let slideY = (1.0 - min(1.0, p)) * 28.0
                let stretchY = 0.88 + 0.12 * min(1.03, p)
                let upperAlpha = frame.reduceMotion ? 1.0 : min(1.0, p * 2.2)

                ZStack {
                    spriteImage(upper)
                        .scaleEffect(x: 1.0, y: stretchY, anchor: .bottom)
                        .offset(y: slideY)
                        .opacity(upperAlpha)

                    spriteImage(front)
                }
            } else {
                // 未提供独立合盖图时，保持完整双层（或整图）并做微缩轻沉，避免上盖缩没露出半截空壳
                let fallback = fullImage
                Group {
                    if let fallback {
                        spriteImage(fallback)
                    } else {
                        ZStack {
                            spriteImage(upper)
                            spriteImage(front)
                        }
                    }
                }
                .scaleEffect(0.90)
                .offset(y: 6)
                .opacity(0.72)
            }
        } else if let full = fullImage {
            spriteImage(full)
                .scaleEffect(frame.isOpen ? 1.0 : 0.90)
                .offset(y: frame.isOpen ? 0 : 6)
                .opacity(frame.isOpen ? 1.0 : 0.72)
        } else if let closed = closedImage {
            spriteImage(closed)
        }
    }

    private func spriteImage(_ image: NSImage) -> some View {
        Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
    }
}
