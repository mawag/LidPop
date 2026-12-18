import AppKit
import LidPopFFI
import SwiftUI

// 设置页「设备管理」分区：手动绑定与忽略列表（外观卡片见 SkinAppearanceCard.swift）

// MARK: - 绑定与忽略设备管理 Sheet

struct DeviceManagerSheet: View {
    @ObservedObject var state: AppState
    @Binding var selectedNearbyId: String
    @Binding var selectedPairedAddr: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let _ = state.appLanguage
        VStack(alignment: .leading, spacing: 12) {
            // 顶部标题行
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("device_manager.title"))
                        .font(.system(size: 15, weight: .semibold))
                    Text(L10n.t("device_manager.subtitle"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(L10n.t("common.done")) {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            // 卡片 1：弹窗皮肤与外观
            SkinAppearanceCard(state: state)

            // 卡片 2：手动绑定设备
            bindingCard

            // 卡片 3：已忽略设备
            ignoredCard
        }
        .padding(18)
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
        .modifier(FocusRingHiddenModifier())
        .onAppear {
            state.reloadSkins()
        }
    }

    // MARK: 卡片 2：手动绑定设备

    private var bindingCard: some View {
        ManagerCard {
            HStack(spacing: 6) {
                Label(L10n.t("device_manager.binding.title"), systemImage: "link")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                if !state.bindings.isEmpty {
                    countBadge(L10n.f("device_manager.binding.bound_count", state.bindings.count), tint: Color.accentColor)
                }
            }

            Text(L10n.t("device_manager.binding.subtitle"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Picker(L10n.t("device_manager.skin_section.broadcast_picker"), selection: $selectedNearbyId) {
                    Text(L10n.t("device_manager.skin_section.select_broadcast")).tag("")
                    ForEach(state.sortedNearbyDevices, id: \.id) { d in
                        Text("\(state.displayName(for: d)) (\(d.rssi.map { "\($0)dBm" } ?? "-"))").tag(d.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)

                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.tertiary)

                Picker(L10n.t("device_manager.binding.paired_picker"), selection: $selectedPairedAddr) {
                    Text(L10n.t("device_manager.binding.select_paired")).tag("")
                    ForEach(state.sortedPairedDevices, id: \.address) { p in
                        Text(state.displayPairedName(p)).tag(p.address)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)

                Button(L10n.t("common.bind")) {
                    guard !selectedNearbyId.isEmpty,
                          let paired = state.pairedDevices.first(where: { $0.address == selectedPairedAddr }) else {
                        return
                    }
                    state.bindDevice(deviceId: selectedNearbyId, pairedAddress: paired.address, pairedName: state.displayPairedName(paired))
                }
                .controlSize(.regular)
                .disabled(selectedNearbyId.isEmpty || selectedPairedAddr.isEmpty)
            }

            if !state.bindings.isEmpty {
                ScrollView {
                    VStack(spacing: 5) {
                        ForEach(state.bindings, id: \.deviceId) { b in
                            ManagerListRow(
                                title: state.displayName(for: b),
                                subtitle: "\(b.deviceId) ↔ \(b.pairedAddress)",
                                actionTitle: L10n.t("common.unbind")
                            ) {
                                state.unbindDevice(deviceId: b.deviceId)
                            }
                        }
                    }
                }
                .frame(height: min(100, CGFloat(state.bindings.count) * 42 + 4))
            }
        }
    }

    // MARK: 卡片 3：已忽略设备

    private var ignoredCard: some View {
        ManagerCard {
            HStack(spacing: 6) {
                Label(L10n.t("device_manager.ignored.title"), systemImage: "eye.slash")
                    .font(.system(size: 12.5, weight: .semibold))
                countBadge("\(state.ignoredDeviceIds.count)")
                Spacer()
            }

            if state.ignoredDeviceIds.isEmpty {
                Text(L10n.t("device_manager.ignored.empty"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                let ids = Array(state.ignoredDeviceIds).sorted()
                ScrollView {
                    VStack(spacing: 5) {
                        ForEach(ids, id: \.self) { devId in
                            ManagerListRow(
                                title: state.ignoredDeviceNames[devId] ?? devId,
                                subtitle: devId,
                                actionTitle: L10n.t("device_manager.ignored.restore_popup")
                            ) {
                                state.unignoreDevice(id: devId)
                            }
                        }
                    }
                }
                .frame(height: min(108, CGFloat(ids.count) * 42 + 4))
            }
        }
    }

    // MARK: 通用行片段

    private func countBadge(_ text: String, tint: Color? = nil) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
            .foregroundStyle(tint ?? .secondary)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 1.5)
            .background((tint ?? Color.primary).opacity(tint == nil ? 0.08 : 0.14), in: Capsule())
    }
}

// MARK: - 设备管理卡片容器

struct ManagerCard<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            content
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }
}

/// 列表里的一行：标题 + 等宽副标题 + 右侧操作按钮
struct ManagerListRow: View {
    let title: String
    let subtitle: String
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 10).monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button(actionTitle, action: action)
                .controlSize(.mini)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
