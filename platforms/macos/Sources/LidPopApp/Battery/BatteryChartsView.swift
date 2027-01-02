import LidPopFFI
import SwiftUI

/// 电池分析文案与格式化助手（全部使用字面量 L10n.t / L10n.f 以满足 check-i18n.py 静态扫描）
enum BatteryTextHelper {
    static func profileTitle(_ profile: FfiUsageProfile) -> String {
        switch profile {
        case .callMic: return L10n.t("battery.profile.call_mic")
        case .audioAnc: return L10n.t("battery.profile.audio_anc")
        case .audioTransparency: return L10n.t("battery.profile.audio_transparency")
        case .audioAdaptive: return L10n.t("battery.profile.audio_adaptive")
        case .audioOff: return L10n.t("battery.profile.audio_off")
        case .connectedIdle: return L10n.t("battery.profile.idle")
        case .mixed: return L10n.t("battery.profile.mixed")
        }
    }

    static func balanceTitle(_ severity: FfiEarBalanceSeverity) -> String {
        switch severity {
        case .balanced: return L10n.t("battery.balance.balanced")
        case .mild: return L10n.t("battery.balance.mild")
        case .noticeable: return L10n.t("battery.balance.noticeable")
        }
    }

    static func rangeTitle(_ range: FfiBatteryTimeRange) -> String {
        switch range {
        case .days7: return L10n.t("battery.range.7d")
        case .days30: return L10n.t("battery.range.30d")
        case .days90: return L10n.t("battery.range.90d")
        case .all: return L10n.t("battery.range.all")
        }
    }

    static func formatShortDuration(minutes: UInt64) -> String {
        let h = minutes / 60
        let m = minutes % 60
        if h > 0 {
            return L10n.f("battery.duration.hm_compact", Int(h), Int(m))
        }
        return L10n.f("battery.duration.m_compact", Int(m))
    }

    static func formatHours(_ hours: Double) -> String {
        String(format: "%.1fh", hours)
    }

    private static let clockFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt
    }()

    private static let compactDayTimeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "M/d HH:mm"
        return fmt
    }()

    private static let shortDayFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "M/d"
        return fmt
    }()

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    static func formatByteCount(_ bytes: UInt64) -> String {
        byteFormatter.string(fromByteCount: Int64(bytes))
    }

    static func formatClock(_ tsMs: UInt64) -> String {
        clockFormatter.string(from: Date(timeIntervalSince1970: Double(tsMs) / 1000.0))
    }

    static func formatCompactDayTime(_ tsMs: UInt64) -> String {
        let date = Date(timeIntervalSince1970: Double(tsMs) / 1000.0)
        let cal = Calendar.current
        let clock = formatClock(tsMs)
        if cal.isDateInToday(date) {
            return "\(L10n.t("battery.day.today")) \(clock)"
        }
        if cal.isDateInYesterday(date) {
            return "\(L10n.t("battery.day.yesterday")) \(clock)"
        }
        return compactDayTimeFormatter.string(from: date)
    }

    static func sessionDayLabel(_ tsMs: UInt64) -> String {
        let date = Date(timeIntervalSince1970: Double(tsMs) / 1000.0)
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            return L10n.t("battery.day.today")
        }
        if cal.isDateInYesterday(date) {
            return L10n.t("battery.day.yesterday")
        }
        return shortDayFormatter.string(from: date)
    }

    static func sessionTimeRange(startMs: UInt64, endMs: UInt64) -> String {
        "\(sessionDayLabel(startMs)) \(formatClock(startMs))–\(formatClock(endMs))"
    }

    static func sessionTitle(_ s: FfiBatterySession) -> String {
        if s.kind == .charge {
            return L10n.t("battery.session.title_charge")
        }
        if s.diagnosisTags.contains(.suspectedMultipointIdle) {
            return L10n.t("battery.session.title_idle_high")
        }
        if s.diagnosisTags.contains(.singleEarEarlyOffline) {
            return L10n.f("battery.session.title_single_ear_off", profileTitle(s.profile))
        }
        if s.diagnosisTags.contains(.callSlopeSpike) && s.profile != .callMic {
            return L10n.f("battery.session.title_with_call", profileTitle(s.profile))
        }
        return profileTitle(s.profile)
    }

    static func diagnosisSummary(for s: FfiBatterySession) -> String {
        if s.kind == .charge {
            if let cost = s.caseChargeCostPctPerFull {
                return L10n.f("battery.diag.charge_with_case_cost", cost)
            }
            if let rate = s.chargeRatePctPer10min {
                return L10n.f("battery.diag.charge_rate", rate)
            }
            return L10n.t("battery.diag.charge_generic")
        }
        if s.diagnosisTags.contains(.suspectedMultipointIdle), let rate = s.drainRatePctPerHour {
            return L10n.f("battery.diag.multipoint_idle", rate)
        }
        if s.diagnosisTags.contains(.callSlopeSpike) {
            return L10n.t("battery.diag.call_spike")
        }
        if s.diagnosisTags.contains(.singleEarEarlyOffline) {
            return L10n.t("battery.diag.single_ear_offline")
        }
        if s.diagnosisTags.contains(.highPurity), let rate = s.drainRatePctPerHour {
            let pct = Int((s.dominantProfileRatio * 100.0).rounded())
            return L10n.f("battery.diag.high_purity", pct, rate, 100.0 / rate)
        }
        if !s.isValid {
            return L10n.t("battery.diag.short_session")
        }
        if !s.profileBreakdown.isEmpty {
            let parts = s.profileBreakdown.prefix(3).map { item in
                "\(profileTitle(item.profile)) \(item.minutes)m"
            }
            return L10n.f("battery.diag.breakdown", parts.joined(separator: " · "))
        }
        return L10n.t("battery.diag.generic")
    }
}

// MARK: - 页 1 右栏：有效时间区间四轨同步画布

struct BatterySessionTimelineCanvasView: View {
    let session: FfiBatterySession
    let slice: FfiSessionTimelineSlice?
    let formFactor: FfiFormFactor
    let onToggleExclude: () -> Void

    @State private var splitLR: Bool = false
    @State private var hoverFraction: Double? = nil

    private let plotLeft: CGFloat = 44
    private let plotRight: CGFloat = 34
    private let track1Top: CGFloat = 10

    private var hoveredPoint: FfiBatteryTimelinePoint? {
        guard let frac = hoverFraction, let pts = slice?.points, !pts.isEmpty else { return nil }
        let start = Double(slice?.startMs ?? session.startMs)
        let end = Double(slice?.endMs ?? session.endMs)
        let span = max(end - start, 1)
        let targetTs = start + frac * span
        return pts.min(by: { abs(Double($0.tsMs) - targetTs) < abs(Double($1.tsMs) - targetTs) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 顶部区间标题与操作按钮
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1.5) {
                    HStack(spacing: 6) {
                        Text(BatteryTextHelper.sessionDayLabel(session.startMs))
                            .font(.system(size: 12.5, weight: .bold))
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text("\(BatteryTextHelper.formatClock(session.startMs))–\(BatteryTextHelper.formatClock(session.endMs))")
                            .font(.system(size: 12.5, weight: .bold).monospacedDigit())
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text(BatteryTextHelper.sessionTitle(session))
                            .font(.system(size: 12.5, weight: .bold))
                            .lineLimit(1)
                    }
                    Text(L10n.t("battery.timeline.focus_subtitle"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 6)

                if formFactor == .twsWithCase {
                    Button {
                        splitLR.toggle()
                    } label: {
                        Text(splitLR ? L10n.t("battery.timeline.mode_envelope") : L10n.t("battery.timeline.mode_split_lr"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .foregroundStyle(splitLR ? Color.accentColor : Color.secondary)
                            .background(
                                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                    .fill(splitLR ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                    .strokeBorder(splitLR ? Color.accentColor.opacity(0.32) : Color.primary.opacity(0.12), lineWidth: 0.6)
                            )
                    }
                    .buttonStyle(.plain)
                }

                if session.kind == .discharge && session.isValid {
                    Button(action: onToggleExclude) {
                        Text(session.excluded ? L10n.t("battery.sessions.restore") : L10n.t("battery.sessions.exclude"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .foregroundStyle(session.excluded ? Color.accentColor : Color.secondary)
                            .background(
                                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                    .fill(session.excluded ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                    .strokeBorder(session.excluded ? Color.accentColor.opacity(0.32) : Color.primary.opacity(0.12), lineWidth: 0.6)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            // 26pt 实时游标读数条
            scrubberBar

            // 四轨同步画布
            ZStack {
                if let slice, !slice.points.isEmpty {
                    tracksCanvas(slice: slice)
                } else {
                    Text(L10n.t("battery.timeline.empty_slice"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6)
            )

            // 底部 2 行精简诊断卡
            compactDiagnosisCard
        }
        .padding(EdgeInsets(top: 10, leading: 14, bottom: 12, trailing: 14))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: session.selectionKey) { _ in
            hoverFraction = nil
        }
    }

    private var scrubberBar: some View {
        HStack(spacing: 8) {
            if let pt = hoveredPoint {
                let batText: String = {
                    if formFactor == .overEarSingle {
                        return pt.single.map { "\($0)%" } ?? "-"
                    }
                    let l = pt.left.map { "\($0)%" } ?? "-"
                    let r = pt.right.map { "\($0)%" } ?? "-"
                    return "L \(l) · R \(r)"
                }()
                let audioText: String = {
                    if isChargingPoint(pt) { return L10n.t("battery.track.charging") }
                    if pt.micActive { return L10n.t("battery.track.call") }
                    if pt.audioActive { return L10n.t("battery.track.music") }
                    return L10n.t("battery.track.idle")
                }()
                let ancText: String = {
                    guard let m = pt.ancMode else { return L10n.t("anc.off.title") }
                    return m.displayTitle
                }()
                let wearText = wearDescription(for: pt)

                Text("\(BatteryTextHelper.formatClock(pt.tsMs)) · \(batText)")
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                Spacer(minLength: 4)
                Text(L10n.f("battery.scrubber.detail", audioText, ancText, wearText))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text(L10n.t("battery.scrubber.hint"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(L10n.t("battery.scrubber.ready"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
        )
    }

    private func tracksCanvas(slice: FfiSessionTimelineSlice) -> some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let plotW = max(w - plotLeft - plotRight, 20)
            let axisH: CGFloat = 16
            let track4H: CGFloat = formFactor == .twsWithCase ? 25 : 12
            let ganttBlockH: CGFloat = 14
            let gapBetweenTracks: CGFloat = 6
            let track1H = max(h - track1Top - 12 - ganttBlockH * 2 - track4H - gapBetweenTracks * 2 - axisH, 72)

            let t2Y = track1Top + track1H + 12
            let t3Y = t2Y + ganttBlockH + gapBetweenTracks
            let t4Y = t3Y + ganttBlockH + gapBetweenTracks

            let startMs = Double(slice.startMs)
            let endMs = Double(max(slice.endMs, slice.startMs + 1))
            let spanMs = max(endMs - startMs, 1)

            let xOf: (UInt64) -> CGFloat = { ts in
                plotLeft + CGFloat((Double(ts) - startMs) / spanMs) * plotW
            }
            let yOf: (Double) -> CGFloat = { pct in
                track1Top + track1H * CGFloat(1.0 - max(0, min(100, pct)) / 100.0)
            }

            Canvas { ctx, _ in
                let labelColor = Color.secondary
                let tertiaryColor = Color.secondary.opacity(0.65)
                let gridColor = Color.primary.opacity(0.07)
                let subtleTrackBg = Color.primary.opacity(0.055)

                // 轨 1 网格线与右侧百分比刻度
                for v in [0, 50, 100] {
                    let y = yOf(Double(v))
                    var gridPath = Path()
                    gridPath.move(to: CGPoint(x: plotLeft, y: y))
                    gridPath.addLine(to: CGPoint(x: plotLeft + plotW, y: y))
                    ctx.stroke(gridPath, with: .color(gridColor), lineWidth: 0.7)
                    ctx.draw(
                        Text("\(v)%").font(.system(size: 9).monospacedDigit()).foregroundColor(tertiaryColor),
                        at: CGPoint(x: plotLeft + plotW + 5, y: y),
                        anchor: .leading
                    )
                }
                ctx.draw(
                    Text(L10n.t("battery.track.level")).font(.system(size: 9, weight: .semibold)).foregroundColor(labelColor),
                    at: CGPoint(x: plotLeft - 6, y: track1Top + 8),
                    anchor: .trailing
                )

                // 短断档虚线桥接（gapSpans）
                for gap in slice.gapSpans {
                    let gx1 = xOf(gap.startMs)
                    let gx2 = xOf(gap.endMs)
                    if gx2 > gx1 {
                        let rect = CGRect(x: gx1, y: track1Top, width: gx2 - gx1, height: track1H)
                        ctx.fill(Path(rect), with: .color(subtleTrackBg))
                        var bridge = Path()
                        let midY = track1Top + track1H / 2
                        bridge.move(to: CGPoint(x: gx1, y: midY))
                        bridge.addLine(to: CGPoint(x: gx2, y: midY))
                        ctx.stroke(bridge, with: .color(tertiaryColor), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                        if gx2 - gx1 > 34 {
                            ctx.draw(
                                Text(L10n.f("battery.track.gap_label", Int(gap.durationMins)))
                                    .font(.system(size: 8.5))
                                    .foregroundColor(labelColor),
                                at: CGPoint(x: (gx1 + gx2) / 2, y: midY - 7),
                                anchor: .center
                            )
                        }
                    }
                }

                // 按 segmentId 分段绘制电量曲线（每段各自决定是否画 10% 阶梯线）
                let segments = groupBySegment(slice.points)
                for seg in segments {
                    let stepLine = seg.first?.precision == .coarse10Pct
                    if formFactor == .overEarSingle {
                        let pts = seg.compactMap { p -> CGPoint? in
                            p.single.map { CGPoint(x: xOf(p.tsMs), y: yOf(Double($0))) }
                        }
                        strokeSeries(ctx: &ctx, pts: pts, color: LidPopPalette.batteryGreen, width: 2.3, dashed: false, stepAfter: stepLine)
                    } else {
                        if !splitLR {
                            let both = seg.compactMap { p -> (CGFloat, Double, Double)? in
                                guard let l = p.left, let r = p.right else { return nil }
                                return (xOf(p.tsMs), Double(max(l, r)), Double(min(l, r)))
                            }
                            if both.count >= 2 {
                                var band = Path()
                                band.move(to: CGPoint(x: both[0].0, y: yOf(both[0].1)))
                                for i in 1..<both.count {
                                    if stepLine {
                                        band.addLine(to: CGPoint(x: both[i].0, y: yOf(both[i - 1].1)))
                                    }
                                    band.addLine(to: CGPoint(x: both[i].0, y: yOf(both[i].1)))
                                }
                                for i in (0..<both.count).reversed() {
                                    if stepLine && i < both.count - 1 {
                                        band.addLine(to: CGPoint(x: both[i + 1].0, y: yOf(both[i].2)))
                                    }
                                    band.addLine(to: CGPoint(x: both[i].0, y: yOf(both[i].2)))
                                }
                                band.closeSubpath()
                                ctx.fill(band, with: .color(LidPopPalette.ancIndigo.opacity(0.18)))
                            }
                        }
                        let lPts = seg.compactMap { p -> CGPoint? in
                            p.left.map { CGPoint(x: xOf(p.tsMs), y: yOf(Double($0))) }
                        }
                        let rPts = seg.compactMap { p -> CGPoint? in
                            p.right.map { CGPoint(x: xOf(p.tsMs), y: yOf(Double($0))) }
                        }
                        strokeSeries(ctx: &ctx, pts: lPts, color: Color.accentColor, width: 2.1, dashed: false, stepAfter: stepLine)
                        strokeSeries(
                            ctx: &ctx,
                            pts: rPts,
                            color: LidPopPalette.ancIndigo.opacity(splitLR ? 1.0 : 0.8),
                            width: splitLR ? 1.9 : 1.4,
                            dashed: splitLR,
                            stepAfter: stepLine
                        )
                    }
                }

                // 纯净子区间斜率标注（限幅避免贴边压住坐标轴）
                for note in slice.slopeNotes {
                    let rawX = xOf(note.midMs)
                    let nx: CGFloat = plotW > 64
                        ? min(max(rawX, plotLeft + 32), plotLeft + plotW - 32)
                        : plotLeft + plotW / 2
                    let ny = max(track1Top + 9, yOf(note.anchorPct) - 10)
                    let text: String = note.isCharge
                        ? String(format: "+%.0f%%/10m", note.rateValue)
                        : (note.profile == .callMic
                            ? L10n.f("battery.slope.call", note.rateValue)
                            : String(format: "-%.1f%%/h", note.rateValue))
                    let noteColor: Color = note.isCharge
                        ? LidPopPalette.batteryGreen
                        : (note.profile == .callMic ? LidPopPalette.ancIndigo : Color.accentColor)
                    ctx.draw(
                        Text(text).font(.system(size: 8.5, weight: .semibold).monospacedDigit()).foregroundColor(noteColor),
                        at: CGPoint(x: nx, y: ny),
                        anchor: .center
                    )
                }

                // 轨 2：音频 / 通话甘特轨
                let audioBlocks = buildBlocks(points: slice.points, startMs: slice.startMs, endMs: slice.endMs, gapSpans: slice.gapSpans) { p in
                    if isChargingPoint(p) {
                        return TrackBlockStyle(key: "chg", label: L10n.t("battery.track.charging"), color: LidPopPalette.batteryGreen, muted: false)
                    }
                    if p.micActive {
                        return TrackBlockStyle(key: "call", label: L10n.t("battery.track.call"), color: LidPopPalette.ancIndigo, muted: false)
                    }
                    if p.audioActive {
                        return TrackBlockStyle(key: "music", label: L10n.t("battery.track.music"), color: Color.accentColor, muted: false)
                    }
                    return TrackBlockStyle(key: "idle", label: L10n.t("battery.track.idle"), color: Color.secondary, muted: true)
                }
                drawGanttTrack(ctx: &ctx, y: t2Y, h: ganttBlockH, title: L10n.t("battery.track.audio"), blocks: audioBlocks, plotLeft: plotLeft, plotW: plotW, xOf: xOf, bgColor: subtleTrackBg, labelColor: labelColor)

                // 轨 3：降噪甘特轨
                let ancBlocks = buildBlocks(points: slice.points, startMs: slice.startMs, endMs: slice.endMs, gapSpans: slice.gapSpans) { p in
                    if isChargingPoint(p) {
                        return TrackBlockStyle(key: "sleep", label: L10n.t("battery.track.sleep"), color: Color.secondary, muted: true)
                    }
                    switch p.ancMode {
                    case .noiseCancellation, .custom:
                        return TrackBlockStyle(key: "anc", label: L10n.t("anc.nc.title"), color: LidPopPalette.ancIndigo, muted: false)
                    case .transparency:
                        return TrackBlockStyle(key: "trans", label: L10n.t("anc.transparency.title"), color: LidPopPalette.transparencyCyan, muted: false)
                    case .adaptive:
                        return TrackBlockStyle(key: "adapt", label: L10n.t("anc.adaptive.title"), color: LidPopPalette.adaptiveBlue, muted: false)
                    case .off, .none:
                        return TrackBlockStyle(key: "off", label: L10n.t("anc.off.title"), color: Color.secondary, muted: true)
                    }
                }
                drawGanttTrack(ctx: &ctx, y: t3Y, h: ganttBlockH, title: L10n.t("battery.track.anc"), blocks: ancBlocks, plotLeft: plotLeft, plotW: plotW, xOf: xOf, bgColor: subtleTrackBg, labelColor: labelColor)

                // 轨 4：L/R 佩戴物理轨
                let hasWearData = slice.points.contains(where: { $0.leftInEar != nil || $0.rightInEar != nil })
                if formFactor == .twsWithCase {
                    let leftWearBlocks = buildBlocks(points: slice.points, startMs: slice.startMs, endMs: slice.endMs, gapSpans: slice.gapSpans) { p in
                        if p.chargingLeft {
                            return TrackBlockStyle(key: "chg", label: L10n.t("battery.track.in_case"), color: LidPopPalette.batteryGreen, muted: false)
                        }
                        if p.left == nil {
                            return TrackBlockStyle(key: "off", label: L10n.t("battery.track.offline"), color: LidPopPalette.batteryAmber, muted: false)
                        }
                        if !hasWearData {
                            return TrackBlockStyle(key: "no_sensor", label: L10n.t("battery.track.connected"), color: Color.accentColor, muted: true)
                        }
                        if p.leftInEar == true {
                            return TrackBlockStyle(key: "in", label: L10n.t("battery.track.left_in_ear"), color: Color.accentColor, muted: false)
                        }
                        return TrackBlockStyle(key: "out", label: L10n.t("battery.track.out_of_ear"), color: Color.secondary, muted: true)
                    }
                    let rightWearBlocks = buildBlocks(points: slice.points, startMs: slice.startMs, endMs: slice.endMs, gapSpans: slice.gapSpans) { p in
                        if p.chargingRight {
                            return TrackBlockStyle(key: "chg", label: L10n.t("battery.track.in_case"), color: LidPopPalette.batteryGreen, muted: false)
                        }
                        if p.right == nil {
                            return TrackBlockStyle(key: "off", label: L10n.t("battery.track.offline"), color: LidPopPalette.batteryAmber, muted: false)
                        }
                        if !hasWearData {
                            return TrackBlockStyle(key: "no_sensor", label: L10n.t("battery.track.connected"), color: LidPopPalette.ancIndigo, muted: true)
                        }
                        if p.rightInEar == true {
                            return TrackBlockStyle(key: "in", label: L10n.t("battery.track.right_in_ear"), color: LidPopPalette.ancIndigo, muted: false)
                        }
                        return TrackBlockStyle(key: "out", label: L10n.t("battery.track.out_of_ear"), color: Color.secondary, muted: true)
                    }
                    drawGanttTrack(ctx: &ctx, y: t4Y, h: 11, title: L10n.t("battery.track.wear_left"), blocks: leftWearBlocks, plotLeft: plotLeft, plotW: plotW, xOf: xOf, bgColor: subtleTrackBg, labelColor: labelColor)
                    drawGanttTrack(ctx: &ctx, y: t4Y + 13, h: 11, title: L10n.t("battery.track.wear_right"), blocks: rightWearBlocks, plotLeft: plotLeft, plotW: plotW, xOf: xOf, bgColor: subtleTrackBg, labelColor: labelColor)
                } else {
                    let singleWearBlocks = buildBlocks(points: slice.points, startMs: slice.startMs, endMs: slice.endMs, gapSpans: slice.gapSpans) { p in
                        if p.chargingSingle {
                            return TrackBlockStyle(key: "chg", label: L10n.t("battery.track.charging"), color: LidPopPalette.batteryGreen, muted: false)
                        }
                        return TrackBlockStyle(key: "on", label: L10n.t("battery.track.connected"), color: LidPopPalette.batteryGreen, muted: !hasWearData)
                    }
                    drawGanttTrack(ctx: &ctx, y: t4Y, h: 11, title: L10n.t("battery.track.wear"), blocks: singleWearBlocks, plotLeft: plotLeft, plotW: plotW, xOf: xOf, bgColor: subtleTrackBg, labelColor: labelColor)
                }

                // X 轴有效时间刻度（起 / 中间均匀采样 / 止）
                let tickCount = min(5, max(2, slice.points.count))
                for i in 0..<tickCount {
                    let frac = Double(i) / Double(max(tickCount - 1, 1))
                    let ts = UInt64(startMs + frac * spanMs)
                    let x = plotLeft + CGFloat(frac) * plotW
                    let anchor: UnitPoint = i == 0 ? .leading : (i == tickCount - 1 ? .trailing : .center)
                    ctx.draw(
                        Text(BatteryTextHelper.formatClock(ts)).font(.system(size: 9).monospacedDigit()).foregroundColor(tertiaryColor),
                        at: CGPoint(x: x, y: h - 7),
                        anchor: anchor
                    )
                }

                // 单根跨轨垂直悬停游标
                if let frac = hoverFraction {
                    let cx = plotLeft + CGFloat(frac) * plotW
                    var cursorPath = Path()
                    cursorPath.move(to: CGPoint(x: cx, y: track1Top))
                    cursorPath.addLine(to: CGPoint(x: cx, y: h - axisH))
                    ctx.stroke(cursorPath, with: .color(Color.accentColor), style: StrokeStyle(lineWidth: 1.3, dash: [3, 2]))
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    if loc.x >= plotLeft && loc.x <= plotLeft + plotW {
                        hoverFraction = Double((loc.x - plotLeft) / plotW)
                    } else {
                        hoverFraction = nil
                    }
                case .ended:
                    hoverFraction = nil
                }
            }
        }
    }

    private var compactDiagnosisCard: some View {
        let mins = session.durationMs / 60_000
        let netDrainText: String = {
            if session.kind == .charge {
                if formFactor == .overEarSingle {
                    return session.gainSingle.map { "+\($0)%" } ?? "--"
                }
                let gl = session.gainLeft.map { "+\($0)%" } ?? "-"
                let gr = session.gainRight.map { "+\($0)%" } ?? "-"
                return "L \(gl) / R \(gr)"
            }
            if formFactor == .overEarSingle {
                return session.dropSingle.map { "-\($0)%" } ?? "--"
            }
            let dl = session.dropLeft.map { "-\($0)%" } ?? "-"
            let dr = session.dropRight.map { "-\($0)%" } ?? "-"
            return "L \(dl) / R \(dr)"
        }()
        let rateText: String = {
            if session.kind == .charge {
                return session.chargeRatePctPer10min.map { String(format: "+%.1f%%/10m", $0) } ?? "--"
            }
            return session.drainRatePctPerHour.map { String(format: "%.1f%%/h", $0) } ?? "--"
        }()
        let fullEstText: String = {
            if session.kind == .charge {
                return session.caseChargeCostPctPerFull.map { String(format: "%.0f%%", $0) } ?? "--"
            }
            guard let rate = session.drainRatePctPerHour, rate > 0 else { return "--" }
            return "\(BatteryTextHelper.formatHours(100.0 / rate)) (\(BatteryTextHelper.profileTitle(session.profile)))"
        }()

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                diagMetric(label: L10n.t("battery.diag.label_duration"), value: BatteryTextHelper.formatShortDuration(minutes: mins), highlight: false)
                diagMetric(label: session.kind == .charge ? L10n.t("battery.diag.label_gain") : L10n.t("battery.diag.label_drain"), value: netDrainText, highlight: false)
                diagMetric(label: L10n.t("battery.diag.label_rate"), value: rateText, highlight: false)
                Spacer(minLength: 4)
                diagMetric(label: session.kind == .charge ? L10n.t("battery.diag.label_case_cost") : L10n.t("battery.diag.label_full_est"), value: fullEstText, highlight: true)
            }

            Divider()

            Text(BatteryTextHelper.diagnosisSummary(for: session))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6)
        )
    }

    private func diagMetric(label: String, value: String, highlight: Bool) -> some View {
        HStack(spacing: 3.5) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(highlight ? Color.accentColor : Color.primary)
                .lineLimit(1)
        }
    }

    private func isChargingPoint(_ p: FfiBatteryTimelinePoint) -> Bool {
        formFactor == .overEarSingle ? p.chargingSingle : (p.chargingLeft || p.chargingRight)
    }

    private func wearDescription(for p: FfiBatteryTimelinePoint) -> String {
        if formFactor == .overEarSingle {
            if p.chargingSingle { return L10n.t("battery.track.charging") }
            return L10n.t("battery.track.connected")
        }
        let l: String = p.chargingLeft ? L10n.t("battery.track.in_case") : (p.left == nil ? L10n.t("battery.track.offline") : (p.leftInEar == true ? L10n.t("wear.in_ear") : (p.leftInEar == false ? L10n.t("battery.track.out_of_ear") : L10n.t("battery.track.connected"))))
        let r: String = p.chargingRight ? L10n.t("battery.track.in_case") : (p.right == nil ? L10n.t("battery.track.offline") : (p.rightInEar == true ? L10n.t("wear.in_ear") : (p.rightInEar == false ? L10n.t("battery.track.out_of_ear") : L10n.t("battery.track.connected"))))
        return "L \(l)/R \(r)"
    }

    private func groupBySegment(_ points: [FfiBatteryTimelinePoint]) -> [[FfiBatteryTimelinePoint]] {
        var result: [[FfiBatteryTimelinePoint]] = []
        for p in points {
            if let lastSeg = result.last?.last?.segmentId, lastSeg == p.segmentId {
                result[result.count - 1].append(p)
            } else {
                result.append([p])
            }
        }
        return result
    }

    private func strokeSeries(ctx: inout GraphicsContext, pts: [CGPoint], color: Color, width: CGFloat, dashed: Bool, stepAfter: Bool) {
        if pts.count == 1 {
            let dot = CGRect(x: pts[0].x - 2.5, y: pts[0].y - 2.5, width: 5, height: 5)
            ctx.fill(Path(ellipseIn: dot), with: .color(color))
            return
        }
        guard pts.count >= 2 else { return }
        var path = Path()
        path.move(to: pts[0])
        for i in 1..<pts.count {
            if stepAfter {
                path.addLine(to: CGPoint(x: pts[i].x, y: pts[i - 1].y))
            }
            path.addLine(to: pts[i])
        }
        let style = dashed
            ? StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round, dash: [4, 2.5])
            : StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
        ctx.stroke(path, with: .color(color), style: style)
    }

    private struct TrackBlockStyle {
        let key: String
        let label: String
        let color: Color
        let muted: Bool
    }

    private struct TrackBlock {
        let startMs: UInt64
        let endMs: UInt64
        let style: TrackBlockStyle
    }

    private func buildBlocks(
        points: [FfiBatteryTimelinePoint],
        startMs: UInt64,
        endMs: UInt64,
        gapSpans: [FfiTimelineGapSpan],
        classify: (FfiBatteryTimelinePoint) -> TrackBlockStyle
    ) -> [TrackBlock] {
        guard !points.isEmpty else { return [] }
        let sortedGaps = gapSpans.sorted(by: { $0.startMs < $1.startMs })
        var blocks: [TrackBlock] = []
        for i in 0..<points.count {
            let p = points[i]
            let segStart = i == 0 ? startMs : p.tsMs
            let segEnd = i + 1 < points.count ? points[i + 1].tsMs : endMs
            guard segEnd > segStart else { continue }
            // 若该区间刚好是离线断档，则留空不画色块
            if sortedGaps.contains(where: { $0.startMs == p.tsMs && $0.endMs == segEnd }) {
                continue
            }
            let st = classify(p)
            if let last = blocks.last, last.style.key == st.key && last.endMs == segStart {
                blocks[blocks.count - 1] = TrackBlock(startMs: last.startMs, endMs: segEnd, style: last.style)
            } else {
                blocks.append(TrackBlock(startMs: segStart, endMs: segEnd, style: st))
            }
        }
        return blocks
    }

    private func drawGanttTrack(
        ctx: inout GraphicsContext,
        y: CGFloat,
        h: CGFloat,
        title: String,
        blocks: [TrackBlock],
        plotLeft: CGFloat,
        plotW: CGFloat,
        xOf: (UInt64) -> CGFloat,
        bgColor: Color,
        labelColor: Color
    ) {
        ctx.draw(
            Text(title).font(.system(size: 9, weight: .semibold)).foregroundColor(labelColor),
            at: CGPoint(x: plotLeft - 6, y: y + h / 2),
            anchor: .trailing
        )
        let bgRect = CGRect(x: plotLeft, y: y, width: plotW, height: h)
        ctx.fill(Path(roundedRect: bgRect, cornerRadius: 3.5), with: .color(bgColor))
        for b in blocks {
            let bx1 = xOf(b.startMs)
            let bx2 = xOf(b.endMs)
            let bw = max(3, bx2 - bx1)
            let rect = CGRect(x: bx1, y: y, width: bw, height: h)
            ctx.fill(Path(roundedRect: rect, cornerRadius: 3.5), with: .color(b.style.color.opacity(b.style.muted ? 0.34 : 0.86)))
            if bw > 38 {
                ctx.draw(
                    Text(b.style.label).font(.system(size: 8.5, weight: .semibold)).foregroundColor(.white),
                    at: CGPoint(x: bx1 + bw / 2, y: y + h / 2),
                    anchor: .center
                )
            }
        }
    }
}

// MARK: - 页 2：满电基线与健康（一屏两栏 + 底部通栏，零纵向滚动）

struct BatteryHealthBaselineView: View {
    let report: FfiBatteryReport
    let formFactor: FfiFormFactor

    private var orderedProfileStats: [FfiProfileBatteryStat] {
        report.profileStats.sorted { a, b in
            let ra = rank(a.profile)
            let rb = rank(b.profile)
            if ra != rb { return ra < rb }
            if a.sessionCount != b.sessionCount { return a.sessionCount > b.sessionCount }
            return a.totalDurationMins > b.totalDurationMins
        }
    }

    private func rank(_ p: FfiUsageProfile) -> Int {
        switch p {
        case .connectedIdle: return 2
        case .mixed: return 1
        default: return 0
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            GeometryReader { geo in
                let gap: CGFloat = 12
                let totalW = max(geo.size.width - gap, 0)
                let leftW = floor(totalW * 0.57)
                let rightW = totalW - leftW
                HStack(alignment: .top, spacing: gap) {
                    leftBaselineCard
                        .frame(width: leftW, height: geo.size.height)

                    rightHealthCard
                        .frame(width: rightW, height: geo.size.height)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            bottomSummaryBar
        }
        .padding(EdgeInsets(top: 14, leading: 16, bottom: 14, trailing: 16))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // 左卡：冷启动基准标尺 vs 成熟态 P25–P75 区间条
    private var leftBaselineCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if report.trend.status == .collectingBaseline {
                let t = report.trend
                HStack {
                    Text(L10n.t("battery.health.cold_kicker"))
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(L10n.f("battery.health.cold_progress", Int(t.currentSessions), Int(t.requiredSessions)))
                        .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(LidPopPalette.batteryAmber.opacity(0.15), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .foregroundStyle(LidPopPalette.batteryAmber)
                }

                if let primary = report.primaryStat {
                    Text(L10n.f("battery.health.cold_headline", BatteryTextHelper.profileTitle(primary.profile), primary.estimatedFullHours, primary.medianDrainPctPerHour))
                        .font(.system(size: 13.5, weight: .bold).monospacedDigit())
                } else {
                    Text(L10n.t("battery.health.cold_empty_headline"))
                        .font(.system(size: 13.5, weight: .bold))
                }

                GeometryReader { geo in
                    let ratio = CGFloat(min(max(Double(t.currentSessions) / Double(max(t.requiredSessions, 1)), 0.0), 1.0))
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity(0.08))
                        Capsule()
                            .fill(Color.accentColor)
                            .frame(width: max(ratio > 0 ? 10 : 0, geo.size.width * ratio))
                    }
                }
                .frame(height: 10)

                Text(L10n.f("battery.health.cold_note", max(0, Int(t.requiredSessions) - Int(t.currentSessions))))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineSpacing(3)

                Spacer(minLength: 0)
            } else {
                HStack {
                    Text(L10n.t("battery.health.range_kicker"))
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(L10n.t("battery.health.range_legend"))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }

                let stats = orderedProfileStats
                let maxRate = max((stats.map { max($0.p75DrainPctPerHour, $0.medianDrainPctPerHour) }.max() ?? 10.0) * 1.12, 12.0)

                if let primary = report.primaryStat {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(BatteryTextHelper.formatHours(primary.estimatedFullHours))
                            .font(.system(size: 24, weight: .bold).monospacedDigit())
                        VStack(alignment: .leading, spacing: 1) {
                            Text(L10n.f("battery.health.primary_headline", BatteryTextHelper.profileTitle(primary.profile)))
                                .font(.system(size: 11.5, weight: .semibold))
                            Text(L10n.f("battery.health.primary_sub", primary.medianDrainPctPerHour, Int(primary.sessionCount), BatteryTextHelper.formatShortDuration(minutes: primary.totalDurationMins)))
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }

                if stats.isEmpty {
                    Text(L10n.t("battery.health.range_empty"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 12)
                } else {
                    VStack(spacing: 11) {
                        ForEach(stats.prefix(5), id: \.profile) { stat in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(BatteryTextHelper.profileTitle(stat.profile))
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(L10n.f("battery.health.row_meta", Int(stat.sessionCount), BatteryTextHelper.formatShortDuration(minutes: stat.totalDurationMins)))
                                        .font(.system(size: 9.5).monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                }
                                .frame(width: 88, alignment: .leading)

                                GeometryReader { geo in
                                    let w = geo.size.width
                                    let p25 = stat.p25DrainPctPerHour > 0 ? stat.p25DrainPctPerHour : stat.medianDrainPctPerHour
                                    let p75 = stat.p75DrainPctPerHour > 0 ? stat.p75DrainPctPerHour : stat.medianDrainPctPerHour
                                    let startX = w * CGFloat(min(max(p25 / maxRate, 0), 1))
                                    let endX = w * CGFloat(min(max(p75 / maxRate, 0), 1))
                                    let medX = w * CGFloat(min(max(stat.medianDrainPctPerHour / maxRate, 0), 1))
                                    let spanW = max(6, endX - startX)
                                    let barColor = profileColor(stat.profile)

                                    ZStack(alignment: .leading) {
                                        Capsule()
                                            .fill(Color.primary.opacity(0.07))
                                            .frame(height: 9)
                                        Capsule()
                                            .fill(barColor.opacity(0.85))
                                            .frame(width: spanW, height: 7)
                                            .offset(x: min(startX, max(0, w - spanW)))
                                        RoundedRectangle(cornerRadius: 1)
                                            .fill(Color.primary)
                                            .frame(width: 2.5, height: 13)
                                            .offset(x: max(0, min(medX - 1.25, w - 2.5)))
                                    }
                                    .frame(maxHeight: .infinity)
                                }
                                .frame(height: 14)

                                VStack(alignment: .trailing, spacing: 1) {
                                    Text(String(format: "%.1f%%/h", stat.medianDrainPctPerHour))
                                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                        .lineLimit(1)
                                    Text(L10n.f("battery.health.row_full", stat.estimatedFullHours))
                                        .font(.system(size: 9.5).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .frame(width: 72, alignment: .trailing)
                            }
                        }
                    }
                    .padding(.top, 2)
                }

                Spacer(minLength: 0)

                Text(L10n.t("battery.health.range_note"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6)
        )
    }

    // 右卡：TWS 双耳平衡天平 / 头戴式快充与待机效率
    private var rightHealthCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if formFactor == .twsWithCase {
                let bal = report.balance
                let observing = bal == nil || (bal?.insufficientSamples == true)
                let chipColor: Color = observing
                    ? LidPopPalette.batteryAmber
                    : (bal?.severity == .balanced ? LidPopPalette.batteryGreen : (bal?.severity == .mild ? LidPopPalette.batteryAmber : LidPopPalette.batteryRed))
                let chipTitle: String = {
                    guard let b = bal, !b.insufficientSamples else {
                        return L10n.t("battery.balance.observing")
                    }
                    return BatteryTextHelper.balanceTitle(b.severity)
                }()

                HStack {
                    Text(L10n.t("battery.health.balance_kicker"))
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(chipTitle)
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(chipColor.opacity(0.15), in: Capsule())
                        .foregroundStyle(chipColor)
                }

                Text(balanceHeadline(bal))
                    .font(.system(size: 13.5, weight: .bold))
                    .lineSpacing(2)

                if let b = bal {
                    HStack(spacing: 8) {
                        earRateStatBox(title: L10n.t("battery.pod.left"), rate: b.leftDrainPctPerHour, tint: .accentColor)
                        earRateStatBox(title: L10n.t("battery.pod.right"), rate: b.rightDrainPctPerHour, tint: LidPopPalette.ancIndigo)
                    }
                }

                // 双耳天平可视化
                VStack(spacing: 6) {
                    GeometryReader { geo in
                        let w = geo.size.width
                        let posFrac: CGFloat = {
                            guard let b = bal else { return 0.5 }
                            let maxR = max(b.leftDrainPctPerHour, b.rightDrainPctPerHour, 0.1)
                            // 左耳耗电慢（右耳快）游标偏右；右耳耗电慢（左耳快）游标偏左
                            let signedDiff = (b.rightDrainPctPerHour - b.leftDrainPctPerHour) / maxR
                            return CGFloat(min(max(0.5 + signedDiff * 0.45, 0.08), 0.92))
                        }()

                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(
                                    LinearGradient(
                                        colors: [
                                            Color.accentColor.opacity(0.24),
                                            Color.primary.opacity(0.08),
                                            Color.primary.opacity(0.08),
                                            LidPopPalette.ancIndigo.opacity(0.24),
                                        ],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    )
                                )
                                .frame(height: 8)
                            Rectangle()
                                .fill(Color.secondary.opacity(0.6))
                                .frame(width: 1.5, height: 14)
                                .offset(x: w / 2 - 0.75)
                            Circle()
                                .fill(chipColor)
                                .frame(width: 14, height: 14)
                                .overlay(Circle().stroke(Color(nsColor: .controlBackgroundColor), lineWidth: 2.5))
                                .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
                                .offset(x: w * posFrac - 7)
                        }
                        .frame(maxHeight: .infinity)
                    }
                    .frame(height: 16)

                    HStack {
                        Text(L10n.t("battery.health.scale_left"))
                        Spacer()
                        Text(L10n.t("battery.health.scale_center"))
                        Spacer()
                        Text(L10n.t("battery.health.scale_right"))
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 4)

                Text(balanceNote(bal))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineSpacing(3)

                Spacer(minLength: 0)
            } else {
                Text(L10n.t("battery.health.overear_kicker"))
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.secondary)

                if let chargeRate = report.medianChargeRatePctPer10min,
                   let primary = report.primaryStat,
                   primary.medianDrainPctPerHour > 0 {
                    let extraHours = chargeRate / primary.medianDrainPctPerHour
                    Text(L10n.f("battery.health.overear_charge_headline", extraHours))
                        .font(.system(size: 13.5, weight: .bold).monospacedDigit())
                        .lineSpacing(2)
                } else if let chargeRate = report.medianChargeRatePctPer10min {
                    Text(L10n.f("battery.health.overear_charge_rate_only", chargeRate))
                        .font(.system(size: 13.5, weight: .bold).monospacedDigit())
                } else {
                    Text(L10n.t("battery.health.overear_no_charge"))
                        .font(.system(size: 13.5, weight: .bold))
                }

                if let idle = report.profileStats.first(where: { $0.profile == .connectedIdle }) {
                    Text(L10n.f("battery.health.overear_idle_note", idle.medianDrainPctPerHour))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineSpacing(3)
                } else {
                    Text(L10n.t("battery.health.overear_note"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineSpacing(3)
                }

                Spacer(minLength: 0)
            }
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6)
        )
    }

    private var bottomSummaryBar: some View {
        let t = report.trend
        let leftText: String = {
            switch t.status {
            case .comparing:
                if let ret = t.retentionPct, let br = t.baselineDrainPctPerHour, let rr = t.recentDrainPctPerHour {
                    return L10n.f("battery.health.foot_comparing", ret, br, rr)
                }
                return L10n.t("battery.health.foot_ready")
            case .baselineReady:
                if let baseH = t.baselineEstimatedHours {
                    return L10n.f("battery.health.foot_ready_hours", baseH, Int(t.currentSessions))
                }
                return L10n.t("battery.health.foot_ready")
            case .collectingBaseline:
                return L10n.f("battery.health.foot_collecting", Int(t.currentSpanDays), max(0, Int(t.requiredSessions) - Int(t.currentSessions)))
            }
        }()

        return HStack(spacing: 10) {
            Text(leftText)
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(L10n.f("battery.health.foot_storage", BatteryTextHelper.formatByteCount(report.storageBytes), Int(report.sampleCount)))
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6)
        )
    }

    private func profileColor(_ p: FfiUsageProfile) -> Color {
        switch p {
        case .callMic: return LidPopPalette.ancIndigo
        case .audioAnc: return Color.accentColor
        case .audioTransparency: return LidPopPalette.transparencyCyan
        case .audioAdaptive: return LidPopPalette.adaptiveBlue
        case .audioOff: return LidPopPalette.batteryGreen
        case .connectedIdle, .mixed: return Color.secondary
        }
    }

    private func earRateStatBox(title: String, rate: Double, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Circle()
                    .fill(tint)
                    .frame(width: 6, height: 6)
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            Text(String(format: "%.1f %%/h", rate))
                .font(.system(size: 14, weight: .bold).monospacedDigit())
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
    }

    private func balanceHeadline(_ bal: FfiEarBalanceReport?) -> String {
        guard let b = bal else {
            return L10n.t("battery.health.balance_empty_headline")
        }
        if b.insufficientSamples {
            let side = b.fasterSide == .left ? L10n.t("battery.part.left") : L10n.t("battery.part.right")
            return b.fasterSide == .balanced
                ? L10n.f("battery.health.balance_observing_even", Int(b.sampleSessions))
                : L10n.f("battery.health.balance_observing_side", side, Int(b.sampleSessions))
        }
        if b.severity == .balanced {
            return L10n.f("battery.health.balance_ok_headline", b.imbalancePct)
        }
        let side = b.fasterSide == .left ? L10n.t("battery.part.left") : L10n.t("battery.part.right")
        return L10n.f("battery.health.balance_skew_headline", side, b.imbalancePct)
    }

    private func balanceNote(_ bal: FfiEarBalanceReport?) -> String {
        guard let b = bal else {
            return L10n.t("battery.health.balance_empty_note")
        }
        if b.insufficientSamples {
            return L10n.f("battery.health.balance_observing_note", b.leftDrainPctPerHour, b.rightDrainPctPerHour, Int(b.sampleSessions))
        }
        return L10n.f("battery.health.balance_mature_note", Int(b.sampleSessions), b.leftDrainPctPerHour, b.rightDrainPctPerHour)
    }
}
