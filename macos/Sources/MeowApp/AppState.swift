import AppKit
import Combine
import Foundation
import SwiftUI

@MainActor
public final class AppState: ObservableObject {
    @Published public var mode: OperatingMode = .host
    @Published public var permissions: PermissionStatus = PermissionsManager.currentStatus()
    @Published public var hostRunning: Bool = false
    @Published public var hostStatus: StatusPayload?
    @Published public var persistedHostState: PersistedHostState?
    @Published public var selectedCopySide: Side = .right

    @Published public var attachProfile: AttachProfile
    @Published public var attachRunning: Bool = false
    @Published public var attachConnected: Bool = false

    @Published public var statusBannerMessage: String?
    @Published public var errorMessage: String?
    @Published public var recentLogs: [String] = []
    @Published public var selectedWindowTab: WindowTab = .host
    @Published public var showingSwitchToAttachConfirm: Bool = false

    public var onOpenConfigWindow: ((WindowTab) -> Void)?

    private let processController = ProcessController()
    private var pollTimer: Timer?
    private let defaults = UserDefaults.standard

    private static let attachProfileKey = "sh.meow.app.attachProfile"
    private static let operatingModeKey = "sh.meow.app.operatingMode"

    public init() {
        if let savedModeRaw = defaults.string(forKey: Self.operatingModeKey),
           let savedMode = OperatingMode(rawValue: savedModeRaw) {
            self.mode = savedMode
        }

        if let data = defaults.data(forKey: Self.attachProfileKey),
           let decoded = try? JSONDecoder().decode(AttachProfile.self, from: data) {
            self.attachProfile = decoded
        } else {
            self.attachProfile = AttachProfile()
        }

        setupProcessCallbacks()
        refreshAll()
        startPolling()
    }

    private func setupProcessCallbacks() {
        processController.onLogLine = { [weak self] line in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.appendLog(line)
                if line.contains("Attached to host as") {
                    self.attachConnected = true
                    self.errorMessage = nil
                } else if line.contains("host denied attach") || line.contains("failed to connect") {
                    self.errorMessage = line
                }
            }
        }

        processController.onProcessExit = { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.appendLog("meow process exited with code \(status)")
                if self.attachRunning {
                    self.attachRunning = false
                    self.attachConnected = false
                }
                self.refreshHostStatus()
            }
        }
    }

    public func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAll()
            }
        }
    }

    public func refreshAll() {
        permissions = PermissionsManager.currentStatus()
        persistedHostState = MeowPaths.loadPersistedHostState()
        refreshHostStatus()
    }

    public func refreshHostStatus() {
        let socketURL = MeowPaths.socketURL()
        guard FileManager.default.fileExists(atPath: socketURL.path) else {
            hostRunning = false
            hostStatus = nil
            return
        }

        Task.detached {
            let response = try? IpcClient.send(.status)
            await MainActor.run { [weak self] in
                guard let self else { return }
                if let response, response.ok, let payload = response.status {
                    self.hostRunning = true
                    self.hostStatus = payload
                    if self.persistedHostState == nil {
                        self.persistedHostState = MeowPaths.loadPersistedHostState()
                    }
                    // Enforce mutual exclusivity if an external `meow host` was started
                    if self.mode != .host && !self.attachRunning {
                        self.mode = .host
                    }
                } else {
                    self.hostRunning = false
                    self.hostStatus = nil
                }
            }
        }
    }

    // MARK: - Exclusive Mode Switching

    public func requestModeSwitch(_ newMode: OperatingMode) {
        guard newMode != mode else { return }
        if mode == .host && newMode == .attach && hostRunning {
            showingSwitchToAttachConfirm = true
            return
        }
        selectMode(newMode)
    }

    public func confirmSwitchToAttach() {
        showingSwitchToAttachConfirm = false
        selectMode(.attach)
    }

    public func selectMode(_ newMode: OperatingMode) {
        guard newMode != mode else { return }
        errorMessage = nil
        statusBannerMessage = nil

        if newMode == .host && attachRunning {
            stopAttach()
        } else if newMode == .attach && hostRunning {
            stopHost()
        }

        mode = newMode
        defaults.set(newMode.rawValue, forKey: Self.operatingModeKey)
    }

    public func openConfigurationWindow(tab: WindowTab) {
        selectedWindowTab = tab
        onOpenConfigWindow?(tab)
    }

    // MARK: - Host Actions

    public func startHost(openPermissionsWindow: () -> Void) {
        permissions = PermissionsManager.currentStatus()
        guard permissions.allHostPermissionsGranted else {
            errorMessage = "Accessibility and Input Monitoring permissions are required for Host mode."
            selectedWindowTab = .permissions
            openPermissionsWindow()
            return
        }

        errorMessage = nil
        if attachRunning {
            stopAttach()
        }
        mode = .host
        defaults.set(OperatingMode.host.rawValue, forKey: Self.operatingModeKey)

        do {
            try processController.startLongRunning(arguments: ["host"])
            appendLog("Started `meow host`")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.refreshAll()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func stopHost() {
        errorMessage = nil
        Task.detached {
            _ = try? IpcClient.send(.stop)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.processController.stopRunningProcess()
                self.hostRunning = false
                self.hostStatus = nil
                self.appendLog("Stopped `meow host`")
            }
        }
    }

    public func switchTarget(_ target: ActiveTarget) {
        errorMessage = nil
        Task.detached {
            do {
                let response = try IpcClient.send(.switchTarget(target))
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    if response.ok {
                        self.hostStatus = response.status ?? self.hostStatus
                    } else {
                        self.errorMessage = response.message
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.errorMessage = error.localizedDescription
                }
            }
        }
    }

    public func setPointerMode(_ pointerMode: RemotePointerMode) {
        errorMessage = nil
        Task.detached {
            do {
                let response = try IpcClient.send(.pointerMode(pointerMode))
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    if response.ok {
                        self.hostStatus = response.status ?? self.hostStatus
                        self.persistedHostState = MeowPaths.loadPersistedHostState()
                    } else {
                        self.errorMessage = response.message
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.errorMessage = error.localizedDescription
                }
            }
        }
    }

    public func copyAttachCommand(for side: Side? = nil) {
        let targetSide = side ?? selectedCopySide
        if let side {
            selectedCopySide = side
        }
        let endpoint = hostStatus?.endpointId ?? persistedHostState?.endpointId
        let secret = persistedHostState?.attachSecret
        guard let endpoint, let secret, !endpoint.isEmpty, !secret.isEmpty else {
            errorMessage = "Host identity/secret not initialized yet. Start Host once first."
            return
        }
        let command = "meow attach \(endpoint) \(secret) --side \(targetSide.rawValue)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        showTransientBanner("Copied attach command for \(targetSide.label)")
    }

    public func rotateSecret() {
        guard !hostRunning else {
            errorMessage = "Stop the Host daemon before rotating the attach secret."
            return
        }
        do {
            let output = try ProcessController.runOneShot(arguments: ["rotate-secret"])
            appendLog(output)
            persistedHostState = MeowPaths.loadPersistedHostState()
            showTransientBanner("Attach secret rotated")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func resetIdentity() {
        guard !hostRunning else {
            errorMessage = "Stop the Host daemon before resetting host identity."
            return
        }
        do {
            let output = try ProcessController.runOneShot(arguments: ["reset-identity"])
            appendLog(output)
            persistedHostState = MeowPaths.loadPersistedHostState()
            showTransientBanner("Host identity reset")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Attach Actions

    public func saveAttachProfile(_ profile: AttachProfile) {
        attachProfile = profile
        if let encoded = try? JSONEncoder().encode(profile) {
            defaults.set(encoded, forKey: Self.attachProfileKey)
        }
    }

    public func parseAttachCommandFromClipboard() -> Bool {
        guard let raw = NSPasteboard.general.string(forType: .string),
              let parsed = AttachCommandParser.parse(raw) else {
            errorMessage = "Clipboard does not contain a valid `meow attach <id> <secret>` command."
            return false
        }

        var updated = attachProfile
        updated.hostId = parsed.hostId
        updated.secret = parsed.secret
        if let side = parsed.side {
            updated.side = side
        }
        saveAttachProfile(updated)
        errorMessage = nil
        showTransientBanner("Parsed Host ID & Secret from clipboard")
        return true
    }

    public func startAttach(openWindow: (WindowTab) -> Void) {
        permissions = PermissionsManager.currentStatus()
        guard permissions.attachPermissionsGranted else {
            errorMessage = "Accessibility permission is required to inject remote keyboard/mouse events."
            selectedWindowTab = .permissions
            openWindow(.permissions)
            return
        }

        guard attachProfile.isConfigured else {
            selectedWindowTab = .attach
            openWindow(.attach)
            return
        }

        errorMessage = nil
        if hostRunning {
            stopHost()
        }
        mode = .attach
        defaults.set(OperatingMode.attach.rawValue, forKey: Self.operatingModeKey)

        var args = [
            "attach",
            attachProfile.hostId.trimmingCharacters(in: .whitespacesAndNewlines),
            attachProfile.secret.trimmingCharacters(in: .whitespacesAndNewlines),
            "--side",
            attachProfile.side.rawValue
        ]
        if attachProfile.inputOverlay {
            args.append("--input-overlay")
            args.append("--input-overlay-position")
            args.append(attachProfile.overlayPosition.rawValue)
        }

        do {
            try processController.startLongRunning(arguments: args)
            attachRunning = true
            attachConnected = false
            appendLog("Starting `meow attach` as \(attachProfile.side.rawValue)...")
        } catch {
            attachRunning = false
            attachConnected = false
            errorMessage = error.localizedDescription
        }
    }

    public func stopAttach() {
        processController.stopRunningProcess()
        attachRunning = false
        attachConnected = false
        appendLog("Stopped `meow attach`")
    }

    public func shutdownAllOnTerminate() {
        pollTimer?.invalidate()
        if attachRunning {
            processController.stopRunningProcess()
        }
        if processController.isRunning {
            _ = try? IpcClient.send(.stop)
            processController.stopRunningProcess()
        }
    }

    // MARK: - Menu Bar Presentation Helpers

    public var menuBarSymbolName: String {
        if !permissions.accessibilityGranted || (mode == .host && !permissions.inputMonitoringGranted) {
            return "exclamationmark.triangle.fill"
        }
        switch mode {
        case .host:
            if hostRunning {
                return "cat.fill"
            }
            return "cat"
        case .attach:
            if attachConnected {
                return "link.circle.fill"
            } else if attachRunning {
                return "ellipsis.circle"
            }
            return "cat"
        }
    }

    public var menuBarTitleText: String {
        if !permissions.accessibilityGranted || (mode == .host && !permissions.inputMonitoringGranted) {
            return "!"
        }
        switch mode {
        case .host:
            guard hostRunning, let status = hostStatus else { return "" }
            if let side = status.active.side {
                return side.arrowSymbol
            }
            return status.attached.isEmpty ? "" : "•\(status.attached.count)"
        case .attach:
            if attachConnected {
                return attachProfile.side.arrowSymbol
            } else if attachRunning {
                return "…"
            }
            return ""
        }
    }

    private func appendLog(_ line: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let stamped = "[\(formatter.string(from: Date()))] \(line)"
        recentLogs.append(stamped)
        if recentLogs.count > 80 {
            recentLogs.removeFirst(recentLogs.count - 80)
        }
    }

    private func showTransientBanner(_ text: String) {
        statusBannerMessage = text
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if self?.statusBannerMessage == text {
                self?.statusBannerMessage = nil
            }
        }
    }
}
