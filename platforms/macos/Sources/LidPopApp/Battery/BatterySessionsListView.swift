import LidPopFFI
import SwiftUI

/// 会话唯一选择键（避免单耳放电与另一耳充电同毫秒开始时撞车）
struct BatterySessionKey: Hashable {
    let startMs: UInt64
    let kind: FfiSessionKind
}

extension FfiBatterySession {
    var selectionKey: BatterySessionKey {
        BatterySessionKey(startMs: startMs, kind: kind)
    }
}

/// 左栏紧凑会话流：顶部筛选（全部 / 异常 / 通话）+ 可滚动卡片流 + 底部短碎片折叠条
struct BatterySessionsListView: View {
    enum FilterKind: String, CaseIterable, Identifiable {
        case all
        case anomaly
        case call

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: return L10n.t("battery.filter.all")
            case .anomaly: return L10n.t("battery.filter.anomaly")
            case .call: return L10n.t("battery.filter.call")
            }
        }
    }

    let sessions: [FfiBatterySession]
    let shortFragments: [FfiBatteryFragment]
    let formFactor: FfiFormFactor
    @Binding var selectedSessionKey: BatterySessionKey?

    @State private var filter: FilterKind = .all
    @State private var showShortFragments: Bool = false

    private var mainSessions: [FfiBatterySession] {
        sessions.filter { $0.isValid }
    }

    private var shortSessions: [FfiBatterySession] {
        sessions.filter { !$0.isValid }
    }

    private var filteredMainSessions: [FfiBatterySession] {
        mainSessions.filter { s in
            switch filter {
            case .all:
                return true
            case .anomaly:
                return s.diagnosisTags.contains(.suspectedMultipointIdle)
                    || s.diagnosisTags.contains(.singleEarEarlyOffline)
                    || s.diagnosisTags.contains(.callSlopeSpike)
            case .call:
                return s.profile == .callMic
                    || s.profileBreakdown.contains(where: { $0.profile == .callMic && $0.minutes > 0 })
                    || s.diagnosisTags.contains(.callSlopeSpike)
            }
        }
    }

    private var totalCollapsedCount: Int {
        shortSessions.count + shortFragments.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            // 顶部快捷筛选分段条
            HStack(spacing: 2) {
                ForEach(FilterKind.allCases) { item in
                    let isSelected = filter == item
                    Button {
                        filter = item
                    } label: {
                        Text(item.title)
                            .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 3.5)
                            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                            .background {
                                if isSelected {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(Color(nsColor: .controlBackgroundColor))
                                        .shadow(color: .black.opacity(0.08), radius: 1.5, y: 0.5)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .modifier(FocusRingHiddenModifier())

            // 主会话列表（唯一纵向滚动区域）
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(spacing: 5) {
                    if filteredMainSessions.isEmpty && !showShortFragments {
                        Text(L10n.t("battery.sessions.empty_filtered"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 12)
                    } else {
                        ForEach(filteredMainSessions, id: \.selectionKey) { session in
                            sessionCard(session)
                        }
                    }

                    if showShortFragments {
                        ForEach(shortSessions, id: \.selectionKey) { session in
                            sessionCard(session)
                        }
                        ForEach(Array(shortFragments.enumerated()), id: \.offset) { _, frag in
                            fragmentRow(frag)
                        }
                    }
                }
                .padding(.bottom, 4)
            }
            .frame(maxHeight: .infinity)

            // 底部短碎片折叠条
            if totalCollapsedCount > 0 {
                Button {
                    withAnimation(LidPopMotion.springSnappy) {
                        showShortFragments.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: showShortFragments ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                        Text(
                            showShortFragments
                                ? L10n.f("battery.sessions.frags_expanded", totalCollapsedCount)
                                : L10n.f("battery.sessions.frags_collapsed", totalCollapsedCount)
                        )
                        .font(.system(size: 10))
                        .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), style: StrokeStyle(lineWidth: 0.6, dash: [3, 2]))
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(10)
        .frame(width: 222)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.primary.opacity(0.028))
        .onChange(of: filter) { _ in
            let visible = filteredMainSessions
            let expandedShort = showShortFragments ? shortSessions : []
            if let current = selectedSessionKey,
               visible.contains(where: { $0.selectionKey == current })
                || expandedShort.contains(where: { $0.selectionKey == current }) {
                return
            }
            selectedSessionKey = visible.first?.selectionKey ?? expandedShort.first?.selectionKey
        }
    }

    private func sessionCard(_ session: FfiBatterySession) -> some View {
        let isSelected = selectedSessionKey == session.selectionKey
        let isCharge = session.kind == .charge
        let mins = session.durationMs / 60_000
        let tags = badgeItems(for: session)

        return Button {
            selectedSessionKey = session.selectionKey
        } label: {
            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 4) {
                    Text(BatteryTextHelper.sessionTimeRange(startMs: session.startMs, endMs: session.endMs))
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(BatteryTextHelper.formatShortDuration(minutes: mins))
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Text(BatteryTextHelper.sessionTitle(session))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(formatBatterySpan(session))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if !tags.isEmpty || session.excluded || (!session.isValid && !isCharge) {
                    HStack(spacing: 3.5) {
                        ForEach(tags, id: \.text) { tag in
                            Text(tag.text)
                                .font(.system(size: 9, weight: .semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(tag.color.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                .foregroundStyle(tag.color)
                        }
                        if !session.isValid && !isCharge {
                            Text(L10n.t("battery.sessions.short_badge"))
                                .font(.system(size: 9, weight: .semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(LidPopPalette.batteryAmber.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                .foregroundStyle(LidPopPalette.batteryAmber)
                        }
                        if session.excluded {
                            Text(L10n.t("battery.sessions.excluded_badge"))
                                .font(.system(size: 9, weight: .semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.top, 1)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .fill(isSelected ? Color(nsColor: .controlBackgroundColor) : Color.clear)
                    .shadow(color: isSelected ? .black.opacity(0.06) : .clear, radius: 4, y: 1.5)
            }
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 1)
                } else if session.excluded {
                    RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.16), style: StrokeStyle(lineWidth: 0.8, dash: [3, 2]))
                }
            }
            .opacity(session.excluded ? 0.5 : 1.0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func fragmentRow(_ frag: FfiBatteryFragment) -> some View {
        HStack(spacing: 4) {
            Text(BatteryTextHelper.formatCompactDayTime(frag.startMs))
                .font(.system(size: 9.5).monospacedDigit())
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(L10n.f("battery.sessions.frag_dur", Int(frag.durationMs / 60_000)))
                .font(.system(size: 9.5).monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4.5)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private struct TagItem {
        let text: String
        let color: Color
    }

    private func badgeItems(for s: FfiBatterySession) -> [TagItem] {
        var out: [TagItem] = []
        if s.kind == .charge {
            out.append(TagItem(text: L10n.t("battery.tag.charge"), color: LidPopPalette.batteryGreen))
            return out
        }
        switch s.profile {
        case .audioAnc:
            out.append(TagItem(text: L10n.t("battery.tag.anc"), color: .accentColor))
        case .audioTransparency:
            out.append(TagItem(text: L10n.t("battery.tag.transparency"), color: LidPopPalette.transparencyCyan))
        case .audioAdaptive:
            out.append(TagItem(text: L10n.t("battery.tag.adaptive"), color: LidPopPalette.adaptiveBlue))
        case .callMic:
            out.append(TagItem(text: L10n.t("battery.tag.call"), color: LidPopPalette.ancIndigo))
        case .audioOff:
            out.append(TagItem(text: L10n.t("battery.tag.off"), color: .secondary))
        case .connectedIdle, .mixed:
            break
        }
        if s.diagnosisTags.contains(.callSlopeSpike) && s.profile != .callMic {
            out.append(TagItem(text: L10n.t("battery.tag.call"), color: LidPopPalette.ancIndigo))
        }
        if s.diagnosisTags.contains(.suspectedMultipointIdle) {
            out.append(TagItem(text: L10n.t("battery.tag.idle_high"), color: LidPopPalette.batteryAmber))
        }
        if s.diagnosisTags.contains(.singleEarEarlyOffline) {
            out.append(TagItem(text: L10n.t("battery.tag.single_ear_off"), color: LidPopPalette.batteryAmber))
        }
        return Array(out.prefix(3))
    }

    private func formatBatterySpan(_ s: FfiBatterySession) -> String {
        if formFactor == .overEarSingle {
            let st = s.startSingle.map { "\($0)%" } ?? "-"
            let ed = s.endSingle.map { "\($0)%" } ?? "-"
            return "\(st) → \(ed)"
        }
        let l = "\(s.startLeft.map { "\($0)%" } ?? "-")→\(s.endLeft.map { "\($0)%" } ?? "-")"
        let r = "\(s.startRight.map { "\($0)%" } ?? "-")→\(s.endRight.map { "\($0)%" } ?? "-")"
        return "L \(l) · R \(r)"
    }
}
