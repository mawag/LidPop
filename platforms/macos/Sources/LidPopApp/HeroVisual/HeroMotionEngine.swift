import Foundation

// 主视觉动效引擎：四段式阻尼弹簧时间轴 + 声学共振反馈（浮光磁悬 · 悬浮陈列）。
// 引擎只负责「数值随时间怎么走」，画什么交给矢量场景或皮肤精灵层，换型号不用碰这里。

// 动效风格锁定为「浮光磁悬」+「悬浮陈列」终态（入场微倾拉清后归零至 0° 端正陈列）。

// MARK: - 声场模式

/// 声场微光的四种形态：降噪向内收束、通透向外舒张、自适应交错脉动、关闭只留一层中性柔光
enum HeroAuraMode: Equatable {
    case off
    case anc
    case transparency
    case adaptive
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

/// 交给场景渲染的一帧数值，场景与精灵层只读不写
struct HeroFrame {
    /// 阶段 1：唤醒微浮（缩放 0.80→1、上抬 22→0）
    var caseScale: Double
    var caseLift: Double
    /// 阶段 2：翻盖 / 头梁展开 / 双层滑升，0 合上，1 打开，允许小幅过冲
    var lid: Double
    /// 阶段 3：左右耳错峰浮出
    var budL: Double
    var budR: Double
    /// 阶段 4：影棚背光强度
    var aura: Double
    /// 头戴式耳罩的金属流光扫过进度，0 到 1 之外表示没有在扫
    var sheen: Double
    /// 开盖后向最终陈列机位过渡的进度，0 是初始机位，1 是最终机位
    var showcase: Double
    /// 合盖瞬间的轻微回弹
    var closeBump: Double
    /// 切换聆听模式时的机身弹性共振缩放（降噪向内微收、通透向外微张）
    var modePulse: Double
    /// 入场焦外模糊半径（4.5→0），归零后停止模糊以免损耗渲染性能
    var entryBlur: Double
    /// 入场俯仰仰角（+8°→0°），归零至端正陈列角度
    var entryTiltX: Double
    /// 入场偏航角（-6°/-9.5°→0°），归零至端正陈列角度
    var entryTiltY: Double
    /// 距最近一次声学脉冲触发的秒数（驱动 3 重瞬态声波与背光提亮）
    var modeElapsed: Double
    /// 当前目标是否为开盖态
    var isOpen: Bool
    /// 动画累计时间，驱动呼吸、LED 和持续声场波纹
    var time: Double
    var isDark: Bool
    var reduceMotion: Bool
}

// MARK: - 引擎

/// 用引用类型持有弹簧状态，TimelineView 每帧 tick 一次；不发布任何属性，避免逐帧触发 SwiftUI 重建
final class HeroMotionEngine: ObservableObject {
    private var caseScale  = DampedSpring(value: 0.80, target: 1.0, stiffness: 200, damping: 18.5)
    private var caseLift   = DampedSpring(value: 22.0, target: 0.0, stiffness: 195, damping: 18.5)
    private var lid        = DampedSpring(value: 0.0,  target: 0.0, stiffness: 175, damping: 16.0)
    private var budL       = DampedSpring(value: 0.0,  target: 0.0, stiffness: 155, damping: 15.5)
    private var budR       = DampedSpring(value: 0.0,  target: 0.0, stiffness: 155, damping: 15.5)
    private var aura       = DampedSpring(value: 0.0,  target: 0.0, stiffness: 95,  damping: 14.5)
    private var showcase   = DampedSpring(value: 0.0,  target: 0.0, stiffness: 130, damping: 16.0)
    private var modePulse  = DampedSpring(value: 1.0,  target: 1.0, stiffness: 280, damping: 16.5)
    private var entryBlur  = DampedSpring(value: 4.5,  target: 0.0, stiffness: 170, damping: 20.0)
    private var entryTiltX = DampedSpring(value: 8.0,  target: 0.0, stiffness: 160, damping: 17.0)
    private var entryTiltY = DampedSpring(value: -6.0, target: 0.0, stiffness: 155, damping: 17.0)

    private var seqElapsed: Double = 0
    private var elapsedTime: Double = 0
    private var modeElapsed: Double = 10.0
    private var entranceBurstFired: Bool = false
    private var closeBump: Double = 0
    private var lastDate: Date?
    private var isOpen: Bool = true
    private var closeLidDelayRemaining: Double = 0

    /// 从头播放开盖序列
    func playOpen(reduceMotion: Bool, isOverEar: Bool = false) {
        isOpen = true
        seqElapsed = 0
        closeLidDelayRemaining = 0
        if reduceMotion {
            // 减弱动态效果：直接给出端正展开态，关闭位移与共振
            caseScale.reset(to: 1.0, target: 1.0)
            caseLift.reset(to: 0.0, target: 0.0)
            lid.reset(to: 1.0, target: 1.0)
            budL.reset(to: 1.0, target: 1.0)
            budR.reset(to: 1.0, target: 1.0)
            aura.reset(to: 1.0, target: 1.0)
            showcase.reset(to: 1.0, target: 1.0)
            modePulse.reset(to: 1.0, target: 1.0)
            entryBlur.reset(to: 0.0, target: 0.0)
            entryTiltX.reset(to: 0.0, target: 0.0)
            entryTiltY.reset(to: 0.0, target: 0.0)
            modeElapsed = 10.0
            entranceBurstFired = true
            return
        }
        caseScale.reset(to: 0.80, target: 1.0)
        caseLift.reset(to: 22.0, target: 0.0)
        entryBlur.reset(to: 4.5, target: 0.0)
        entryTiltX.reset(to: 8.0, target: 0.0)
        entryTiltY.reset(to: isOverEar ? -9.5 : -6.0, target: 0.0)
        modePulse.reset(to: 1.0, target: 1.0)

        lid.reset(to: 0.0, target: 0.0)
        budL.reset(to: 0.0, target: 0.0)
        budR.reset(to: 0.0, target: 0.0)
        aura.reset(to: 0.0, target: 0.0)
        showcase.reset(to: 0.0, target: 0.0)
        modeElapsed = 10.0
        entranceBurstFired = false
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
            modePulse.reset(to: 1.0, target: 1.0)
            entryBlur.reset(to: 0.0, target: 0.0)
            entryTiltX.reset(to: 0.0, target: 0.0)
            entryTiltY.reset(to: 0.0, target: 0.0)
            modeElapsed = 10.0
            return
        }
        budL.target = 0.0
        budR.target = 0.0
        aura.target = 0.0
        showcase.target = 0.0
        entryBlur.target = 0.0
        entryTiltX.target = 0.0
        entryTiltY.target = 0.0
        modePulse.target = 1.0
        closeLidDelayRemaining = 0.14
    }

    /// 弹窗收起时调用：回到开盖起始姿态并丢弃时间基准。
    /// 下次弹窗淡入的前几十毫秒画的就是起始帧，不会闪一下上次停住的画面。
    func prepareForNextShow(reduceMotion: Bool, isOverEar: Bool = false) {
        playOpen(reduceMotion: reduceMotion, isOverEar: isOverEar)
        closeBump = 0
        lastDate = nil
        modeElapsed = 10.0
    }

    /// 切换聆听模式时触发 3 重瞬态声波脉冲与机身微幅弹性共振
    func triggerModeSwitch(to mode: HeroAuraMode, reduceMotion: Bool) {
        guard !reduceMotion else { return }
        modeElapsed = 0
        switch mode {
        case .anc:
            // 向内微收锁紧，传达隔绝噪音的耳压感
            modePulse.velocity = -0.65
        case .transparency:
            // 向外轻盈舒张，传达环境声自然透入感
            modePulse.velocity = 0.72
        case .adaptive:
            modePulse.velocity = -0.42
        case .off:
            modePulse.velocity = -0.28
        }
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

        modeElapsed += rawDt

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
            entryBlur.target = 0.0
            entryTiltX.target = 0.0
            entryTiltY.target = 0.0

            // 80ms 点亮影棚背光并同步触发开场声学波纹
            if ms >= 80 {
                aura.target = 1.0
                if !entranceBurstFired {
                    entranceBurstFired = true
                    modeElapsed = 0
                }
            }
            if ms >= 105 { lid.target = 1.0 }
            if ms >= 210 { budL.target = 1.0 }
            if ms >= 250 { budR.target = 1.0 }
            if ms >= 310 { showcase.target = 1.0 }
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
        modePulse.step(dt: rawDt)
        entryBlur.step(dt: rawDt)
        entryTiltX.step(dt: rawDt)
        entryTiltY.step(dt: rawDt)
    }

    func stepAndFrame(now: Date, isDark: Bool, reduceMotion: Bool) -> HeroFrame {
        tick(now: now, reduceMotion: reduceMotion)
        return frame(isDark: isDark, reduceMotion: reduceMotion)
    }

    /// 开盖后 210ms 起，600ms 内流光从耳罩上沿扫到下沿
    private func sheenProgress(reduceMotion: Bool) -> Double {
        guard isOpen, !reduceMotion else { return 0 }
        return max(0, min(1, (seqElapsed * 1000.0 - 210.0) / 600.0))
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
            modePulse: modePulse.value,
            entryBlur: max(0.0, entryBlur.value),
            entryTiltX: entryTiltX.value,
            entryTiltY: entryTiltY.value,
            modeElapsed: modeElapsed,
            isOpen: isOpen,
            time: elapsedTime,
            isDark: isDark,
            reduceMotion: reduceMotion
        )
    }
}
