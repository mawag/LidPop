import AppKit
import LidPopFFI
import SwiftUI
import UniformTypeIdentifiers

/// 耳机电池分析主视图（840×588 一屏无滚动桌面 GUI，四层清晰层级）
struct BatteryAnalyticsView: View {
    private enum PanelTab: Equatable {
        case timeline
        case health
    }

    @ObservedObject var state: AppState

    @State private var selectedRange: FfiBatteryTimeRange = .days30
    @State private var activeTab: PanelTab = .health
    @State private var report: FfiBatteryReport? = nil
    @State private var selectedSessionKey: BatterySessionKey? = nil
    @State private var lastLoadedSliceKey: BatterySessionKey? = nil
    @State private var sessionSlice: FfiSessionTimelineSlice? = nil
    @State private var liveEstimate: FfiLiveBatteryEstimate? = nil
    @State private var liveSnapshot: AppState.LiveDeviceBatterySnapshot? = nil
    @State private var dashboardGeneration: UInt64 = 0
    @State private var liveEstimateGeneration: UInt64 = 0

    @State private var showResetConfirm: Bool = false
    @State private var showClearConfirm: Bool = false
    @State private var showDevicePicker: Bool = false
    @State private var toastMessage: String? = nil

    private var deviceOptions: [(mac: String, name: String, formFactor: FfiFormFactor, isOnline: Bool)] {
        var seen = Set<String>()
        var list: [(mac: String, name: String, formFactor: FfiFormFactor, isOnline: Bool)] = []
        for summary in state.batterySummaries.values.sorted(by: { $0.lastSeenMs > $1.lastSeenMs }) {
            let norm = AppState.normMac(summary.mac)
            if seen.insert(norm).inserted {
                let online = state.pairedDevices.contains(where: { AppState.normMac($0.address) == norm && $0.connected })
                list.append((norm, summary.name, summary.formFactor, online))
            }
        }
        for paired in state.sortedPairedDevices {
            let norm = AppState.normMac(paired.address)
            if seen.insert(norm).inserted {
                let adv = state.matchedNearby(for: paired)
                let bat = state.displayBattery(for: paired, adv: adv)
                let ff: FfiFormFactor = state.isOverEar(for: paired, adv: adv, battery: bat) ? .overEarSingle : .twsWithCase
                list.append((norm, state.displayPairedName(paired), ff, paired.connected))
            }
        }
        return list
    }

    private var currentOption: (mac: String, name: String, formFactor: FfiFormFactor, isOnline: Bool)? {
        if let sel = state.selectedBatteryMac, let matched = deviceOptions.first(where: { $0.mac == sel }) {
            return matched
        }
        return deviceOptions.first
    }

    private var currentMac: String? { currentOption?.mac }

    private var currentNativeState: FfiStatePatch? {
        currentMac.flatMap { state.nativeStates[AppState.normMac($0)] }
    }

    private var currentFormFactor: FfiFormFactor {
        report?.meta?.formFactor ?? currentOption?.formFactor ?? .twsWithCase
    }

    private var currentPrecision: FfiBatteryPrecision {
        if let snap = liveSnapshot { return snap.precision }
        if let last = report?.lastKnownPoint { return last.precision }
        return .exact1Pct
    }

    private var selectedSession: FfiBatterySession? {
        guard let sessions = report?.sessions, !sessions.isEmpty, let target = selectedSessionKey else {
            return nil
        }
        return sessions.first(where: { $0.selectionKey == target })
    }

    var body: some View {
        let _ = state.appLanguage
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                titlebar
                if let report, let mac = currentMac {
                    liveHardwareStrip(report: report)
                    panelSwitchBar
                    Group {
                        switch activeTab {
                        case .timeline:
                            timelineBody(report: report, mac: mac)
                        case .health:
                            BatteryHealthBaselineView(report: report, formFactor: currentFormFactor)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    emptyDevicesView
                }
            }

            if let msg = toastMessage {
                Text(msg)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .controlBackgroundColor))
                    .padding(.horizontal, 13)
                    .padding(.vertical, 5)
                    .background(Color.primary, in: Capsule())
                    .padding(.bottom, 12)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .ignoresSafeArea(.container, edges: .top)
        .onAppear {
            state.refreshBatterySummaries()
            ensureSelection()
            reloadAll()
        }
        .onChange(of: state.selectedBatteryMac) { _ in
            selectedSessionKey = nil
            reloadAll()
        }
        .onChange(of: selectedRange) { _ in
            reloadAll()
        }
        .onChange(of: selectedSessionKey) { _ in
            reloadSelectedSessionSlice()
        }
        .onChange(of: state.batterySummaries.count) { _ in
            ensureSelection()
            reloadAll()
        }
        .onChange(of: state.batteryDataRevision) { _ in
            reloadAll()
        }
        .onChange(of: currentNativeState) { _ in
            if let mac = currentMac {
                refreshLiveEstimate(mac: mac, fallbackReport: report)
            }
        }
        .onChange(of: state.pairedDevices) { _ in
            ensureSelection()
            if let mac = currentMac {
                refreshLiveEstimate(mac: mac, fallbackReport: report)
            }
        }
        .alert(L10n.t("battery.confirm.reset_title"), isPresented: $showResetConfirm) {
            Button(L10n.t("common.cancel"), role: .cancel) {}
            Button(L10n.t("battery.action.reset_baseline"), role: .destructive) {
                if let mac = currentMac {
                    state.resetBatteryBaseline(mac: mac)
                    showToast(L10n.t("battery.status.baseline_reset"))
                    reloadAll()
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
                    showToast(L10n.t("battery.status.cleared"))
                    reloadAll()
                }
            }
        } message: {
            Text(L10n.t("battery.confirm.clear_message"))
        }
    }

    // MARK: - 层 1：极简标题栏（42pt）

    private var titlebar: some View {
        HStack(spacing: 8) {
            // 为交通灯按钮留出安全边距
            Spacer().frame(width: 68)

            devicePill

            Spacer()

            // 精度标签
            let isCoarse = currentPrecision == .coarse10Pct
            Text(isCoarse ? L10n.t("battery.badge.coarse10") : L10n.t("battery.badge.exact1"))
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 7.5)
                .padding(.vertical, 2.5)
                .background(
                    isCoarse ? LidPopPalette.batteryAmber.opacity(0.15) : Color.primary.opacity(0.065),
                    in: Capsule()
                )
                .foregroundStyle(isCoarse ? LidPopPalette.batteryAmber : Color.secondary)
                .help(isCoarse ? L10n.t("battery.badge.coarse10_help") : L10n.t("battery.badge.exact1_help"))

            // 基线状态标签
            if let t = report?.trend {
                let (label, color, helpText) = calibrationBadgeInfo(t)
                Text(label)
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 2.5)
                    .background(color.opacity(0.15), in: Capsule())
                    .foregroundStyle(color)
                    .help(helpText)
            }

            // 右上角 ⋯ 运维菜单
            overflowMenu
        }
        .padding(.horizontal, 12)
        .frame(height: 42)
        .background(Color.primary.opacity(0.035))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    @ViewBuilder
    private var devicePill: some View {
        if deviceOptions.count > 1 {
            Button {
                showDevicePicker.toggle()
            } label: {
                devicePillLabel(showChevron: true)
            }
            .buttonStyle(.plain)
            .modifier(FocusRingHiddenModifier())
            .popover(isPresented: $showDevicePicker, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(deviceOptions, id: \.mac) { opt in
                        let isSelected = opt.mac == currentMac
                        Button {
                            state.selectedBatteryMac = opt.mac
                            showDevicePicker = false
                        } label: {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(opt.isOnline ? LidPopPalette.batteryGreen : Color.secondary.opacity(0.4))
                                    .frame(width: 6.5, height: 6.5)
                                Text(opt.name)
                                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 10)
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                isSelected ? Color.accentColor.opacity(0.1) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .modifier(FocusRingHiddenModifier())
                    }
                }
                .padding(6)
                .frame(minWidth: 180)
            }
        } else {
            devicePillLabel(showChevron: false)
        }
    }

    private func devicePillLabel(showChevron: Bool) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(currentOption?.isOnline == true ? LidPopPalette.batteryGreen : Color.secondary.opacity(0.45))
                .frame(width: 6.5, height: 6.5)
                .shadow(color: currentOption?.isOnline == true ? LidPopPalette.batteryGreen.opacity(0.35) : .clear, radius: 2)
            Text(currentOption?.name ?? L10n.t("battery.window.title"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            if showChevron {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.6)
        )
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private var overflowMenu: some View {
        Menu {
            if let report {
                Text(
                    L10n.f(
                        "battery.menu.storage_status",
                        state.batteryCollectionEnabled ? L10n.t("battery.menu.collecting_on") : L10n.t("battery.menu.collecting_paused"),
                        BatteryTextHelper.formatByteCount(report.storageBytes),
                        Int(report.sampleCount)
                    )
                )
                Divider()
            }

            Button {
                let next = !state.batteryCollectionEnabled
                state.setBatteryCollectionEnabled(next)
                showToast(next ? L10n.t("battery.toast.collect_resumed") : L10n.t("battery.toast.collect_paused"))
            } label: {
                Text(state.batteryCollectionEnabled ? L10n.t("battery.menu.pause_collection") : L10n.t("battery.menu.resume_collection"))
            }

            Button(L10n.t("common.refresh")) {
                state.refreshBatterySummaries()
                reloadAll()
            }

            Menu(L10n.t("battery.menu.time_range")) {
                ForEach([FfiBatteryTimeRange.days7, .days30, .days90, .all], id: \.self) { r in
                    Button {
                        selectedRange = r
                    } label: {
                        HStack {
                            Text(BatteryTextHelper.rangeTitle(r))
                            if selectedRange == r {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            if currentMac != nil {
                Divider()
                Button(L10n.t("battery.action.export_csv")) {
                    exportWithPanel(format: .csv)
                }
                Button(L10n.t("battery.action.export_json")) {
                    exportWithPanel(format: .json)
                }
                Divider()
                Button(L10n.t("battery.action.reset_baseline")) {
                    showResetConfirm = true
                }
                Button(role: .destructive) {
                    showClearConfirm = true
                } label: {
                    Text(L10n.t("battery.action.clear_data"))
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .modifier(FocusRingHiddenModifier())
        .frame(width: 26, height: 24)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6.5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.6)
        )
    }

    // MARK: - 层 2：顶部常驻「此刻状态」硬件条（76pt）

    private func liveHardwareStrip(report: FfiBatteryReport) -> some View {
        let isCoarse = currentPrecision == .coarse10Pct
        let prefix = isCoarse ? "≈" : ""
        let bat = liveSnapshot?.battery ?? lastKnownBattery(from: report)
        let isOffline = liveSnapshot?.isConnected != true
        let isAllCharging = !isOffline && isCurrentlyAllCharging(bat: bat)
        let bottleneck = isAllCharging ? nil : liveEstimate?.bottleneckSide

        return HStack(spacing: 14) {
            // 左侧硬件胶囊
            HStack(spacing: 9) {
                if currentFormFactor == .twsWithCase {
                    let lVal = bat?.left
                    let rVal = bat?.right
                    let cVal = bat?.caseBox
                    miniPodCapsule(
                        label: L10n.t("battery.pod.left"),
                        percent: lVal,
                        prefix: prefix,
                        color: .accentColor,
                        coarse10: isCoarse,
                        isBottleneck: bottleneck == .left,
                        isCharging: bat?.chargingLeft == true
                    )
                    miniPodCapsule(
                        label: L10n.t("battery.pod.right"),
                        percent: rVal,
                        prefix: prefix,
                        color: LidPopPalette.ancIndigo,
                        coarse10: isCoarse,
                        isBottleneck: bottleneck == .right,
                        isCharging: bat?.chargingRight == true
                    )
                    miniPodCapsule(
                        label: L10n.t("battery.pod.case"),
                        percent: cVal,
                        prefix: "",
                        color: LidPopPalette.batteryAmber,
                        coarse10: false,
                        isBottleneck: false,
                        isCharging: bat?.chargingCase == true
                    )

                    if let lv = lVal, let rv = rVal {
                        let diff = Int(lv) - Int(rv)
                        let (pillText, warn) = deltaPillInfo(diff: diff, balance: report.balance)
                        Text(pillText)
                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(
                                warn ? LidPopPalette.batteryAmber.opacity(0.15) : Color.primary.opacity(0.05),
                                in: Capsule()
                            )
                            .foregroundStyle(warn ? LidPopPalette.batteryAmber : Color.secondary)
                            .overlay(
                                Capsule().strokeBorder(warn ? LidPopPalette.batteryAmber.opacity(0.3) : Color.primary.opacity(0.08), lineWidth: 0.6)
                            )
                    }
                } else {
                    miniPodCapsule(
                        label: L10n.t("battery.pod.single"),
                        percent: bat?.single,
                        prefix: prefix,
                        color: LidPopPalette.batteryGreen,
                        coarse10: isCoarse,
                        isBottleneck: false,
                        isCharging: bat?.chargingSingle == true
                    )
                    Text(isCoarse ? L10n.t("battery.badge.coarse10") : L10n.t("battery.badge.native_iops"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(Color.primary.opacity(0.05), in: Capsule())
                        .foregroundStyle(.secondary)
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6))
                }
            }

            Spacer(minLength: 10)

            // 右侧直读预计剩余时长（无下拉框，无模拟器）
            VStack(alignment: .trailing, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(isAllCharging ? L10n.t("battery.live.mode_charging") : liveModeLabel(isOffline: isOffline))
                        .font(.system(size: 10.5, weight: .semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(
                            (isAllCharging ? LidPopPalette.batteryGreen : (isOffline ? Color.secondary : Color.accentColor)).opacity(0.13),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .foregroundStyle(isAllCharging ? LidPopPalette.batteryGreen : (isOffline ? Color.secondary : Color.accentColor))

                    if isAllCharging {
                        if let rate = report.medianChargeRatePctPer10min {
                            Text(String(format: "+%.1f%%/10m", rate))
                                .font(.system(size: 20, weight: .bold).monospacedDigit())
                                .foregroundStyle(LidPopPalette.batteryGreen)
                        } else {
                            Text(L10n.t("battery.live.charging_value"))
                                .font(.system(size: 19, weight: .bold))
                                .foregroundStyle(LidPopPalette.batteryGreen)
                        }
                    } else if let remMins = liveEstimate?.estimatedRemainingMins {
                        Text(L10n.f("battery.live.remaining_approx", BatteryTextHelper.formatShortDuration(minutes: UInt64(remMins))))
                            .font(.system(size: 21, weight: .bold).monospacedDigit())
                    } else {
                        Text("--")
                            .font(.system(size: 21, weight: .bold).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                let subText = liveSublineText(report: report, isOffline: isOffline, isAllCharging: isAllCharging)
                if !subText.isEmpty {
                    Text(subText)
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 76)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.7))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private func miniPodCapsule(
        label: String,
        percent: UInt8?,
        prefix: String,
        color: Color,
        coarse10: Bool,
        isBottleneck: Bool,
        isCharging: Bool
    ) -> some View {
        let fillTint = isCharging ? LidPopPalette.batteryGreen : color
        return HStack(spacing: 8) {
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .fill(Color.primary.opacity(0.065))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.22), lineWidth: 1)
                    )

                if let p = percent {
                    if coarse10 {
                        let lit = Int((Double(p) / 10.0).rounded())
                        VStack(spacing: 1) {
                            ForEach((1...10).reversed(), id: \.self) { idx in
                                RoundedRectangle(cornerRadius: 1)
                                    .fill(idx <= lit ? fillTint : Color.secondary.opacity(0.18))
                            }
                        }
                        .padding(2)
                    } else {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(fillTint)
                            .frame(height: max(2, 30 * CGFloat(p) / 100.0))
                            .padding(2)
                    }
                }
            }
            .frame(width: 15, height: 34)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 2.5) {
                    Text(label)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                    if isCharging {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(LidPopPalette.batteryGreen)
                    }
                }
                Text(percent.map { "\(prefix)\($0)%" } ?? "--")
                    .font(.system(size: 14, weight: .bold).monospacedDigit())
                    .foregroundStyle(percent == nil ? .secondary : .primary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(isBottleneck ? Color.accentColor.opacity(0.4) : Color.primary.opacity(0.08), lineWidth: isBottleneck ? 1.1 : 0.6)
        )
    }

    // MARK: - 层 3：看板顶栏选项卡（38pt，紧贴内容看板正上方）

    private var panelSwitchBar: some View {
        HStack {
            HStack(spacing: 2) {
                tabButton(title: L10n.t("battery.tab.health_v2"), tab: .health)
                tabButton(title: L10n.t("battery.tab.timeline_v2"), tab: .timeline)
            }
            .padding(2)
            .background(Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .modifier(FocusRingHiddenModifier())

            Spacer()

            Text(activeTab == .timeline ? L10n.t("battery.hint.timeline") : L10n.t("battery.hint.health"))
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .frame(height: 38)
        .background(Color.primary.opacity(0.025))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private func tabButton(title: String, tab: PanelTab) -> some View {
        let isSelected = activeTab == tab
        return Button {
            activeTab = tab
        } label: {
            Text(title)
                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                .padding(.horizontal, 13)
                .padding(.vertical, 3.5)
                .background {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color(nsColor: .controlBackgroundColor))
                            .shadow(color: .black.opacity(0.09), radius: 1.8, y: 0.6)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 层 4：页 1 工作区

    private func timelineBody(report: FfiBatteryReport, mac: String) -> some View {
        HStack(spacing: 0) {
            BatterySessionsListView(
                sessions: report.sessions,
                shortFragments: report.shortFragments,
                formFactor: currentFormFactor,
                selectedSessionKey: $selectedSessionKey
            )

            Divider()

            if let session = selectedSession {
                BatterySessionTimelineCanvasView(
                    session: session,
                    slice: sessionSlice,
                    formFactor: currentFormFactor
                ) {
                    state.setBatterySessionExcluded(mac: mac, startMs: session.startMs, excluded: !session.excluded)
                    showToast(session.excluded ? L10n.t("battery.toast.restored") : L10n.t("battery.toast.excluded"))
                    reloadAll()
                }
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "chart.xyaxis.line")
                        .font(.system(size: 24))
                        .foregroundStyle(.tertiary)
                    Text(L10n.t("battery.timeline.no_session_title"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(L10n.t("battery.timeline.no_session_subtitle"))
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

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
                .padding(.horizontal, 40)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 数据加载与辅助计算

    private func calibrationBadgeInfo(_ t: FfiBatteryTrendReport) -> (String, Color, String) {
        switch t.status {
        case .collectingBaseline:
            return (
                L10n.f("battery.calib.collecting", Int(t.currentSessions), Int(t.requiredSessions)),
                LidPopPalette.batteryAmber,
                L10n.f("battery.calib.collecting_help", Int(t.currentSpanDays), Int(t.requiredSpanDays))
            )
        case .baselineReady:
            return (
                L10n.t("battery.calib.ready"),
                Color.accentColor,
                L10n.t("battery.calib.ready_help")
            )
        case .comparing:
            let weeks = max(1, Int(t.currentSpanDays / 7))
            return (
                L10n.f("battery.calib.steady", weeks),
                LidPopPalette.batteryGreen,
                L10n.t("battery.calib.steady_help")
            )
        }
    }

    private func deltaPillInfo(diff: Int, balance: FfiEarBalanceReport?) -> (String, Bool) {
        let absDiff = abs(diff)
        let prefix = diff == 0 ? "Δ 0%" : (diff < 0 ? "Δ -\(absDiff)%" : "Δ +\(absDiff)%")
        guard let bal = balance else {
            return ("\(prefix) · \(L10n.t("battery.balance.observing"))", absDiff >= 5)
        }
        if bal.insufficientSamples {
            return ("\(prefix) · \(L10n.t("battery.balance.observing"))", absDiff >= 5)
        }
        return ("\(prefix) · \(BatteryTextHelper.balanceTitle(bal.severity))", bal.severity != .balanced)
    }

    private func lastKnownBattery(from report: FfiBatteryReport) -> FfiBatteryInfo? {
        guard let last = report.lastKnownPoint else { return nil }
        return FfiBatteryInfo(
            left: last.left,
            right: last.right,
            caseBox: last.caseBox,
            single: last.single,
            chargingLeft: last.chargingLeft,
            chargingRight: last.chargingRight,
            chargingCase: last.chargingCase,
            chargingSingle: last.chargingSingle
        )
    }

    private func liveModeLabel(isOffline: Bool) -> String {
        if isOffline {
            return L10n.t("battery.live.mode_offline")
        }
        if let est = liveEstimate {
            if est.isFallbackProfile, let used = est.usedProfile {
                return L10n.f("battery.live.mode_ref", BatteryTextHelper.profileTitle(used))
            }
            return L10n.f("battery.live.mode_current", BatteryTextHelper.profileTitle(est.liveProfile))
        }
        return L10n.t("battery.live.mode_connected")
    }

    private func isCurrentlyAllCharging(bat: FfiBatteryInfo?) -> Bool {
        guard let bat else { return false }
        if currentFormFactor == .overEarSingle {
            return bat.single != nil && bat.chargingSingle
        }
        let hasLeft = bat.left != nil
        let hasRight = bat.right != nil
        guard hasLeft || hasRight else { return false }
        let leftOk = !hasLeft || bat.chargingLeft
        let rightOk = !hasRight || bat.chargingRight
        return leftOk && rightOk
    }

    private func liveSublineText(report: FfiBatteryReport, isOffline: Bool, isAllCharging: Bool) -> String {
        if isAllCharging {
            if let chargeRate = report.medianChargeRatePctPer10min,
               let primary = report.primaryStat,
               primary.medianDrainPctPerHour > 0 {
                return L10n.f("battery.live.sub_charging_fast", chargeRate / primary.medianDrainPctPerHour)
            }
            return L10n.t("battery.live.sub_charging_active")
        }
        var parts: [String] = []
        if isOffline, let lastTs = report.meta?.lastSeenMs, lastTs > 0 {
            parts.append(L10n.f("battery.live.sub_offline_at", BatteryTextHelper.formatCompactDayTime(lastTs)))
        }
        if let side = liveEstimate?.bottleneckSide {
            if side == .left {
                parts.append(L10n.t("battery.live.sub_left_first"))
            } else if side == .right {
                parts.append(L10n.t("battery.live.sub_right_first"))
            }
        }
        if let callMins = liveEstimate?.callRemainingMins {
            parts.append(L10n.f("battery.live.sub_call_ref", BatteryTextHelper.formatShortDuration(minutes: UInt64(callMins))))
        }
        if currentFormFactor == .twsWithCase, let charges = liveEstimate?.caseFullChargesLeft {
            parts.append(L10n.f("battery.live.sub_case_charges", charges))
        }
        if currentFormFactor == .overEarSingle,
           let chargeRate = report.medianChargeRatePctPer10min,
           let primary = report.primaryStat,
           primary.medianDrainPctPerHour > 0 {
            parts.append(L10n.f("battery.live.sub_overear_fast_charge", chargeRate / primary.medianDrainPctPerHour))
        }
        if parts.isEmpty && liveEstimate?.estimatedRemainingMins == nil {
            return L10n.t("battery.live.sub_collecting")
        }
        return parts.joined(separator: " · ")
    }

    private func ensureSelection() {
        if state.selectedBatteryMac == nil, let first = deviceOptions.first?.mac {
            state.selectedBatteryMac = first
        }
    }

    private func reloadAll() {
        guard let mac = currentMac else {
            dashboardGeneration &+= 1
            liveEstimateGeneration &+= 1
            report = nil
            sessionSlice = nil
            lastLoadedSliceKey = nil
            liveSnapshot = nil
            liveEstimate = nil
            selectedSessionKey = nil
            return
        }
        dashboardGeneration &+= 1
        liveEstimateGeneration &+= 1
        let gen = dashboardGeneration
        let range = selectedRange
        let prefKey = selectedSessionKey
        let fallbackFF = currentFormFactor
        let snap = state.liveBatterySnapshot(forMac: mac)
        liveSnapshot = snap

        state.loadBatteryDashboardAsync(
            mac: mac,
            range: range,
            liveSnapshot: snap,
            fallbackFormFactor: fallbackFF,
            preferredSession: prefKey
        ) { loadedReport, loadedLive, resolvedKey, loadedSlice in
            guard dashboardGeneration == gen, currentMac == mac else { return }
            report = loadedReport
            liveEstimate = loadedLive
            lastLoadedSliceKey = resolvedKey
            sessionSlice = loadedSlice
            if selectedSessionKey != resolvedKey {
                selectedSessionKey = resolvedKey
            }
        }
    }

    private func reloadSelectedSessionSlice() {
        guard let mac = currentMac, let session = selectedSession else {
            lastLoadedSliceKey = nil
            sessionSlice = nil
            return
        }
        let targetKey = session.selectionKey
        // 若 reloadAll 刚已带回同一会话切片，跳过重复读盘
        if lastLoadedSliceKey == targetKey && sessionSlice != nil {
            return
        }
        state.loadBatterySessionTimelineAsync(mac: mac, startMs: session.startMs, endMs: session.endMs) { slice in
            guard currentMac == mac, selectedSessionKey == targetKey else { return }
            lastLoadedSliceKey = targetKey
            sessionSlice = slice
        }
    }

    private func refreshLiveEstimate(mac: String, fallbackReport: FfiBatteryReport?) {
        let snap = state.liveBatterySnapshot(forMac: mac)
        liveSnapshot = snap
        let activeBat = snap?.battery ?? fallbackReport.flatMap(lastKnownBattery(from:))
        guard let bat = activeBat else {
            liveEstimate = nil
            return
        }
        let ff = snap?.formFactor ?? currentFormFactor
        let prec = snap?.precision ?? currentPrecision
        let anc = snap?.ancMode
        let isConnected = snap?.isConnected == true
        let range = selectedRange
        liveEstimateGeneration &+= 1
        let gen = liveEstimateGeneration

        let runEstimate: @MainActor (Bool, Bool) -> Void = { isOut, isIn in
            guard liveEstimateGeneration == gen, currentMac == mac else { return }
            let input = FfiLiveBatteryInput(
                battery: bat,
                formFactor: ff,
                precision: prec,
                audioActive: isOut,
                micActive: isIn,
                ancMode: anc
            )
            state.loadLiveBatteryEstimateAsync(mac: mac, input: input, range: range) { est in
                guard liveEstimateGeneration == gen, currentMac == mac else { return }
                liveEstimate = est
            }
        }

        if isConnected {
            state.fetchLiveAudioActivity(mac: mac) { isOut, isIn in
                runEstimate(isOut, isIn)
            }
        } else {
            runEstimate(false, false)
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeOut(duration: 0.18)) {
            toastMessage = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            if toastMessage == text {
                withAnimation(.easeIn(duration: 0.2)) {
                    toastMessage = nil
                }
            }
        }
    }

    private func exportWithPanel(format: FfiBatteryExportFormat) {
        guard let mac = currentMac, let content = state.exportBatteryData(mac: mac, format: format) else {
            showToast(L10n.t("battery.status.export_failed"))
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
            showToast(L10n.t("battery.status.exported"))
        } catch {
            showToast(L10n.t("battery.status.export_failed"))
        }
    }
}
