import AppKit
import Combine
import Darwin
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
    @Published public var config: AppConfig

    public var hostRelayUrl: String {
        config.relay.url ?? ""
    }

    public var hostRelayToken: String {
        config.relay.token ?? ""
    }

    public var attachProfile: AttachProfile {
        get { config.attach }
        set { config.attach = newValue }
    }
    @Published public var attachRunning: Bool = false
    @Published public var attachConnected: Bool = false

    @Published public var statusBannerMessage: String?
    @Published public var errorMessage: String?
    @Published public var recentLogs: [String] = []
    @Published public var selectedWindowTab: WindowTab = .host
    @Published public var showingSwitchToAttachConfirm: Bool = false

    public var onOpenConfigWindow: ((WindowTab) -> Void)?

    private struct FileSignature: Equatable {
        let path: String
        let mtimeSec: Int
        let mtimeNsec: Int
        let fileSize: Int64
        let inode: UInt64
    }

    private let processController = ProcessController()
    private var pollTimer: Timer?
    private let defaults = UserDefaults.standard
    private var lastPermissionCheck: Date?
    private var cachedHostStateSignature: FileSignature?
    private var hasLoadedHostStateCache: Bool = false
    private var cachedConfigSignature: FileSignature?
    private var hasLoadedConfigCache: Bool = false
    private var isPopoverVisible: Bool = false
    private var isConfigWindowVisible: Bool = false
    private var isRefreshingHostStatus: Bool = false
    private var launchedHostRelayToken: String?

    private var isUIVisible: Bool {
        isPopoverVisible || isConfigWindowVisible
    }

    private static let operatingModeKey = "sh.meow.app.operatingMode"
    private static let backgroundPermissionRefreshInterval: TimeInterval = 30.0
    private static let logTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    public init() {
        if let savedModeRaw = defaults.string(forKey: Self.operatingModeKey),
           let savedMode = OperatingMode(rawValue: savedModeRaw) {
            self.mode = savedMode
        }

        self.config = MeowPaths.loadConfig()

        setupProcessCallbacks()
        refreshAll(force: true)
        startPolling()
    }

    public func setPopoverVisible(_ visible: Bool) {
        isPopoverVisible = visible
    }

    public func setConfigWindowVisible(_ visible: Bool) {
        isConfigWindowVisible = visible
    }

    private func setupProcessCallbacks() {
        processController.onLogLine = { [weak self] line in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.appendLog(line)
                if line.contains("Attached to host as") {
                    self.attachConnected = true
                    self.errorMessage = nil
                } else if line.contains("host denied attach")
                    || line.contains("failed to connect")
                    || line.contains("failed to create iroh endpoint")
                    || line.contains("invalid relay URL")
                    || line.contains("relay URL must") {
                    self.errorMessage = line
                }
            }
        }

        processController.onProcessExit = { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.appendLog("meow process exited with code \(status)")
                if !self.processController.isRunning {
                    if self.attachRunning {
                        self.attachRunning = false
                    }
                    if self.attachConnected {
                        self.attachConnected = false
                    }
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

    public func refreshAll(force: Bool = false) {
        refreshPermissionsIfNeeded(force: force)
        refreshPersistedHostState(force: force)
        refreshConfig(force: force)
        refreshHostStatus()
    }

    private func refreshPermissionsIfNeeded(force: Bool) {
        let now = Date()
        if !force && !isUIVisible,
           let lastCheck = lastPermissionCheck,
           now.timeIntervalSince(lastCheck) < Self.backgroundPermissionRefreshInterval {
            return
        }
        lastPermissionCheck = now
        let latest = PermissionsManager.currentStatus()
        if permissions != latest {
            permissions = latest
        }
    }

    private func refreshPersistedHostState(force: Bool) {
        let url = MeowPaths.hostStateURL()
        let signature = Self.fileSignature(for: url)
        if !force && hasLoadedHostStateCache && signature == cachedHostStateSignature {
            return
        }
        cachedHostStateSignature = signature
        hasLoadedHostStateCache = true

        let latest: PersistedHostState? = signature == nil ? nil : MeowPaths.loadPersistedHostState()
        if persistedHostState != latest {
            persistedHostState = latest
        }
    }

    private func refreshConfig(force: Bool) {
        let url = MeowPaths.configURL()
        let signature = Self.fileSignature(for: url)
        if !force && hasLoadedConfigCache && signature == cachedConfigSignature {
            return
        }
        cachedConfigSignature = signature
        hasLoadedConfigCache = true

        let latest = signature == nil ? AppConfig() : MeowPaths.loadConfig(at: url)
        if config != latest {
            config = latest
        }
    }

    private static func fileSignature(for url: URL) -> FileSignature? {
        var st = Darwin.stat()
        let result: Int32 = stat(url.path, &st)
        guard result == 0 else {
            return nil
        }
        return FileSignature(
            path: url.path,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            fileSize: st.st_size,
            inode: st.st_ino
        )
    }

    public func refreshHostStatus() {
        let socketURL = MeowPaths.socketURL()
        guard FileManager.default.fileExists(atPath: socketURL.path) else {
            if hostRunning {
                hostRunning = false
            }
            if hostStatus != nil {
                hostStatus = nil
            }
            return
        }

        guard !isRefreshingHostStatus else { return }
        isRefreshingHostStatus = true

        Task.detached {
            let response = try? IpcClient.send(.status)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isRefreshingHostStatus = false
                if let response, response.ok, let payload = response.status {
                    if !self.hostRunning {
                        self.hostRunning = true
                    }
                    if self.hostStatus != payload {
                        self.hostStatus = payload
                    }
                    if self.persistedHostState == nil {
                        self.refreshPersistedHostState(force: true)
                    }
                    // Enforce mutual exclusivity if an external `meow host` was started
                    if self.mode != .host && !self.attachRunning {
                        self.mode = .host
                    }
                } else {
                    if self.hostRunning {
                        self.hostRunning = false
                    }
                    if self.hostStatus != nil {
                        self.hostStatus = nil
                    }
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

    public var normalizedHostRelayUrl: String? {
        RelayUrlValidator.normalizedOptional(hostRelayUrl)
    }

    public var normalizedHostRelayToken: String? {
        RelayTokenValidator.normalizedOptional(hostRelayToken)
    }

    public var effectiveHostRelayUrl: String? {
        if hostRunning {
            return RelayUrlValidator.normalizedOptional(hostStatus?.relayUrl)
        }
        return normalizedHostRelayUrl
    }

    public var effectiveHostRelayAuthEnabled: Bool {
        if hostRunning {
            return hostStatus?.relayAuthEnabled ?? false
        }
        return normalizedHostRelayToken != nil
    }

    public var hostRelayRestartRequired: Bool {
        guard hostRunning else { return false }
        let activeUrl = RelayUrlValidator.normalizedOptional(hostStatus?.relayUrl) ?? ""
        let savedUrl = normalizedHostRelayUrl ?? ""
        if activeUrl != savedUrl {
            return true
        }
        let activeAuth = hostStatus?.relayAuthEnabled ?? false
        let savedAuth = normalizedHostRelayToken != nil
        if activeAuth != savedAuth {
            return true
        }
        if let launchedHostRelayToken, launchedHostRelayToken != (normalizedHostRelayToken ?? "") {
            return true
        }
        return false
    }

    @discardableResult
    public func saveConfig(_ updated: AppConfig) -> Bool {
        do {
            try MeowPaths.saveConfig(updated)
            config = updated
            cachedConfigSignature = Self.fileSignature(for: MeowPaths.configURL())
            hasLoadedConfigCache = true
            return true
        } catch {
            errorMessage = "Failed to save config.json: \(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    public func saveHostRelayConfig(url rawUrl: String, token rawToken: String) -> Bool {
        if let validationError = RelayUrlValidator.validate(rawUrl) {
            errorMessage = validationError
            return false
        }
        if let tokenError = RelayTokenValidator.validate(rawToken, relayUrl: rawUrl) {
            errorMessage = tokenError
            return false
        }
        let canonicalUrl = RelayUrlValidator.canonical(rawUrl)
        let canonicalToken = RelayTokenValidator.canonical(rawToken)
        var updated = config
        updated.relay.url = canonicalUrl.isEmpty ? nil : canonicalUrl
        updated.relay.token = canonicalToken.isEmpty ? nil : canonicalToken
        guard saveConfig(updated) else { return false }
        errorMessage = nil
        if hostRelayRestartRequired {
            showTransientBanner("Saved relay settings to config.json — restart Host daemon to apply")
        } else if canonicalUrl.isEmpty {
            showTransientBanner("Host relay reset to default public relays")
        } else if canonicalToken.isEmpty {
            showTransientBanner("Saved custom relay URL to config.json")
        } else {
            showTransientBanner("Saved custom relay URL and token to config.json")
        }
        return true
    }

    @discardableResult
    public func saveHostRelayUrl(_ raw: String) -> Bool {
        saveHostRelayConfig(url: raw, token: hostRelayToken)
    }

    public func startHost(openPermissionsWindow: () -> Void) {
        refreshPermissionsIfNeeded(force: true)
        guard permissions.allHostPermissionsGranted else {
            errorMessage = "Accessibility and Input Monitoring permissions are required for Host mode."
            selectedWindowTab = .permissions
            openPermissionsWindow()
            return
        }

        if let validationError = RelayUrlValidator.validate(hostRelayUrl) {
            errorMessage = validationError
            openConfigurationWindow(tab: .host)
            return
        }
        if let tokenError = RelayTokenValidator.validate(hostRelayToken, relayUrl: hostRelayUrl) {
            errorMessage = tokenError
            openConfigurationWindow(tab: .host)
            return
        }

        errorMessage = nil
        if attachRunning {
            stopAttach()
        }
        if mode != .host {
            mode = .host
        }
        defaults.set(OperatingMode.host.rawValue, forKey: Self.operatingModeKey)

        let args = MeowCliArguments.hostArguments()
        let token = normalizedHostRelayToken
        do {
            try processController.startLongRunning(arguments: args)
            launchedHostRelayToken = token ?? ""
            let authNote = token != nil ? " (with relay auth token)" : ""
            appendLog("Started `meow \(args.joined(separator: " "))`\(authNote)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.refreshAll(force: true)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func restartHost(openPermissionsWindow: @escaping () -> Void) {
        errorMessage = nil
        Task.detached {
            _ = try? IpcClient.send(.stop)
            try? await Task.sleep(nanoseconds: 250_000_000)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.processController.stopRunningProcess()
                self.hostRunning = false
                self.hostStatus = nil
                self.startHost(openPermissionsWindow: openPermissionsWindow)
            }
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
                        let updated = response.status ?? self.hostStatus
                        if self.hostStatus != updated {
                            self.hostStatus = updated
                        }
                        self.refreshPersistedHostState(force: true)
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
        let command = MeowCliArguments.attachCommandString(
            endpointId: endpoint,
            secret: secret,
            side: targetSide
        )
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
            refreshPersistedHostState(force: true)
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
            refreshPersistedHostState(force: true)
            showTransientBanner("Host identity reset")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Attach Actions

    public func saveAttachProfile(_ profile: AttachProfile) {
        var updated = config
        updated.attach = profile
        _ = saveConfig(updated)
    }

    public func saveAttachAndRelay(
        profile: AttachProfile,
        relayUrl rawUrl: String,
        relayToken rawToken: String
    ) -> Bool {
        if let validationError = RelayUrlValidator.validate(rawUrl) {
            errorMessage = validationError
            return false
        }
        if let tokenError = RelayTokenValidator.validate(rawToken, relayUrl: rawUrl) {
            errorMessage = tokenError
            return false
        }
        let canonicalUrl = RelayUrlValidator.canonical(rawUrl)
        let canonicalToken = RelayTokenValidator.canonical(rawToken)
        var updated = config
        updated.attach = profile
        updated.relay.url = canonicalUrl.isEmpty ? nil : canonicalUrl
        updated.relay.token = canonicalToken.isEmpty ? nil : canonicalToken
        guard saveConfig(updated) else { return false }
        errorMessage = nil
        return true
    }

    public func parseAttachCommandFromClipboard() -> Bool {
        guard let raw = NSPasteboard.general.string(forType: .string),
              let parsed = AttachCommandParser.parse(raw) else {
            errorMessage = "Clipboard does not contain a valid `meow attach <id> <secret>` command."
            return false
        }

        var updated = config
        updated.attach.hostId = parsed.hostId
        updated.attach.secret = parsed.secret
        if let side = parsed.side {
            updated.attach.side = side
        }
        if let relayUrl = parsed.relayUrl {
            if let validationError = RelayUrlValidator.validate(relayUrl) {
                errorMessage = validationError
                return false
            }
            updated.relay.url = RelayUrlValidator.canonical(relayUrl)
        }
        guard saveConfig(updated) else { return false }
        errorMessage = nil
        showTransientBanner(
            parsed.relayUrl != nil
                ? "Parsed Host ID, Secret & Relay URL from clipboard"
                : "Parsed Host ID & Secret from clipboard"
        )
        return true
    }

    public func startAttach(openWindow: (WindowTab) -> Void) {
        refreshPermissionsIfNeeded(force: true)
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

        if let validationError = RelayUrlValidator.validate(hostRelayUrl) {
            errorMessage = validationError
            selectedWindowTab = .attach
            openWindow(.attach)
            return
        }
        if let tokenError = RelayTokenValidator.validate(hostRelayToken, relayUrl: hostRelayUrl) {
            errorMessage = tokenError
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

        let args = MeowCliArguments.attachArguments(profile: attachProfile)
        let relayToken = normalizedHostRelayToken

        do {
            try processController.startLongRunning(arguments: args)
            attachRunning = true
            attachConnected = false
            let relayNote = normalizedHostRelayUrl.map { " via \($0)" } ?? ""
            let authNote = relayToken != nil ? " (with relay auth token)" : ""
            appendLog("Starting `meow attach` as \(attachProfile.side.rawValue)\(relayNote)\(authNote)...")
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
        let stamped = "[\(Self.logTimeFormatter.string(from: Date()))] \(line)"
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
