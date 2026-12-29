import LidPopFFI
import SwiftUI

/// 放电与充电会话明细列表，支持对异常放电记录手动排除/恢复统计
struct BatterySessionsListView: View {
    let sessions: [FfiBatterySession]
    let formFactor: FfiFormFactor
    let onToggleExclude: (UInt64, Bool) -> Void

    @State private var hideShortSessions: Bool = true

    private var shortCount: Int {
        sessions.filter { !$0.isValid }.count
    }

    private var displayedSessions: [FfiBatterySession] {
        hideShortSessions ? sessions.filter { $0.isValid } : sessions
    }

    var body: some View {
        VStack(spacing: 0) {
            if sessions.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "list.bullet.rectangle")
                        .font(.system(size: 22))
                        .foregroundStyle(.tertiary)
                    Text(L10n.t("battery.sessions.empty"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.vertical, 48)
            } else {
                if shortCount > 0 {
                    HStack {
                        Spacer()
                        Toggle(
                            L10n.f("battery.sessions.hide_short", shortCount),
                            isOn: $hideShortSessions
                        )
                        .toggleStyle(.checkbox)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 9)
                    .padding(.bottom, 2)
                }

                if displayedSessions.isEmpty {
                    VStack(spacing: 8) {
                        Text(L10n.t("battery.sessions.all_short_hidden"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Button(L10n.t("battery.sessions.show_short")) {
                            hideShortSessions = false
                        }
                        .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.vertical, 40)
                } else {
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 7) {
                            ForEach(displayedSessions, id: \.startMs) { session in
                                sessionRow(session)
                            }
                        }
                        .padding(10)
                    }
                }
            }
        }
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    private func sessionRow(_ session: FfiBatterySession) -> some View {
        let isCharge = session.kind == .charge
        let mins = session.durationMs / 60_000
        let rangeText = formatBatterySpan(session)

        return HStack(spacing: 10) {
            Image(systemName: isCharge ? "bolt.fill" : "arrow.down.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isCharge ? LidPopPalette.batteryGreen : (session.excluded ? Color.secondary : Color.accentColor))
                .frame(width: 24, height: 24)
                .background(
                    (isCharge ? LidPopPalette.batteryGreen : Color.accentColor).opacity(session.excluded ? 0.06 : 0.12),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )

            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 6) {
                    Text(BatteryTextHelper.formatDate(session.startMs))
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    Text(BatteryTextHelper.formatDuration(minutes: mins))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    if !isCharge {
                        Text(BatteryTextHelper.profileTitle(session.profile))
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(0.065), in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                    if !session.isValid {
                        Text(L10n.t("battery.sessions.short_badge"))
                            .font(.system(size: 9.5, weight: .medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(LidPopPalette.batteryAmber.opacity(0.14), in: Capsule())
                            .foregroundStyle(LidPopPalette.batteryAmber)
                    }
                    if session.excluded {
                        Text(L10n.t("battery.sessions.excluded_badge"))
                            .font(.system(size: 9.5, weight: .medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.16), in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                }

                Text(rangeText)
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .opacity(session.excluded ? 0.55 : 1.0)

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 2) {
                if isCharge, let rate = session.chargeRatePctPer10min {
                    Text(String(format: "+%.1f%%/10m", rate))
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(LidPopPalette.batteryGreen)
                } else if !isCharge && !session.isValid {
                    Text(L10n.t("battery.sessions.insufficient_rate"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                } else if let rate = session.drainRatePctPerHour {
                    Text(String(format: "%.1f%%/h", rate))
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(session.excluded ? Color.secondary : Color.primary)
                    if formFactor == .twsWithCase, let lr = session.leftDrainRate, let rr = session.rightDrainRate {
                        Text(String(format: "L %.1f · R %.1f", lr, rr))
                            .font(.system(size: 9.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if !isCharge && session.isValid {
                Button(session.excluded ? L10n.t("battery.sessions.restore") : L10n.t("battery.sessions.exclude")) {
                    onToggleExclude(session.startMs, !session.excluded)
                }
                .font(.system(size: 10.5))
                .controlSize(.small)
                .fixedSize()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func formatBatterySpan(_ s: FfiBatterySession) -> String {
        if formFactor == .overEarSingle {
            let start = s.startSingle.map { "\($0)%" } ?? "-"
            let end = s.endSingle.map { "\($0)%" } ?? "-"
            return "\(start) → \(end)"
        }
        let l = "\(s.startLeft.map { "\($0)%" } ?? "-")→\(s.endLeft.map { "\($0)%" } ?? "-")"
        let r = "\(s.startRight.map { "\($0)%" } ?? "-")→\(s.endRight.map { "\($0)%" } ?? "-")"
        return "L \(l)  ·  R \(r)"
    }
}
