import AppKit
import SwiftUI

public struct ConfigWindowView: View {
    @ObservedObject var appState: AppState
    public var onClose: (() -> Void)?

    @State private var draftHostRelayUrl: String = ""
    @State private var draftHostRelayToken: String = ""
    @State private var draftHostId: String = ""
    @State private var draftSecret: String = ""
    @State private var draftSide: Side = .right
    @State private var draftRelayUrl: String = ""
    @State private var draftRelayToken: String = ""
    @State private var draftOverlay: Bool = false
    @State private var draftOverlayPosition: OverlayPosition = .topRight
    @State private var showingResetIdentityConfirm: Bool = false

    public init(appState: AppState, onClose: (() -> Void)? = nil) {
        self.appState = appState
        self.onClose = onClose
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Section", selection: $appState.selectedWindowTab) {
                Text("Host Setup").tag(WindowTab.host)
                Text("Attach Connection").tag(WindowTab.attach)
                Text("Permissions & Logs").tag(WindowTab.permissions)
            }
            .pickerStyle(.segmented)

            if let banner = appState.statusBannerMessage {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text(banner)
                        .font(.caption)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.12))
                .cornerRadius(6)
            }

            if let error = appState.errorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .foregroundColor(.red)
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                    Spacer()
                    Button {
                        appState.errorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                    }
                    .buttonStyle(.plain)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.12))
                .cornerRadius(6)
            }

            switch appState.selectedWindowTab {
            case .host:
                hostSetupView
            case .attach:
                attachFormView
            case .permissions:
                permissionsAndLogsView
            }
        }
        .padding(18)
        .frame(width: 520, height: 590)
        .onAppear {
            loadDraftFromState()
            appState.refreshAll()
            NSApp.setActivationPolicy(.accessory)
        }
        .onChange(of: appState.config) { _ in
            loadDraftFromState()
        }
        .alert("Reset Host Identity?", isPresented: $showingResetIdentityConfirm) {
            Button("Reset Identity", role: .destructive) {
                appState.resetIdentity()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes your persistent host key and secret. The next time you start Host mode, a new Host Endpoint ID and Secret will be generated.")
        }
    }

    private func loadDraftFromState() {
        draftHostRelayUrl = appState.hostRelayUrl
        draftHostRelayToken = appState.hostRelayToken
        loadAttachDraftFromState()
    }

    private func loadAttachDraftFromState() {
        draftHostId = appState.config.attach.hostId
        draftSecret = appState.config.attach.secret
        draftSide = appState.config.attach.side
        draftRelayUrl = appState.hostRelayUrl
        draftRelayToken = appState.hostRelayToken
        draftOverlay = appState.config.attach.inputOverlay
        draftOverlayPosition = appState.config.attach.overlayPosition
    }

    // MARK: - Shared Side Selector

    private func sideSelectorRow(title: String, selection: Binding<Side>) -> some View {
        Picker(title, selection: selection) {
            ForEach(Side.allCases) { side in
                Text(side.label).tag(side)
            }
        }
        .pickerStyle(.segmented)
    }

    // MARK: - Host Setup Tab

    private var hostRelayDraftError: String? {
        RelayUrlValidator.validate(draftHostRelayUrl)
            ?? RelayTokenValidator.validate(draftHostRelayToken, relayUrl: draftHostRelayUrl)
    }

    private var hostRelayDraftChanged: Bool {
        RelayUrlValidator.canonical(draftHostRelayUrl) != RelayUrlValidator.canonical(appState.hostRelayUrl)
            || RelayTokenValidator.canonical(draftHostRelayToken) != RelayTokenValidator.canonical(appState.hostRelayToken)
    }

    private var hostSetupView: some View {
        let endpoint = appState.hostStatus?.endpointId ?? appState.persistedHostState?.endpointId ?? ""
        let secret = appState.persistedHostState?.attachSecret ?? ""
        let commandPreview = (!endpoint.isEmpty && !secret.isEmpty)
            ? MeowCliArguments.attachCommandString(
                endpointId: endpoint,
                secret: secret,
                side: appState.selectedCopySide
            )
            : "Start Host daemon once to generate your Host Endpoint ID and Attach Secret."

        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Share Host Connection Command")
                    .font(.headline)
                Text("Select which side the remote machine sits on relative to this Mac, then copy the `meow attach` command.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Form {
                LabeledContent("Host Endpoint ID:") {
                    Text(endpoint.isEmpty ? "Not initialized" : endpoint)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(endpoint.isEmpty ? .secondary : .primary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                LabeledContent("Attach Secret:") {
                    Text(secret.isEmpty ? "Not initialized" : secret)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(secret.isEmpty ? .secondary : .primary)
                        .textSelection(.enabled)
                }

                sideSelectorRow(title: "Remote Side:", selection: $appState.selectedCopySide)

                LabeledContent("Custom Relay URL:") {
                    VStack(alignment: .leading, spacing: 4) {
                        TextField(
                            "",
                            text: $draftHostRelayUrl,
                            prompt: Text("https://relay.example.com (blank = default)")
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))
                    }
                }

                LabeledContent("Relay Token:") {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            SecureField(
                                "",
                                text: $draftHostRelayToken,
                                prompt: Text("Optional bearer token (not copied)")
                            )
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.caption, design: .monospaced))

                            Button("Save") {
                                _ = appState.saveHostRelayConfig(
                                    url: draftHostRelayUrl,
                                    token: draftHostRelayToken
                                )
                            }
                            .controlSize(.small)
                            .disabled(hostRelayDraftError != nil || !hostRelayDraftChanged)

                            if appState.hostRunning && (hostRelayDraftChanged || appState.hostRelayRestartRequired) {
                                Button(hostRelayDraftChanged ? "Save & Restart" : "Restart Host") {
                                    if appState.saveHostRelayConfig(
                                        url: draftHostRelayUrl,
                                        token: draftHostRelayToken
                                    ) {
                                        appState.restartHost {
                                            appState.selectedWindowTab = .permissions
                                        }
                                    }
                                }
                                .controlSize(.small)
                                .disabled(hostRelayDraftError != nil)
                            }
                        }

                        if let err = hostRelayDraftError {
                            Text(err)
                                .font(.caption2)
                                .foregroundColor(.red)
                        } else if appState.hostRelayRestartRequired {
                            Text("Restart Host daemon to apply the saved relay settings. Host ID and secret stay unchanged.")
                                .font(.caption2)
                                .foregroundColor(.orange)
                        } else {
                            Text("Optional. Saved to shared config.json (override with MEOW_RELAY_URL / MEOW_RELAY_TOKEN). dns.iroh.link is still used for discovery.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Command Preview")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Text(commandPreview)
                    .font(.system(size: 11, design: .monospaced))
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(NSColor.textBackgroundColor))
                    .cornerRadius(6)
                    .textSelection(.enabled)

                HStack {
                    Spacer()
                    Button {
                        appState.copyAttachCommand(for: appState.selectedCopySide)
                    } label: {
                        Label("Copy `meow attach` Command", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(endpoint.isEmpty || secret.isEmpty)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Identity & Secret Management")
                        .font(.subheadline)
                        .fontWeight(.medium)
                    Spacer()
                    if appState.hostRunning {
                        Text("Stop Host daemon first to modify")
                            .font(.caption2)
                            .foregroundColor(.orange)
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        appState.rotateSecret()
                    } label: {
                        Label("Rotate Attach Secret", systemImage: "key.horizontal")
                    }
                    .disabled(appState.hostRunning)

                    Button(role: .destructive) {
                        showingResetIdentityConfirm = true
                    } label: {
                        Label("Reset Host Identity…", systemImage: "trash")
                    }
                    .disabled(appState.hostRunning)

                    Spacer()

                    Button("Close") {
                        closeWindow()
                    }
                }
            }

            Spacer(minLength: 0)
        }
    }

    // MARK: - Attach Connection Tab

    private var attachFormView: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Configure Remote Host Connection")
                        .font(.headline)
                    Text("Paste a full `meow attach <id> <secret> --side <side>` command or enter details manually.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button {
                    if appState.parseAttachCommandFromClipboard() {
                        loadDraftFromState()
                    }
                } label: {
                    Label("Paste `meow attach` Command", systemImage: "doc.on.clipboard")
                }
            }

            Form {
                TextField("Host Endpoint ID:", text: $draftHostId)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))

                SecureField("Attach Secret:", text: $draftSecret)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))

                sideSelectorRow(title: "Relative Side:", selection: $draftSide)

                LabeledContent("Custom Relay URL:") {
                    VStack(alignment: .leading, spacing: 4) {
                        TextField(
                            "",
                            text: $draftRelayUrl,
                            prompt: Text("https://relay.example.com (blank = default)")
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))

                        if let err = RelayUrlValidator.validate(draftRelayUrl) {
                            Text(err)
                                .font(.caption2)
                                .foregroundColor(.red)
                        } else {
                            Text("Optional. Must match the host relay when direct P2P is unavailable; dns.iroh.link is still used for discovery.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                }

                LabeledContent("Relay Token:") {
                    VStack(alignment: .leading, spacing: 4) {
                        SecureField(
                            "",
                            text: $draftRelayToken,
                            prompt: Text("Optional bearer token (shared config.json)")
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))

                        if let err = RelayTokenValidator.validate(draftRelayToken, relayUrl: draftRelayUrl) {
                            Text(err)
                                .font(.caption2)
                                .foregroundColor(.red)
                        }
                    }
                }

                Toggle("Show Input Overlay on Remote Screen", isOn: $draftOverlay)

                if draftOverlay {
                    Picker("Overlay Position:", selection: $draftOverlayPosition) {
                        ForEach(OverlayPosition.allCases) { pos in
                            Text(pos.label).tag(pos)
                        }
                    }
                }
            }

            Spacer()

            HStack {
                Button("Close") {
                    closeWindow()
                }

                Spacer()

                Button("Save Profile") {
                    saveDraft()
                }
                .disabled(!isDraftValid)

                Button("Save & Connect") {
                    saveDraft()
                    appState.startAttach { _ in }
                    closeWindow()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!isDraftValid)
            }
        }
    }

    private var attachRelayDraftError: String? {
        RelayUrlValidator.validate(draftRelayUrl)
            ?? RelayTokenValidator.validate(draftRelayToken, relayUrl: draftRelayUrl)
    }

    private var isDraftValid: Bool {
        !draftHostId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !draftSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && attachRelayDraftError == nil
    }

    private func saveDraft() {
        let profile = AttachProfile(
            hostId: draftHostId.trimmingCharacters(in: .whitespacesAndNewlines),
            secret: draftSecret.trimmingCharacters(in: .whitespacesAndNewlines),
            side: draftSide,
            inputOverlay: draftOverlay,
            overlayPosition: draftOverlayPosition,
            inputOverlayIdleMs: appState.config.attach.inputOverlayIdleMs
        )
        _ = appState.saveAttachAndRelay(
            profile: profile,
            relayUrl: draftRelayUrl,
            relayToken: draftRelayToken
        )
    }

    // MARK: - Permissions & Logs Tab

    private var permissionsAndLogsView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("macOS Privacy & Security Permissions")
                .font(.headline)

            Text("Meow embeds its own `meow` binary inside `Meow.app`. Granting permissions to `Meow.app` enables global shortcut capture, cursor control, and remote event injection.")
                .font(.caption)
                .foregroundColor(.secondary)

            VStack(spacing: 8) {
                permissionRow(
                    title: "Accessibility (Required for Host & Attach)",
                    subtitle: "Allows locking/warping pointer on Host and injecting mouse/keyboard on Attach.",
                    granted: appState.permissions.accessibilityGranted,
                    actionTitle: "Grant Accessibility…"
                ) {
                    PermissionsManager.requestAndOpenAccessibility()
                }

                permissionRow(
                    title: "Input Monitoring (Required for Host)",
                    subtitle: "Allows capturing relative mouse deltas and global keyboard events.",
                    granted: appState.permissions.inputMonitoringGranted,
                    actionTitle: "Grant Input Monitoring…"
                ) {
                    PermissionsManager.requestAndOpenInputMonitoring()
                }
            }

            HStack {
                Button {
                    PermissionsManager.revealCurrentAppInFinder()
                } label: {
                    Label("Reveal Meow.app in Finder", systemImage: "folder")
                }
                .controlSize(.small)

                Button {
                    appState.refreshAll(force: true)
                } label: {
                    Label("Re-check Permissions", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)

                Spacer()
            }

            Divider()

            HStack {
                Text("Recent Process Output")
                    .font(.subheadline)
                    .fontWeight(.medium)
                Spacer()
                Button("Clear") {
                    appState.recentLogs.removeAll()
                }
                .controlSize(.mini)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    if appState.recentLogs.isEmpty {
                        Text("No logs yet.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(Array(appState.recentLogs.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                    }
                }
                .padding(8)
            }
            .background(Color(NSColor.textBackgroundColor))
            .cornerRadius(6)
        }
    }

    private func permissionRow(
        title: String,
        subtitle: String,
        granted: Bool,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundColor(granted ? .green : .orange)
                .font(.title3)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline)
                    .fontWeight(.medium)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            Spacer()

            if granted {
                Text("Granted")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(.green)
            } else {
                Button(actionTitle, action: action)
                    .controlSize(.small)
            }
        }
        .padding(10)
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }

    private func closeWindow() {
        if let onClose {
            onClose()
        } else {
            NSApp.keyWindow?.close()
        }
    }
}
