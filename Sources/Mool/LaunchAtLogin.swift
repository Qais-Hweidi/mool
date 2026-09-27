import Combine
import ServiceManagement

/// macOS owns this preference; don't mirror it in UserDefaults.
@MainActor
final class LaunchAtLogin: ObservableObject {
    static let shared = LaunchAtLogin()

    @Published private(set) var status: SMAppService.Status
    @Published private(set) var errorMessage: String?

    private let service = SMAppService.mainApp

    private init() {
        status = service.status
    }

    var isEnabled: Bool { status == .enabled }
    var requiresApproval: Bool { status == .requiresApproval }

    func refresh() {
        let current = service.status
        if current != status { errorMessage = nil }
        status = current
    }

    func setEnabled(_ enabled: Bool) {
        errorMessage = nil
        refresh()
        do {
            if enabled {
                if status != .enabled && status != .requiresApproval {
                    try service.register()
                }
            } else if status != .notRegistered {
                try service.unregister()
            }
        } catch {
            refresh()
            // macOS approval is a separate step, explained next to the toggle.
            if !enabled || !requiresApproval {
                errorMessage = "Couldn't change launch at login: \(error.localizedDescription)"
            }
        }
        refresh()
    }

    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
