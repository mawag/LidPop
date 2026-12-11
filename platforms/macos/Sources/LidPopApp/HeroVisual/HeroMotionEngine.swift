import Foundation

// 主视觉动效引擎：四段式阻尼弹簧时间轴，移植自 LidPop-Motion-Kit。
// 引擎只负责「数值随时间怎么走」，画什么交给各个 HeroScene，换型号不用碰这里。

// 动效风格固定为浮光磁悬（始终绘制声场），开盖后的最终机位沿用原「悬浮陈列」的姿态。

// MARK: - 声场模式

/// 声场微光的三种形态：降噪向内收、通透向外散、关闭只留一层中性柔光
enum HeroAuraMode: Equatable {
    case off
    case anc
    case transparency
}

// MARK: - 阻尼弹簧

struct DampedSpring {
    var value: Double
    var target: Double
    var velocity: Double = 0
    var stiffness: Double
    var damping: Double

    mutating func step(dt: Double) {
        let force = (target - value) * stiffness
        let accel = force - velocity * damping
        velocity += accel * dt
        value += velocity * dt
    }

    mutating func reset(to initial: Double, target newTarget: Double) {
        value = initial
        target = newTarget
        velocity = 0
    }
}

// MARK: - 单帧快照

/// 交给场景渲染的一帧数值，场景只读不写
struct HeroFrame {
    /// 阶段 1：唤醒微浮（缩放 0.85→1、上抬 18→0）
    var caseScale: Double
    var caseLift: Double
    /// 阶段 2：翻盖 / 头梁展开，0 合上，1 打开，允许小幅过冲
    var lid: Double
    /// 阶段 3：左右耳错峰浮出
    var budL: Double
    var budR: Double
    /// 阶段 4：声场微光强度
    var aura: Double
    /// 头戴式耳罩的金属流光扫过进度，0 到 1 之外表示没有在扫
    var sheen: Double
    /// 开盖后向最终陈列机位过渡的进度，0 是初始机位，1 是最终机位
    var showcase: Double
    /// 合盖瞬间的轻微回弹
    var closeBump: Double
    /// 动画累计时间，驱动呼吸、LED 和声场波纹
    var time: Double
    var isDark: Bool
    var reduceMotion: Bool
}

// MARK: - 引擎

/// 用引用类型持有弹簧状态，Canvas 每帧 tick 一次；不发布任何属性，避免逐帧触发 SwiftUI 重建
final class HeroMotionEngine: ObservableObject {
    private var caseScale = DampedSpring(value: 0.85, target: 1.0, stiffness: 220, damping: 20)
    private var caseLift  = DampedSpring(value: 18.0, target: 0.0, stiffness: 210, damping: 20)
    private var lid       = DampedSpring(value: 0.0,  target: 0.0, stiffness: 175, damping: 16)
    private var budL      = DampedSpring(value: 0.0,  target: 0.0, stiffness: 155, damping: 15.5)
    private var budR      = DampedSpring(value: 0.0,  target: 0.0, stiffness: 155, damping: 15.5)
    private var aura      = DampedSpring(value: 0.0,  target: 0.0, stiffness: 90,  damping: 14)
    private var showcase  = DampedSpring(value: 0.0,  target: 0.0, stiffness: 130, damping: 16)

    private var seqElapsed: Double = 0
    private var elapsedTime: Double = 0
    private var closeBump: Double = 0
    private var lastDate: Date?
    private var isOpen: Bool = true
    private var closeLidDelayRemaining: Double = 0

    /// 从头播放开盖序列
    func playOpen(reduceMotion: Bool) {
        isOpen = true
        seqElapsed = 0
        closeLidDelayRemaining = 0
        if reduceMotion {
            // 减弱动态效果：直接给出静态展开态
            caseScale.reset(to: 1.0, target: 1.0)
            caseLift.reset(to: 0.0, target: 0.0)
            lid.reset(to: 1.0, target: 1.0)
            budL.reset(to: 1.0, target: 1.0)
            budR.reset(to: 1.0, target: 1.0)
            aura.reset(to: 1.0, target: 1.0)
            showcase.reset(to: 1.0, target: 1.0)
            return
        }
        caseScale.reset(to: 0.85, target: 1.0)
        caseLift.reset(to: 18.0, target: 0.0)
        lid.reset(to: 0.0, target: 0.0)
        budL.reset(to: 0.0, target: 0.0)
        budR.reset(to: 0.0, target: 0.0)
        aura.reset(to: 0.0, target: 0.0)
        showcase.reset(to: 0.0, target: 0.0)
    }

    /// 合盖：双耳先回落，140ms 后盒盖闭合
    func playClose(reduceMotion: Bool) {
        isOpen = false
        if reduceMotion {
            budL.reset(to: 0.0, target: 0.0)
            budR.reset(to: 0.0, target: 0.0)
            lid.reset(to: 0.0, target: 0.0)
            aura.reset(to: 0.0, target: 0.0)
            showcase.reset(to: 0.0, target: 0.0)
            return
        }
        budL.target = 0.0
        budR.target = 0.0
        aura.target = 0.0
        showcase.target = 0.0
        closeLidDelayRemaining = 0.14
    }

    /// 弹窗收起时调用：回到开盖起始姿态并丢弃时间基准。
    /// 下次弹窗淡入的前几十毫秒画的就是起始帧，不会闪一下上次停住的画面。
    func prepareForNextShow(reduceMotion: Bool) {
        playOpen(reduceMotion: reduceMotion)
        closeBump = 0
        lastDate = nil
    }

    func tick(
        now: Date,
        reduceMotion: Bool
    ) {
        let rawDt: Double
        if let last = lastDate {
            rawDt = min(0.05, max(0.001, now.timeIntervalSince(last)))
        } else {
            rawDt = 1.0 / 60.0
        }
        lastDate = now

        if reduceMotion {
            showcase.value = isOpen ? 1.0 : 0.0
            return
        }

        elapsedTime += rawDt

        if isOpen {
            seqElapsed += rawDt
            let ms = seqElapsed * 1000.0
            caseScale.target = 1.0
            caseLift.target = 0.0
            if ms >= 120 { lid.target = 1.0 }
            if ms >= 260 { budL.target = 1.0 }
            if ms >= 305 { budR.target = 1.0 }
            if ms >= 380 {
                aura.target = 1.0
                showcase.target = 1.0
            }
        } else {
            if closeLidDelayRemaining > 0 {
                closeLidDelayRemaining -= rawDt
                if closeLidDelayRemaining <= 0 {
                    lid.target = 0.0
                }
            }
            if lid.value < 0.04 && abs(lid.velocity) > 0.6 {
                closeBump = 1.0
            }
            closeBump *= pow(0.04, rawDt)
        }

        caseScale.step(dt: rawDt)
        caseLift.step(dt: rawDt)
        lid.step(dt: rawDt)
        budL.step(dt: rawDt)
        budR.step(dt: rawDt)
        aura.step(dt: rawDt)
        showcase.step(dt: rawDt)
    }

    /// 开盖后 260ms 起，620ms 内流光从耳罩上沿扫到下沿
    private func sheenProgress(reduceMotion: Bool) -> Double {
        guard isOpen, !reduceMotion else { return 0 }
        return max(0, min(1, (seqElapsed * 1000.0 - 260.0) / 620.0))
    }

    func frame(isDark: Bool, reduceMotion: Bool) -> HeroFrame {
        HeroFrame(
            caseScale: caseScale.value,
            caseLift: caseLift.value,
            lid: lid.value,
            budL: budL.value,
            budR: budR.value,
            aura: aura.value,
            sheen: sheenProgress(reduceMotion: reduceMotion),
            showcase: showcase.value,
            closeBump: closeBump,
            time: elapsedTime,
            isDark: isDark,
            reduceMotion: reduceMotion
        )
    }
}
