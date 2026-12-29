import Charts
import LidPopFFI
import SwiftUI

/// 工况名称本地化助手（全部使用字面量 L10n.t 以满足 check-i18n.py 静态扫描）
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

    static func balanceColor(_ severity: FfiEarBalanceSeverity) -> Color {
        switch severity {
        case .balanced: return LidPopPalette.batteryGreen
        case .mild: return LidPopPalette.batteryAmber
        case .noticeable: return LidPopPalette.batteryRed
        }
    }

    static func confidenceTitle(_ confidence: FfiTrendConfidence) -> String {
        switch confidence {
        case .low: return L10n.t("battery.confidence.low")
        case .medium: return L10n.t("battery.confidence.medium")
        case .high: return L10n.t("battery.confidence.high")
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

    static func formatDuration(minutes: UInt64) -> String {
        let hours = minutes / 60
        let mins = minutes % 60
        if hours > 0 {
            return L10n.f("battery.duration.hm", Int(hours), Int(mins))
        }
        return L10n.f("battery.duration.m", Int(mins))
    }

    static func formatHours(_ hours: Double) -> String {
        String(format: "%.1fh", hours)
    }

    static func formatDate(_ tsMs: UInt64, dateStyle: DateFormatter.Style = .short, timeStyle: DateFormatter.Style = .short) -> String {
        let fmt = DateFormatter()
        fmt.dateStyle = dateStyle
        fmt.timeStyle = timeStyle
        return fmt.string(from: Date(timeIntervalSince1970: Double(tsMs) / 1000.0))
    }

    static func formatByteCount(_ bytes: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
    }
}

/// 电量时间线图（基于 macOS 13+ 原生 Swift Charts，按 segmentId 自动断线避免跨休眠拉斜线）
struct BatteryTimelineChartView: View {
    let report: FfiBatteryReport
    let formFactor: FfiFormFactor

    private struct ChartPoint: Identifiable {
        let id: String
        let date: Date
        let percent: Int
        let seriesKey: String
        let partLabel: String
    }

    private static let maxChannelGapMs: UInt64 = 12 * 60_000

    private struct ChannelTracker {
        var subSegment: UInt32 = 0
        var lastSegmentId: UInt32? = nil
        var lastTsMs: UInt64? = nil
        var sawMissing: Bool = false

        mutating func nextSeriesKey(prefix: String, segmentId: UInt32, tsMs: UInt64) -> String {
            if let prevSeg = lastSegmentId, let prevTs = lastTsMs {
                if prevSeg != segmentId || sawMissing || tsMs > prevTs + BatteryTimelineChartView.maxChannelGapMs {
                    subSegment += 1
                }
            }
            lastSegmentId = segmentId
            lastTsMs = tsMs
            sawMissing = false
            return "\(prefix)-\(segmentId)-\(subSegment)"
        }

        mutating func markMissing() {
            if lastTsMs != nil {
                sawMissing = true
            }
        }
    }

    private var chartData: [ChartPoint] {
        var rows: [ChartPoint] = []
        let leftLabel = L10n.t("battery.part.left")
        let rightLabel = L10n.t("battery.part.right")
        let caseLabel = L10n.t("battery.part.case")
        let singleLabel = L10n.t("battery.part.single")

        var singleTracker = ChannelTracker()
        var leftTracker = ChannelTracker()
        var rightTracker = ChannelTracker()
        var caseTracker = ChannelTracker()

        for (idx, p) in report.timeline.enumerated() {
            let date = Date(timeIntervalSince1970: Double(p.tsMs) / 1000.0)
            if formFactor == .overEarSingle {
                if let s = p.single {
                    let key = singleTracker.nextSeriesKey(prefix: "s", segmentId: p.segmentId, tsMs: p.tsMs)
                    rows.append(ChartPoint(id: "s-\(idx)", date: date, percent: Int(s), seriesKey: key, partLabel: singleLabel))
                } else {
                    singleTracker.markMissing()
                }
            } else {
                if let l = p.left {
                    let key = leftTracker.nextSeriesKey(prefix: "l", segmentId: p.segmentId, tsMs: p.tsMs)
                    rows.append(ChartPoint(id: "l-\(idx)", date: date, percent: Int(l), seriesKey: key, partLabel: leftLabel))
                } else {
                    leftTracker.markMissing()
                }
                if let r = p.right {
                    let key = rightTracker.nextSeriesKey(prefix: "r", segmentId: p.segmentId, tsMs: p.tsMs)
                    rows.append(ChartPoint(id: "r-\(idx)", date: date, percent: Int(r), seriesKey: key, partLabel: rightLabel))
                } else {
                    rightTracker.markMissing()
                }
                if let c = p.caseBox {
                    let key = caseTracker.nextSeriesKey(prefix: "c", segmentId: p.segmentId, tsMs: p.tsMs)
                    rows.append(ChartPoint(id: "c-\(idx)", date: date, percent: Int(c), seriesKey: key, partLabel: caseLabel))
                } else {
                    caseTracker.markMissing()
                }
            }
        }
        return rows
    }

    private var timelineAxisDateFormat: String {
        guard let first = chartData.first?.date, let last = chartData.last?.date else {
            return "M/d"
        }
        return last.timeIntervalSince(first) <= 36 * 3600 ? "HH:mm" : "M/d"
    }

    private func formatAxisDate(_ date: Date, format: String) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = format
        return fmt.string(from: date)
    }

    var body: some View {
        let leftLabel = L10n.t("battery.part.left")
        let rightLabel = L10n.t("battery.part.right")
        let caseLabel = L10n.t("battery.part.case")
        let singleLabel = L10n.t("battery.part.single")

        VStack(alignment: .leading, spacing: 10) {
            if chartData.isEmpty {
                emptyChartPlaceholder(
                    title: L10n.t("battery.chart.timeline.empty_title"),
                    subtitle: L10n.t("battery.chart.timeline.empty_subtitle")
                )
            } else {
                Chart(chartData) { item in
                    LineMark(
                        x: .value(L10n.t("battery.chart.axis.time"), item.date),
                        y: .value(L10n.t("battery.chart.axis.level"), item.percent),
                        series: .value("Series", item.seriesKey)
                    )
                    .foregroundStyle(by: .value(L10n.t("battery.chart.axis.part"), item.partLabel))
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
                .chartYScale(domain: 0...100)
                .chartForegroundStyleScale(
                    formFactor == .overEarSingle
                        ? [singleLabel: LidPopPalette.batteryGreen]
                        : [
                            leftLabel: Color.accentColor,
                            rightLabel: LidPopPalette.ancIndigo,
                            caseLabel: LidPopPalette.batteryAmber,
                        ]
                )
                .chartXAxis {
                    let axisFormat = timelineAxisDateFormat
                    AxisMarks(values: .automatic(desiredCount: 5)) { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let date = value.as(Date.self) {
                                Text(formatAxisDate(date, format: axisFormat))
                                    .font(.system(size: 10).monospacedDigit())
                            }
                        }
                    }
                }
                .chartYAxis {
                    AxisMarks(values: [0, 25, 50, 75, 100]) { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let v = value.as(Int.self) {
                                Text("\(v)%")
                                    .font(.system(size: 10).monospacedDigit())
                            }
                        }
                    }
                }
                .padding(.trailing, 12)
                .frame(minHeight: 240, maxHeight: .infinity)
            }
        }
        .padding(14)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
    }
}

/// 工况实测续航对比柱状图 + 周维度续航趋势折线图
struct BatteryProfileAndTrendView: View {
    let report: FfiBatteryReport

    /// 活跃听音与通话工况置前，混合工况居中，连接待机排在末尾避免被误读为听音续航
    private var orderedProfileStats: [FfiProfileBatteryStat] {
        report.profileStats.sorted { a, b in
            let ra = profileDisplayRank(a.profile)
            let rb = profileDisplayRank(b.profile)
            if ra != rb { return ra < rb }
            if a.sessionCount != b.sessionCount { return a.sessionCount > b.sessionCount }
            return a.totalDurationMins > b.totalDurationMins
        }
    }

    private func profileDisplayRank(_ profile: FfiUsageProfile) -> Int {
        switch profile {
        case .connectedIdle: return 2
        case .mixed: return 1
        default: return 0
        }
    }

    private var weeklyDates: [Date] {
        report.weeklyTrend.map { Date(timeIntervalSince1970: Double($0.weekStartMs) / 1000.0) }
    }

    /// 给首尾周点留出半天左右留白，避免圆点贴在左右坐标轴线上
    private var weeklyXDomain: ClosedRange<Date>? {
        guard let first = weeklyDates.first, let last = weeklyDates.last, first < last else {
            return nil
        }
        let span = last.timeIntervalSince(first)
        let pad = max(12 * 3600, span * 0.08)
        return first.addingTimeInterval(-pad)...last.addingTimeInterval(pad)
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 12) {
                // 分工况实测续航
                VStack(alignment: .leading, spacing: 10) {
                    Text(L10n.t("battery.chart.profiles.title"))
                        .font(.system(size: 12.5, weight: .semibold))
                    if orderedProfileStats.isEmpty {
                        Text(L10n.t("battery.chart.profiles.empty"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 18)
                    } else {
                        Chart(orderedProfileStats, id: \.profile) { stat in
                            BarMark(
                                x: .value(L10n.t("battery.chart.axis.hours"), stat.estimatedFullHours),
                                y: .value(L10n.t("battery.chart.axis.profile"), BatteryTextHelper.profileTitle(stat.profile))
                            )
                            .foregroundStyle(
                                stat.profile == .connectedIdle
                                    ? Color.secondary.opacity(0.45).gradient
                                    : Color.accentColor.gradient
                            )
                            .cornerRadius(4)
                            .annotation(position: .trailing) {
                                Text(L10n.f("battery.profile.bar_label", stat.estimatedFullHours, stat.medianDrainPctPerHour, Int(stat.sessionCount)))
                                    .font(.system(size: 10.5).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(height: max(110, CGFloat(orderedProfileStats.count) * 42))
                    }
                }
                .padding(14)
                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
                )

                // 周趋势折线（叠个人基线虚线）
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(L10n.t("battery.chart.weekly.title"))
                            .font(.system(size: 12.5, weight: .semibold))
                        Spacer()
                        if let baseHours = report.trend.baselineEstimatedHours {
                            Text(L10n.f("battery.chart.weekly.baseline_tag", baseHours))
                                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                    }

                    if report.weeklyTrend.isEmpty {
                        Text(L10n.t("battery.chart.weekly.empty"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 18)
                    } else if report.weeklyTrend.count == 1, let single = report.weeklyTrend.first {
                        HStack(spacing: 12) {
                            Image(systemName: "chart.line.uptrend.xyaxis")
                                .font(.system(size: 18))
                                .foregroundStyle(LidPopPalette.ancIndigo)
                                .frame(width: 34, height: 34)
                                .background(LidPopPalette.ancIndigo.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(
                                    L10n.f(
                                        "battery.chart.weekly.single_week_val",
                                        BatteryTextHelper.formatHours(single.estimatedFullHours),
                                        Int(single.sessionCount)
                                    )
                                )
                                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                                Text(L10n.t("battery.chart.weekly.single_week_hint"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 12)
                    } else {
                        let dates = weeklyDates
                        let showPointLabels = report.weeklyTrend.count <= 6
                        let chart = Chart {
                            ForEach(report.weeklyTrend, id: \.weekStartMs) { pt in
                                let d = Date(timeIntervalSince1970: Double(pt.weekStartMs) / 1000.0)
                                LineMark(
                                    x: .value(L10n.t("battery.chart.axis.week"), d),
                                    y: .value(L10n.t("battery.chart.axis.hours"), pt.estimatedFullHours)
                                )
                                .foregroundStyle(LidPopPalette.ancIndigo)
                                .lineStyle(StrokeStyle(lineWidth: 2))

                                PointMark(
                                    x: .value(L10n.t("battery.chart.axis.week"), d),
                                    y: .value(L10n.t("battery.chart.axis.hours"), pt.estimatedFullHours)
                                )
                                .foregroundStyle(LidPopPalette.ancIndigo)
                                .annotation(position: .top, spacing: 4) {
                                    if showPointLabels {
                                        Text(BatteryTextHelper.formatHours(pt.estimatedFullHours))
                                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            if let baseHours = report.trend.baselineEstimatedHours {
                                RuleMark(y: .value(L10n.t("battery.chart.axis.baseline"), baseHours))
                                    .foregroundStyle(Color.secondary.opacity(0.75))
                                    .lineStyle(StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
                            }
                        }
                        .chartXAxis {
                            if dates.count <= 8 {
                                AxisMarks(values: dates) { value in
                                    AxisGridLine()
                                    AxisValueLabel {
                                        if let date = value.as(Date.self) {
                                            Text(formatWeekLabel(date))
                                                .font(.system(size: 10).monospacedDigit())
                                        }
                                    }
                                }
                            } else {
                                AxisMarks(values: .automatic(desiredCount: 6)) { value in
                                    AxisGridLine()
                                    AxisValueLabel {
                                        if let date = value.as(Date.self) {
                                            Text(formatWeekLabel(date))
                                                .font(.system(size: 10).monospacedDigit())
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.trailing, 12)
                        .frame(height: 150)

                        if let domain = weeklyXDomain {
                            chart.chartXScale(domain: domain)
                        } else {
                            chart
                        }
                    }
                }
                .padding(14)
                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
                )
            }
            .padding(.bottom, 4)
        }
    }

    private func formatWeekLabel(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "M/d"
        return fmt.string(from: date)
    }
}

private func emptyChartPlaceholder(title: String, subtitle: String) -> some View {
    VStack(spacing: 6) {
        Image(systemName: "chart.xyaxis.line")
            .font(.system(size: 24))
            .foregroundStyle(.tertiary)
        Text(title)
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(.secondary)
        Text(subtitle)
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)
    }
    .frame(maxWidth: .infinity, minHeight: 220)
}
