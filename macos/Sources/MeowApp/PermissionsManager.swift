import AppKit
import ApplicationServices
import Foundation
import IOKit.hid

public struct PermissionStatus: Equatable {
    public let accessibilityGranted: Bool
    public let inputMonitoringGranted: Bool

    public var allHostPermissionsGranted: Bool {
        accessibilityGranted && inputMonitoringGranted
    }

    public var attachPermissionsGranted: Bool {
        accessibilityGranted
    }
}

public enum PermissionsManager {
    private static let kIOHIDRequestTypeListenEvent = IOHIDRequestType(1)
    private static let kIOHIDAccessTypeGranted = IOHIDAccessType(0)

    public static func currentStatus() -> PermissionStatus {
        PermissionStatus(
            accessibilityGranted: checkAccessibility(prompt: false),
            inputMonitoringGranted: checkInputMonitoring(prompt: false)
        )
    }

    @discardableResult
    public static func checkAccessibility(prompt: Bool) -> Bool {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [promptKey: prompt as CFBoolean] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    @discardableResult
    public static func checkInputMonitoring(prompt: Bool) -> Bool {
        let access = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        if access == kIOHIDAccessTypeGranted {
            return true
        }
        if prompt {
            return IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        }
        return false
    }

    public static func requestAndOpenAccessibility() {
        _ = checkAccessibility(prompt: true)
        openSystemSettings(
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        )
    }

    public static func requestAndOpenInputMonitoring() {
        _ = checkInputMonitoring(prompt: true)
        openSystemSettings(
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
        )
    }

    public static func revealCurrentAppInFinder() {
        let bundleURL = Bundle.main.bundleURL
        NSWorkspace.shared.activateFileViewerSelecting([bundleURL])
    }

    private static func openSystemSettings(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        NSWorkspace.shared.open(url)
    }
}
