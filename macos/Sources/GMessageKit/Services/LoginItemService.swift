import Foundation
import ServiceManagement

@MainActor
public final class LoginItemService {
    public static let shared = LoginItemService()
    private init() {}

    public var isSupported: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    public var isEnabled: Bool {
        guard isSupported else { return false }
        return SMAppService.mainApp.status == .enabled
    }

    public func setEnabled(_ enabled: Bool) throws {
        guard isSupported else { return }
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}
