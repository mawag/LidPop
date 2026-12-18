import LidPopFFI
import SwiftUI

// 设置页「外观动效」分区：弹窗皮肤切换、本地皮肤目录与单机造型指定

struct SkinAppearanceCard: View {
    @ObservedObject var state: AppState
    @State private var appearanceDeviceId: String = ""

    private var appearanceDevice: FfiHeadphoneState? {
        state.sortedNearbyDevices.first { $0.id == appearanceDeviceId }
    }

    private func displayName(_ d: FfiHeadphoneState) -> String {
        state.displayName(for: d)
    }

    var body: some View {
        ManagerCard {
            HStack(spacing: 6) {
                Label(L10n.t("device_manager.skin_section.title"), systemImage: "paintbrush.pointed")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Button(L10n.t("device_manager.skin_section.open_folder")) {
                    state.openSkinsDirectory()
                }
                .controlSize(.small)

                Button {
                    state.reloadSkins()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .controlSize(.small)
                .help(L10n.t("device_manager.skin_section.reload.help"))
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(L10n.t("device_manager.skin_section.current_skin"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(width: 82, alignment: .leading)

                    Picker(
                        "",
                        selection: Binding(
                            get: { state.selectedSkinId },
                            set: { state.setSelectedSkin($0) }
                        )
                    ) {
                        ForEach(state.availableSkins) { pack in
                            Text(pack.title).tag(pack.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity)
                }

                if let pack = state.selectedSkinPack {
                    Text(pack.subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 90)
                        .lineLimit(2)
                }
            }

            Divider().opacity(0.45)

            HStack(spacing: 8) {
                Text(L10n.t("device_manager.skin_section.per_device"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 82, alignment: .leading)

                Picker(L10n.t("device_manager.skin_section.broadcast_picker"), selection: $appearanceDeviceId) {
                    Text(L10n.t("device_manager.skin_section.select_broadcast")).tag("")
                    ForEach(state.sortedNearbyDevices, id: \.id) { d in
                        Text(displayName(d)).tag(d.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)

                Picker(
                    L10n.t("device_manager.skin_section.appearance_picker"),
                    selection: Binding<String>(
                        get: { state.heroProfileOverrides[appearanceDeviceId] ?? "" },
                        set: { newId in
                            guard let d = appearanceDevice else { return }
                            state.setHeroProfileOverride(
                                deviceId: d.id,
                                name: displayName(d),
                                profileId: newId.isEmpty ? nil : newId
                            )
                        }
                    )
                ) {
                    if let d = appearanceDevice {
                        let auto = HeadphoneVisualCatalog.resolve(device: d, overrideId: nil)
                        Text(L10n.f("device_manager.skin_section.auto_with_title", auto.title)).tag("")
                        ForEach(HeadphoneVisualCatalog.profiles(for: d.capabilities.formFactor)) { p in
                            Text(p.title).tag(p.id)
                        }
                    } else {
                        Text(L10n.t("device_manager.skin_section.auto")).tag("")
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)
                .disabled(appearanceDevice == nil)
            }

            if !state.heroProfileOverrides.isEmpty {
                let keys = state.heroProfileOverrides.keys.sorted()
                ScrollView {
                    VStack(spacing: 5) {
                        ForEach(keys, id: \.self) { devId in
                            let profileId = state.heroProfileOverrides[devId] ?? ""
                            ManagerListRow(
                                title: state.displayName(forDeviceId: devId) ?? state.heroProfileOverrideNames[devId] ?? devId,
                                subtitle: "\(HeadphoneVisualCatalog.profile(id: profileId)?.title ?? profileId) · \(devId)",
                                actionTitle: L10n.t("device_manager.skin_section.restore_auto")
                            ) {
                                state.setHeroProfileOverride(deviceId: devId, name: "", profileId: nil)
                            }
                        }
                    }
                }
                .frame(height: min(96, CGFloat(keys.count) * 42 + 4))
            }
        }
    }
}
