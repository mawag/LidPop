import SwiftUI

// 设置页「通用」分区：菜单栏样式、动效、语言、演示防打扰、设备管理入口与开机自启

// MARK: - 轻量偏好与管理入口行

struct SettingsPreferencesStrip: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                HStack(spacing: 5) {
                    Text(L10n.t("settings.prefs.menu_bar"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Picker(
                        "",
                        selection: Binding(
                            get: { state.menuBarDisplayStyle },
                            set: { state.setMenuBarDisplayStyle($0) }
                        )
                    ) {
                        ForEach(MenuBarDisplayStyle.allCases) { style in
                            Text(style.title).tag(style)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }

                HStack(spacing: 5) {
                    Text(L10n.t("settings.prefs.motion"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Picker(
                        "",
                        selection: Binding(
                            get: { state.motionPreference },
                            set: { state.setMotionPreference($0) }
                        )
                    ) {
                        ForEach(MotionPreference.allCases) { pref in
                            Text(pref.title).tag(pref)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }

                HStack(spacing: 5) {
                    Text(L10n.t("language.label"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Picker(
                        "",
                        selection: Binding(
                            get: { state.appLanguage },
                            set: { state.setAppLanguage($0) }
                        )
                    ) {
                        ForEach(AppLanguage.allCases) { lang in
                            Text(lang.displayTitle).tag(lang)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }

                Spacer(minLength: 0)
            }

            HStack(spacing: 12) {
                Toggle(
                    L10n.t("settings.prefs.quiet_presentation"),
                    isOn: Binding(
                        get: { state.quietDuringPresentation },
                        set: { state.setQuietDuringPresentation($0) }
                    )
                )
                .font(.system(size: 11.5))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .toggleStyle(.checkbox)

                Spacer(minLength: 4)

                let managerCount = state.bindings.count + state.ignoredDeviceIds.count + state.heroProfileOverrides.count
                Button {
                    state.showDeviceManagerSheet = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "link")
                        Text(
                            managerCount > 0
                                ? L10n.f("settings.prefs.device_manager_count", managerCount)
                                : L10n.t("settings.prefs.device_manager")
                        )
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .modifier(FocusRingHiddenModifier())
    }
}

// MARK: - 开机自启

/// 立即生效，不走「保存」；结果交给外层写进底部提示（失败时为错误描述，成功为 nil）
struct LaunchAtLoginToggle: View {
    @ObservedObject var state: AppState
    let onResult: (String?) -> Void

    var body: some View {
        HStack(spacing: 4) {
            Toggle(
                L10n.t("settings.launch_at_login"),
                isOn: Binding(
                    get: { state.launchAtLoginStatus != .disabled },
                    set: { enabled in
                        onResult(state.setLaunchAtLogin(enabled))
                    }
                )
            )
            .font(.system(size: 11.5))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .toggleStyle(.checkbox)

            if state.launchAtLoginStatus == .requiresApproval {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .help(L10n.t("settings.launch_at_login.approval_help"))
            }
        }
    }
}
