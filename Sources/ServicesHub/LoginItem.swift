import Foundation
import ServiceManagement

/// Launch-at-Login via `SMAppService.mainApp` (macOS 13+). No helper, no plist, no
/// entitlement — works under the app's local self-signed manual signing. Always
/// drive UI from `.status` rather than a cached bool, since the user can change it
/// in System Settings and registration may land in `.requiresApproval`.
enum LoginItem {
    static var status: SMAppService.Status { SMAppService.mainApp.status }
    static var isEnabled: Bool { status == .enabled }
    static var needsApproval: Bool { status == .requiresApproval }

    /// Register/unregister idempotently. Returns the resulting status so callers can
    /// re-derive their toggle (a failed or approval-pending change snaps back).
    @discardableResult
    static func setEnabled(_ enabled: Bool) -> SMAppService.Status {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
            } else {
                if SMAppService.mainApp.status != .notRegistered { try SMAppService.mainApp.unregister() }
            }
        } catch {
            Diagnostics.log("LoginItem \(enabled ? "register" : "unregister") failed: \(error)", to: Paths.servicesLog)
        }
        return SMAppService.mainApp.status
    }

    static func openSystemSettingsLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
