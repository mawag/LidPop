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

    private var chartData: [ChartPoint] {
        var rows: [ChartPoint] = []
        let leftLabel = L10n.t("battery.part.left")
        let rightLabel = L10n.t("battery.part.right")
        let caseLabel = L10n.t("battery.part.case")
        let singleLabel = L10n.t("battery.part.single")

        for (idx, p) in report.timeline.enumerated() {
            let date = Date(timeIntervalSince1970: Double(p.tsMs) / 1000.0)
            if formFactor == .overEarSingle {
                if let s = p.single {
                    rows.append(ChartPoint(id: "s-\(idx)", date: date, percent: Int(s), seriesKey: "s-\(p.segmentId)", partLabel: singleLabel))
                }
            } else {
                if let l = p.left {
                    rows.append(ChartPoint(id: "l-\(idx)", date: date, percent: Int(l), seriesKey: "l-\(p.segmentId)", partLabel: leftLabel))
                }
                if let r = p.right {
                    rows.append(ChartPoint(id: "r-\(idx)", date: date, percent: Int(r), seriesKey: "r-\(p.segmentId)", partLabel: rightLabel))
                }
                if let c = p.caseBox {
                    rows.append(ChartPoint(id: "c-\(idx)", date: date, percent: Int(c), seriesKey: "c-\(p.segmentId)", partLabel: caseLabel))
                }
            }
        }
        return rows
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

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 12) {
                // 分工况实测续航
                VStack(alignment: .leading, spacing: 10) {
                    Text(L10n.t("battery.chart.profiles.title"))
                        .font(.system(size: 12.5, weight: .semibold))
                    if report.profileStats.isEmpty {
                        Text(L10n.t("battery.chart.profiles.empty"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 18)
                    } else {
                        Chart(report.profileStats, id: \.profile) { stat in
                            BarMark(
                                x: .value(L10n.t("battery.chart.axis.hours"), stat.estimatedFullHours),
                                y: .value(L10n.t("battery.chart.axis.profile"), BatteryTextHelper.profileTitle(stat.profile))
                            )
                            .foregroundStyle(Color.accentColor.gradient)
                            .cornerRadius(4)
                            .annotation(position: .trailing) {
                                Text(L10n.f("battery.profile.bar_label", stat.estimatedFullHours, stat.medianDrainPctPerHour, Int(stat.sessionCount)))
                                    .font(.system(size: 10.5).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(height: max(110, CGFloat(report.profileStats.count) * 42))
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
                    } else {
                        Chart {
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
                            }
                            if let baseHours = report.trend.baselineEstimatedHours {
                                RuleMark(y: .value(L10n.t("battery.chart.axis.baseline"), baseHours))
                                    .foregroundStyle(Color.secondary.opacity(0.75))
                                    .lineStyle(StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
                            }
                        }
                        .frame(height: 150)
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
