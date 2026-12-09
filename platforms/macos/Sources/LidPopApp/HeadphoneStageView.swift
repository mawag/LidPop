import LidPopFFI
import SwiftUI

// MARK: - 3 层错峰同心声学波纹（使用独立 Driver 类规避 SwiftUI onChange 旧值捕获）

private struct WaveConfig: Equatable {
    let isActive: Bool
    let mode: FfiAncMode?
    let reduceMotion: Bool
}

@MainActor
private final class AcousticWaveDriver: ObservableObject {
    @Published var waveTime: TimeInterval = 0
    private var timer: Timer?

    func update(config: WaveConfig) {
        let shouldRun = config.isActive && !config.reduceMotion && config.mode != nil && config.mode != .off
        if shouldRun {
            start()
        } else {
            stop()
        }
    }

    private func start() {
        guard timer == nil else { return }
        let interval: TimeInterval = 1.0 / 60.0
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.waveTime += interval
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    deinit {
        timer?.invalidate()
    }
}

struct AcousticWaveView: View {
    let mode: FfiAncMode?
    let isActive: Bool
    let reduceMotion: Bool

    @StateObject private var driver = AcousticWaveDriver()

    private var config: WaveConfig {
        WaveConfig(isActive: isActive, mode: mode, reduceMotion: reduceMotion)
    }

    private var shouldRenderWaves: Bool {
        config.isActive && !config.reduceMotion && config.mode != nil && config.mode != .off
    }

    private var isInward: Bool {
        mode == .noiseCancellation
    }

    private var waveColor: Color {
        mode?.accentColor ?? LidPopPalette.offSlate
    }

    private var cycleDuration: Double {
        isInward ? 2.1 : 2.2
    }

    var body: some View {
        ZStack {
            if shouldRenderWaves {
                ForEach(0..<3, id: \.self) { index in
                    let rawPhase = (driver.waveTime / cycleDuration + Double(index) / 3.0)
                        .truncatingRemainder(dividingBy: 1.0)
                    let phase = rawPhase < 0 ? rawPhase + 1.0 : rawPhase
                    let scale = isInward
                        ? (1.44 - phase * 0.72)
                        : (0.72 + phase * 0.76)
                    let alpha = sin(phase * .pi) * 0.62

                    Circle()
                        .stroke(
                            waveColor.opacity(alpha),
                            style: StrokeStyle(
                                lineWidth: 1.8,
                                dash: (isInward && index == 2) ? [4, 4] : []
                            )
                        )
                        .frame(width: 106, height: 106)
                        .scaleEffect(scale)
                }
            }
        }
        .onAppear { driver.update(config: config) }
        .onChange(of: config) { newConfig in
            driver.update(config: newConfig)
        }
        .onDisappear { driver.stop() }
    }
}

// MARK: - 3D 立体入耳式耳机 + 充电盒开盖舞台

private struct EarbudsCase3DView: View {
    let accentColor: Color
    let ledColor: Color
    let lidOpened: Bool
    let budsRisen: Bool
    let floatOffset: CGFloat
    let swayAngle: Double

    var body: some View {
        ZStack(alignment: .bottom) {
            // 1. 充电盒后盖（先以底部铰链为轴向后 3D 掀开，再偏移至盒身上缘）
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            lidOpened ? Color(white: 0.84) : Color.white,
                            lidOpened ? Color(white: 0.74) : Color(white: 0.90)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: 88, height: 24)
                .overlay(
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.68), lineWidth: 0.6)
                )
                .shadow(color: .black.opacity(0.14), radius: 4, y: 2)
                .rotation3DEffect(
                    .degrees(lidOpened ? -116 : 0),
                    axis: (x: 1, y: 0, z: 0),
                    anchor: .bottom,
                    perspective: 0.48
                )
                .offset(y: -38)

            // 2. 盒内深色双槽腔体（随掀盖同步淡入）
            ZStack {
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [Color.black.opacity(0.32), Color.black.opacity(0.12)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: 74, height: 15)

                // 金属铰链高光条
                Capsule()
                    .fill(Color.white.opacity(0.65))
                    .frame(width: 28, height: 2.5)
                    .offset(y: -5)
            }
            .offset(y: -36)
            .opacity(lidOpened ? 1 : 0)

            // 3. 左右分体带柄耳机（自盒内弹起升空 + 常驻微悬浮）
            HStack(spacing: 16) {
                SingleEarbudView(isLeft: true, accentColor: accentColor)
                SingleEarbudView(isLeft: false, accentColor: accentColor)
            }
            .offset(y: (budsRisen ? -36 : 18) + (budsRisen ? floatOffset : 0))
            .scaleEffect(budsRisen ? 1.06 : 0.60)
            .opacity(budsRisen ? 1.0 : 0.0)

            // 4. 充电盒下半身主体 + 绿色 LED 呼吸状态灯
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color(white: 0.98), Color(white: 0.89)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 88, height: 46)
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.82), lineWidth: 0.75)
                    )
                    .shadow(color: .black.opacity(0.16), radius: 10, y: 5)

                // 盒盖开启凹槽线
                Capsule()
                    .fill(Color.black.opacity(0.10))
                    .frame(width: 26, height: 2.5)
                    .offset(y: -17)

                // 正面 LED 指示灯
                Circle()
                    .fill(ledColor)
                    .frame(width: 6, height: 6)
                    .shadow(color: ledColor.opacity(0.85), radius: lidOpened ? 5 : 2)
                    .opacity(lidOpened ? 0.95 : 0.28)
                    .offset(y: -2)
            }
        }
        .frame(height: 118)
        .rotation3DEffect(.degrees(swayAngle), axis: (x: 0, y: 1, z: 0), perspective: 0.55)
    }
}

/// 单侧入耳式耳机微绘制（含耳塞头、声学开孔与降噪侧边光条）
private struct SingleEarbudView: View {
    let isLeft: Bool
    let accentColor: Color

    var body: some View {
        ZStack(alignment: isLeft ? .topTrailing : .topLeading) {
            // 耳机柄
            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color.white, Color(white: 0.88)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .frame(width: 8.5, height: 34)
                .overlay(
                    // 降噪模式联动侧边指示条
                    Capsule()
                        .fill(accentColor.opacity(0.88))
                        .frame(width: 2, height: 14)
                        .offset(y: 4)
                )
                .offset(x: isLeft ? -4 : 4, y: 14)
                .shadow(color: .black.opacity(0.12), radius: 2, y: 2)

            // 耳机腔体与硅胶耳塞
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [Color.white, Color(white: 0.88)],
                            center: .topLeading,
                            startRadius: 2,
                            endRadius: 16
                        )
                    )
                    .frame(width: 21, height: 21)
                    .shadow(color: .black.opacity(0.12), radius: 3, y: 2)

                // 声学传感器黑点
                Capsule()
                    .fill(Color.black.opacity(0.68))
                    .frame(width: 4.5, height: 2.5)
                    .offset(x: isLeft ? -3 : 3, y: -3)

                // 入耳耳塞头
                Ellipse()
                    .fill(Color(white: 0.96))
                    .frame(width: 11, height: 13)
                    .overlay(
                        Ellipse()
                            .strokeBorder(Color.black.opacity(0.08), lineWidth: 0.5)
                    )
                    .offset(x: isLeft ? 8 : -8, y: 1)
            }
        }
        .frame(width: 28, height: 50)
    }
}

// MARK: - 3D 头戴式耳机特化舞台

private struct OverEarHeadphone3DView: View {
    let accentColor: Color
    let appeared: Bool
    let floatOffset: CGFloat
    let swayAngle: Double
    let reduceMotion: Bool

    var body: some View {
        ZStack {
            // 头梁立体弧线
            Circle()
                .trim(from: 0.54, to: 0.96)
                .stroke(
                    LinearGradient(
                        colors: [Color(white: 0.36), Color(white: 0.18), Color(white: 0.36)],
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    style: StrokeStyle(lineWidth: 9, lineCap: .round)
                )
                .frame(width: 82, height: 82)
                .overlay(
                    Circle()
                        .trim(from: 0.58, to: 0.92)
                        .stroke(Color.white.opacity(0.22), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                        .frame(width: 82, height: 82)
                )
                .offset(y: -4)

            // 金属伸缩支臂
            HStack(spacing: 66) {
                Capsule()
                    .fill(LinearGradient(colors: [Color(white: 0.86), Color(white: 0.62)], startPoint: .top, endPoint: .bottom))
                    .frame(width: 3.5, height: 20)
                Capsule()
                    .fill(LinearGradient(colors: [Color(white: 0.86), Color(white: 0.62)], startPoint: .top, endPoint: .bottom))
                    .frame(width: 3.5, height: 20)
            }
            .offset(y: 4)

            // 左右深空灰立体耳罩 + 内部柔软耳垫层次
            HStack(spacing: 42) {
                earCup(isLeft: true)
                earCup(isLeft: false)
            }
            .offset(y: 18)
        }
        .frame(height: 112)
        .scaleEffect(appeared ? 1.0 : 0.72)
        .opacity(appeared ? 1.0 : 0.0)
        .offset(y: appeared ? floatOffset : 8)
        .rotation3DEffect(
            .degrees(appeared ? swayAngle : (reduceMotion ? 0 : -140)),
            axis: (x: 0, y: 1, z: 0),
            perspective: 0.5
        )
    }

    private func earCup(isLeft: Bool) -> some View {
        ZStack {
            // 外部金属哑光壳体
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(white: 0.36), Color(white: 0.16)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 24, height: 42)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.24), lineWidth: 0.6)
                )
                .shadow(color: .black.opacity(0.24), radius: 6, y: 3)

            // 内侧柔软记忆海绵耳垫边
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(white: 0.12))
                .frame(width: 7, height: 34)
                .offset(x: isLeft ? 8 : -8)

            // 降噪模式侧边光条
            Capsule()
                .fill(accentColor.opacity(0.90))
                .frame(width: 2.2, height: 18)
                .offset(x: isLeft ? -5 : 5)
        }
    }
}

// MARK: - 主视觉舞台状态驱动器（引用类型避免 SwiftUI onChange 旧视图值捕获）

private struct StageTrigger: Equatable {
    let isActive: Bool
    let token: Int
    let formFactor: FfiFormFactor
    let reduceMotion: Bool
}

@MainActor
private final class StageAnimator: ObservableObject {
    @Published var lidOpened = false
    @Published var budsRisen = false
    @Published var overEarAppeared = false
    @Published var floatOffset: CGFloat = 0
    @Published var swayAngle: Double = 0
    @Published var flipAngle: Double = 0
    @Published var flipPulseScale: CGFloat = 1.0

    private var lastPlayedToken: Int = -1
    private var isActive = false
    private var continuousSpin = false
    private var reduceMotion = false
    private var floatActive = false
    private var motionTime: TimeInterval = 0
    private var scheduledTasks: [DispatchWorkItem] = []
    private var motionTimer: Timer?

    func apply(trigger: StageTrigger) {
        isActive = trigger.isActive
        reduceMotion = trigger.reduceMotion

        if !trigger.isActive {
            reset()
            return
        }

        guard trigger.token > 0, trigger.token != lastPlayedToken else { return }
        lastPlayedToken = trigger.token
        playEntranceSequence(formFactor: trigger.formFactor, token: trigger.token)
    }

    func setContinuousSpin(_ spin: Bool) {
        continuousSpin = spin
        syncMotionTimer()
        if !spin {
            withAnimation(LidPopMotion.springSnappy) {
                swayAngle = 0
            }
        }
    }

    func triggerFlip3D() {
        guard !reduceMotion else { return }
        withAnimation(.easeOut(duration: 0.25)) {
            flipPulseScale = 1.07
        }
        withAnimation(LidPopMotion.springFlip3D) {
            flipAngle += 360
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { [weak self] in
            withAnimation(.spring(response: 0.45, dampingFraction: 0.78)) {
                self?.flipPulseScale = 1.0
            }
        }
    }

    func stopTimers() {
        motionTimer?.invalidate()
        motionTimer = nil
    }

    private func reset() {
        lastPlayedToken = -1
        cancelScheduledTasks()
        stopTimers()
        lidOpened = false
        budsRisen = false
        overEarAppeared = false
        floatActive = false
        motionTime = 0
        floatOffset = 0
        swayAngle = 0
    }

    private func cancelScheduledTasks() {
        for item in scheduledTasks {
            item.cancel()
        }
        scheduledTasks.removeAll()
    }

    private func scheduleAfter(_ delay: TimeInterval, block: @escaping () -> Void) {
        let item = DispatchWorkItem(block: block)
        scheduledTasks.append(item)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func playEntranceSequence(formFactor: FfiFormFactor, token: Int) {
        cancelScheduledTasks()
        stopTimers()

        if reduceMotion {
            lidOpened = true
            budsRisen = true
            overEarAppeared = true
            floatActive = false
            floatOffset = 0
            swayAngle = 0
            return
        }

        lidOpened = false
        budsRisen = false
        overEarAppeared = false
        floatActive = false
        motionTime = 0
        floatOffset = 0
        swayAngle = 0

        if formFactor == .overEarSingle {
            scheduleAfter(0.08) { [weak self] in
                guard let self, self.isActive, self.lastPlayedToken == token else { return }
                withAnimation(.spring(response: 0.65, dampingFraction: 0.74)) {
                    self.overEarAppeared = true
                }
            }
            scheduleAfter(0.85) { [weak self] in
                guard let self, self.isActive, self.lastPlayedToken == token else { return }
                self.floatActive = true
                self.syncMotionTimer()
            }
        } else {
            // 阶段 2（160ms）：3D 充电盒掀盖
            scheduleAfter(0.16) { [weak self] in
                guard let self, self.isActive, self.lastPlayedToken == token else { return }
                withAnimation(LidPopMotion.springSnappy) {
                    self.lidOpened = true
                }
            }
            // 阶段 3（340ms）：双耳自盒内弹起升空
            scheduleAfter(0.34) { [weak self] in
                guard let self, self.isActive, self.lastPlayedToken == token else { return }
                withAnimation(.spring(response: 0.52, dampingFraction: 0.72)) {
                    self.budsRisen = true
                }
            }
            // 阶段 4（950ms）：常驻微悬浮呼吸与 3D 摇摆
            scheduleAfter(0.95) { [weak self] in
                guard let self, self.isActive, self.lastPlayedToken == token else { return }
                self.floatActive = true
                self.syncMotionTimer()
            }
        }
    }

    private func syncMotionTimer() {
        let needsTimer = isActive && !reduceMotion && (floatActive || continuousSpin)
        if needsTimer {
            guard motionTimer == nil else { return }
            let interval: TimeInterval = 1.0 / 60.0
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.motionTime += interval
                    self.floatOffset = self.floatActive ? CGFloat(sin(self.motionTime * 2.1) * 4.5) : 0
                    if self.continuousSpin {
                        self.swayAngle = sin(self.motionTime * 1.5) * 24.0
                    }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            motionTimer = timer
        } else {
            stopTimers()
        }
    }

    deinit {
        motionTimer?.invalidate()
    }
}

// MARK: - 统一主视觉舞台容器

struct HeadphoneStageView: View {
    let formFactor: FfiFormFactor
    let noiseMode: FfiAncMode?
    let isCharging: Bool
    let isActive: Bool
    let appearanceToken: Int
    let flipTrigger: Int
    let continuousSpin: Bool
    let reduceMotion: Bool

    @StateObject private var animator = StageAnimator()

    private var glowColor: Color {
        if isCharging { return LidPopPalette.batteryGreen }
        return noiseMode?.accentColor ?? .accentColor
    }

    private var earbudAccent: Color {
        noiseMode?.accentColor ?? LidPopPalette.offSlate
    }

    private var stageTrigger: StageTrigger {
        StageTrigger(
            isActive: isActive,
            token: appearanceToken,
            formFactor: formFactor,
            reduceMotion: reduceMotion
        )
    }

    var body: some View {
        ZStack {
            // 底层环境氛围光晕（随降噪模式平滑切换颜色）
            Circle()
                .fill(glowColor.opacity(0.28))
                .frame(width: 132, height: 132)
                .blur(radius: 26)
                .animation(.easeInOut(duration: 0.45), value: glowColor)

            // 3 层错峰声学波纹
            AcousticWaveView(mode: noiseMode, isActive: isActive, reduceMotion: reduceMotion)

            // 耳机主体（入耳式 3D 掀盖 vs 头戴式 3D 展开）
            Group {
                if formFactor == .overEarSingle {
                    OverEarHeadphone3DView(
                        accentColor: earbudAccent,
                        appeared: animator.overEarAppeared,
                        floatOffset: animator.floatOffset,
                        swayAngle: animator.swayAngle,
                        reduceMotion: reduceMotion
                    )
                } else {
                    EarbudsCase3DView(
                        accentColor: earbudAccent,
                        ledColor: isCharging ? LidPopPalette.batteryAmber : LidPopPalette.batteryGreen,
                        lidOpened: animator.lidOpened,
                        budsRisen: animator.budsRisen,
                        floatOffset: animator.floatOffset,
                        swayAngle: animator.swayAngle
                    )
                }
            }
            .scaleEffect(animator.flipPulseScale)
            .rotation3DEffect(.degrees(animator.flipAngle), axis: (x: 0, y: 1, z: 0), perspective: 0.5)

            if isCharging {
                Image(systemName: "bolt.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.white, LidPopPalette.batteryGreen)
                    .shadow(color: LidPopPalette.batteryGreen.opacity(0.4), radius: 4)
                    .offset(x: 42, y: 34)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .frame(height: 128)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onTapGesture {
            animator.triggerFlip3D()
        }
        .help("点击体验 360° 旋转展示")
        .onAppear {
            animator.apply(trigger: stageTrigger)
        }
        .onChange(of: stageTrigger) { newTrigger in
            animator.apply(trigger: newTrigger)
        }
        .onChange(of: continuousSpin) { newSpin in
            animator.setContinuousSpin(newSpin)
        }
        .onChange(of: flipTrigger) { _ in
            animator.triggerFlip3D()
        }
        .onDisappear {
            animator.stopTimers()
        }
    }
}
