import ExpanderEngine
import Foundation
import ServiceManagement

/// What macOS says about DevType's own login item.
enum LoginItemState: Equatable, CaseIterable {
    case enabled
    case disabled
    /// Registered, but switched off (or not yet allowed) in System Settings > Login Items.
    case requiresApproval
    /// macOS has no record of the app. It also answers this for an app that was simply never
    /// registered, so it reads as off rather than as an error.
    case notFound

    /// The user asked for the login item, whether or not macOS has let it run yet.
    var isRequested: Bool { self == .enabled || self == .requiresApproval }

    var diagnosticState: DiagnosticReport.OpenAtLoginState {
        switch self {
        case .enabled: return .enabled
        case .disabled: return .disabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        }
    }
}

/// Reads and changes the login item. Reading is a synchronous round trip to a system service, so
/// callers read it when a pane reloads or the app activates, never on a status refresh.
protocol LoginItemControlling: AnyObject {
    var state: LoginItemState { get }
    /// Applies the requested state and returns the state macOS settled on.
    func setEnabled(_ enabled: Bool) throws -> LoginItemState
    func openSystemSettings()
}

final class LoginItemController: LoginItemControlling {
    static let shared = LoginItemController()

    private let readState: () -> LoginItemState
    private let register: () throws -> Void
    private let unregister: () throws -> Void
    private let openSettings: () -> Void

    init(
        readState: @escaping () -> LoginItemState = { LoginItemController.liveState() },
        register: @escaping () throws -> Void = { try SMAppService.mainApp.register() },
        unregister: @escaping () throws -> Void = { try SMAppService.mainApp.unregister() },
        openSettings: @escaping () -> Void = { SMAppService.openSystemSettingsLoginItems() }
    ) {
        self.readState = readState
        self.register = register
        self.unregister = unregister
        self.openSettings = openSettings
    }

    var state: LoginItemState { readState() }

    func setEnabled(_ enabled: Bool) throws -> LoginItemState {
        // The switch says what the user wants. Toggling from the last known status instead would
        // register again when the item was only waiting for approval.
        guard state.isRequested != enabled else { return state }
        do {
            if enabled {
                try register()
            } else {
                try unregister()
            }
        } catch {
            // `register()` throws when the user has the item switched off in System Settings, yet
            // the item is then registered and waiting. Report that, not a failure.
            let settled = state
            guard enabled, settled == .requiresApproval else { throw error }
            return settled
        }
        return state
    }

    func openSystemSettings() { openSettings() }

    static func liveState() -> LoginItemState {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .notRegistered: return .disabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        @unknown default: return .disabled
        }
    }
}
