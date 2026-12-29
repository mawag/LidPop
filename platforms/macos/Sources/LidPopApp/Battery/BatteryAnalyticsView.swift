import AppKit
import LidPopFFI
import SwiftUI
import UniformTypeIdentifiers

/// 独立的耳机电池分析主视图：概览卡片 + 三页签图表/记录 + 本地数据与隐私控制
struct BatteryAnalyticsView: View {
    private enum DetailTab: Equatable {
        case timeline
        case trend
        case sessions
    }

    @ObservedObject var state: AppState

    @State private var selectedRange: FfiBatteryTimeRange = .days30
    @State private var activeTab: DetailTab = .timeline
    @State private var report: FfiBatteryReport? = nil
    @State private var showResetConfirm: Bool = false
    @State private var showClearConfirm: Bool = false
    @State private var bannerMessage: String? = nil

    private var deviceOptions: [(mac: String, name: String, formFactor: FfiFormFactor)] {
        var seen = Set<String>()
        var list: [(mac: String, name: String, formFactor: FfiFormFactor)] = []
        for summary in state.batterySummaries.values.sorted(by: { $0.lastSeenMs > $1.lastSeenMs }) {
            let norm = AppState.normMac(summary.mac)
            if seen.insert(norm).inserted {
                list.append((norm, summary.name, summary.formFactor))
            }
        }
        for paired in state.sortedPairedDevices {
            let norm = AppState.normMac(paired.address)
            if seen.insert(norm).inserted {
                let adv = state.matchedNearby(for: paired)
                let bat = state.displayBattery(for: paired, adv: adv)
                let ff: FfiFormFactor = state.isOverEar(for: paired, adv: adv, battery: bat) ? .overEarSingle : .twsWithCase
                list.append((norm, state.displayPairedName(paired), ff))
            }
        }
        return list
    }

    private var currentMac: String? {
        if let sel = state.selectedBatteryMac, deviceOptions.contains(where: { $0.mac == sel }) {
            return sel
        }
        return deviceOptions.first?.mac
    }

    private var currentFormFactor: FfiFormFactor {
        if let meta = report?.meta {
            return meta.formFactor
        }
        if let mac = currentMac, let opt = deviceOptions.first(where: { $0.mac == mac }) {
            return opt.formFactor
        }
        return .twsWithCase
    }

    var body: some View {
        let _ = state.appLanguage
        VStack(alignment: .leading, spacing: 14) {
            topToolbar

            if let report, let mac = currentMac {
                summaryCardsRow(report: report)

                Picker("", selection: $activeTab) {
                    Text(L10n.t("battery.tab.timeline")).tag(DetailTab.timeline)
                    Text(L10n.t("battery.tab.trend")).tag(DetailTab.trend)
                    Text(L10n.t("battery.tab.sessions")).tag(DetailTab.sessions)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 360)

                Group {
                    switch activeTab {
                    case .timeline:
                        BatteryTimelineChartView(report: report, formFactor: currentFormFactor)
                    case .trend:
                        BatteryProfileAndTrendView(report: report)
                    case .sessions:
                        BatterySessionsListView(
                            sessions: report.sessions,
                            formFactor: currentFormFactor
                        ) { startMs, excluded in
                            state.setBatterySessionExcluded(mac: mac, startMs: startMs, excluded: excluded)
                            reloadReport()
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                emptyDevicesView
            }

            Divider()
            bottomControlBar
        }
        .padding(18)
        .onAppear {
            state.refreshBatterySummaries()
            ensureSelection()
            reloadReport()
        }
        .onChange(of: state.selectedBatteryMac) { _ in
            reloadReport()
        }
        .onChange(of: selectedRange) { _ in
            reloadReport()
        }
        .onChange(of: state.batterySummaries.count) { _ in
            ensureSelection()
            reloadReport()
        }
        .alert(L10n.t("battery.confirm.reset_title"), isPresented: $showResetConfirm) {
            Button(L10n.t("common.cancel"), role: .cancel) {}
            Button(L10n.t("battery.action.reset_baseline"), role: .destructive) {
                if let mac = currentMac {
                    state.resetBatteryBaseline(mac: mac)
                    bannerMessage = L10n.t("battery.status.baseline_reset")
                    reloadReport()
                }
            }
        } message: {
            Text(L10n.t("battery.confirm.reset_message"))
        }
        .alert(L10n.t("battery.confirm.clear_title"), isPresented: $showClearConfirm) {
            Button(L10n.t("common.cancel"), role: .cancel) {}
            Button(L10n.t("battery.action.clear_data"), role: .destructive) {
                if let mac = currentMac {
                    state.clearBatteryData(mac: mac)
                    bannerMessage = L10n.t("battery.status.cleared")
                    reloadReport()
                }
            }
        } message: {
            Text(L10n.t("battery.confirm.clear_message"))
        }
    }

    // MARK: - 顶栏

    private var topToolbar: some View {
        HStack(spacing: 10) {
            if !deviceOptions.isEmpty {
                Picker(
                    "",
                    selection: Binding(
                        get: { currentMac ?? "" },
                        set: { state.selectedBatteryMac = $0 }
                    )
                ) {
                    ForEach(deviceOptions, id: \.mac) { opt in
                        Text(opt.name).tag(opt.mac)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 240)
            } else {
                Text(L10n.t("battery.window.title"))
                    .font(.system(size: 14, weight: .semibold))
            }

            Spacer()

            Picker("", selection: $selectedRange) {
                Text(BatteryTextHelper.rangeTitle(.days7)).tag(FfiBatteryTimeRange.days7)
                Text(BatteryTextHelper.rangeTitle(.days30)).tag(FfiBatteryTimeRange.days30)
                Text(BatteryTextHelper.rangeTitle(.days90)).tag(FfiBatteryTimeRange.days90)
                Text(BatteryTextHelper.rangeTitle(.all)).tag(FfiBatteryTimeRange.all)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 240)

            Button {
                state.refreshBatterySummaries()
                reloadReport()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help(L10n.t("common.refresh"))
        }
    }

    // MARK: - 概览卡片

    private func summaryCardsRow(report: FfiBatteryReport) -> some View {
        HStack(spacing: 10) {
            // 卡 1：实测满电续航
            metricCard(title: L10n.t("battery.card.runtime.title")) {
                if let primary = report.primaryStat {
                    Text(BatteryTextHelper.formatHours(primary.estimatedFullHours))
                        .font(.system(size: 22, weight: .bold).monospacedDigit())
                    Text(L10n.f("battery.card.runtime.subtitle", BatteryTextHelper.profileTitle(primary.profile), Int(primary.sessionCount)))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text("--")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(.secondary)
                    Text(L10n.t("battery.card.runtime.collecting"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            // 卡 2：个人基线趋势
            metricCard(title: L10n.t("battery.card.trend.title")) {
                let t = report.trend
                switch t.status {
                case .collectingBaseline:
                    Text(L10n.f("battery.card.trend.progress", Int(t.currentSessions), Int(t.requiredSessions)))
                        .font(.system(size: 18, weight: .bold).monospacedDigit())
                    ProgressView(
                        value: Double(min(t.currentSessions, t.requiredSessions)),
                        total: Double(max(t.requiredSessions, 1))
                    )
                    .controlSize(.mini)
                    if let anchor = t.anchorProfile {
                        Text(
                            L10n.f(
                                "battery.card.trend.span_with_profile",
                                BatteryTextHelper.profileTitle(anchor),
                                Int(t.currentSpanDays),
                                Int(t.requiredSpanDays)
                            )
                        )
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    } else {
                        Text(L10n.f("battery.card.trend.span", Int(t.currentSpanDays), Int(t.requiredSpanDays)))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                case .baselineReady:
                    Text(L10n.t("battery.card.trend.ready"))
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(LidPopPalette.batteryGreen)
                    if let baseH = t.baselineEstimatedHours {
                        Text(L10n.f("battery.card.trend.baseline_val", baseH))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                case .comparing:
                    if let ret = t.retentionPct {
                        Text(String(format: "%.0f%%", ret))
                            .font(.system(size: 22, weight: .bold).monospacedDigit())
                            .foregroundStyle(ret >= 85 ? LidPopPalette.batteryGreen : (ret >= 75 ? LidPopPalette.batteryAmber : LidPopPalette.batteryRed))
                    } else {
                        Text("--").font(.system(size: 22, weight: .bold))
                    }
                    let conf = t.confidence.map(BatteryTextHelper.confidenceTitle) ?? "-"
                    Text(L10n.f("battery.card.trend.comparing_sub", conf, Int(t.recentSessionCount)))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            // 卡 3：TWS 双耳均衡 / 头戴充电速度
            if currentFormFactor == .twsWithCase {
                metricCard(title: L10n.t("battery.card.balance.title")) {
                    if let bal = report.balance {
                        if bal.sampleSessions < 3 {
                            Text(L10n.t("battery.balance.observing"))
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(.secondary)
                            Text(
                                L10n.f(
                                    "battery.card.balance.observing_sub",
                                    bal.leftDrainPctPerHour,
                                    bal.rightDrainPctPerHour,
                                    Int(bal.sampleSessions)
                                )
                            )
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        } else {
                            Text(BatteryTextHelper.balanceTitle(bal.severity))
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(BatteryTextHelper.balanceColor(bal.severity))
                            Text(String(format: "L %.1f · R %.1f %%/h", bal.leftDrainPctPerHour, bal.rightDrainPctPerHour))
                                .font(.system(size: 10.5).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    } else {
                        Text("--")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundStyle(.secondary)
                        Text(L10n.t("battery.card.balance.empty"))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            } else {
                metricCard(title: L10n.t("battery.card.charge.title")) {
                    if let rate = report.medianChargeRatePctPer10min {
                        Text(String(format: "+%.1f%%", rate))
                            .font(.system(size: 22, weight: .bold).monospacedDigit())
                            .foregroundStyle(LidPopPalette.batteryGreen)
                        Text(L10n.t("battery.card.charge.per_10min"))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("--")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundStyle(.secondary)
                        Text(L10n.t("battery.card.charge.empty"))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            // 卡 4：统计概览
            metricCard(title: L10n.t("battery.card.stats.title")) {
                Text(BatteryTextHelper.formatDuration(minutes: report.totalListeningMins))
                    .font(.system(size: 20, weight: .bold).monospacedDigit())
                Text(L10n.f("battery.card.stats.subtitle", Int(report.totalValidSessions), Int(report.sampleCount)))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func metricCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    // MARK: - 空态与底栏

    private var emptyDevicesView: some View {
        VStack(spacing: 8) {
            Image(systemName: "battery.100")
                .font(.system(size: 28))
                .foregroundStyle(.tertiary)
            Text(L10n.t("battery.empty.title"))
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(L10n.t("battery.empty.subtitle"))
                .font(.system(size: 11.5))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var bottomControlBar: some View {
        HStack(spacing: 10) {
            Toggle(
                L10n.t("battery.toggle.collection"),
                isOn: Binding(
                    get: { state.batteryCollectionEnabled },
                    set: { state.setBatteryCollectionEnabled($0) }
                )
            )
            .toggleStyle(.checkbox)
            .font(.system(size: 11.5))
            .fixedSize()

            if let report {
                Text(L10n.f("battery.footer.storage", BatteryTextHelper.formatByteCount(report.storageBytes)))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            if let bannerMessage {
                Text(bannerMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if currentMac != nil {
                Button(L10n.t("battery.action.reset_baseline")) {
                    showResetConfirm = true
                }
                .controlSize(.small)

                Button(L10n.t("battery.action.export_csv")) {
                    exportWithPanel(format: .csv)
                }
                .controlSize(.small)

                Button(L10n.t("battery.action.export_json")) {
                    exportWithPanel(format: .json)
                }
                .controlSize(.small)

                Button(L10n.t("battery.action.clear_data")) {
                    showClearConfirm = true
                }
                .controlSize(.small)
                .foregroundStyle(LidPopPalette.batteryRed)
            }
        }
    }

    // MARK: - 操作

    private func ensureSelection() {
        if state.selectedBatteryMac == nil, let first = deviceOptions.first?.mac {
            state.selectedBatteryMac = first
        }
    }

    private func reloadReport() {
        guard let mac = currentMac else {
            report = nil
            return
        }
        report = state.loadBatteryReport(mac: mac, range: selectedRange)
    }

    private func exportWithPanel(format: FfiBatteryExportFormat) {
        guard let mac = currentMac, let content = state.exportBatteryData(mac: mac, format: format) else {
            bannerMessage = L10n.t("battery.status.export_failed")
            return
        }
        let panel = NSSavePanel()
        let ext = format == .csv ? "csv" : "json"
        panel.allowedContentTypes = format == .csv ? [.commaSeparatedText] : [.json]
        let slug = mac.replacingOccurrences(of: ":", with: "")
        panel.nameFieldStringValue = "lidpop-battery-\(slug).\(ext)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            bannerMessage = L10n.t("battery.status.exported")
        } catch {
            bannerMessage = L10n.t("battery.status.export_failed")
        }
    }
}
