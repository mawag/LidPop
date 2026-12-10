import ServiceManagement

/// 开机自启：直接以系统登录项的状态为准，不在应用内另存一份偏好。
/// 这样用户去「系统设置 → 通用 → 登录项」里手动改了，应用内开关也不会和系统打架。
enum LoginItem {
    enum Status: Equatable {
        /// 已注册并生效
        case enabled
        /// 已注册，但还要用户在系统设置里点允许（ad-hoc 签名的应用常见）
        case requiresApproval
        /// 未注册（含找不到应用包的情况）
        case disabled
    }

    static var status: Status {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        default: return .disabled
        }
    }

    static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}
