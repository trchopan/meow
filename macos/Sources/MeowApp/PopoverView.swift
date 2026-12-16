import AppKit
import SwiftUI

public struct PopoverView: View {
    @ObservedObject var appState: AppState

    public init(appState: AppState) {
        self.appState = appState
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection

            if needsPermissionWarning {
                permissionWarningBanner
            }

            if let banner = appState.statusBannerMessage {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text(banner)
                        .font(.caption)
                        .foregroundColor(.primary)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.12))
                .cornerRadius(6)
            }

            if let error = appState.errorMessage {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .foregroundColor(.red)
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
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

            Divider()

            switch appState.mode {
            case .host:
                hostSection
            case .attach:
                attachSection
            }

            Divider()

            footerSection
        }
        .padding(14)
        .frame(width: 320)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            appState.refreshAll()
        }
        .alert("Stop Host Daemon?", isPresented: $appState.showingSwitchToAttachConfirm) {
            Button("Switch to Attach", role: .destructive) {
                appState.confirmSwitchToAttach()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Switching to Attach mode will terminate the running Host daemon and disconnect any attached peers.")
        }
    }

    private var needsPermissionWarning: Bool {
        switch appState.mode {
        case .host:
            return !appState.permissions.allHostPermissionsGranted
        case .attach:
            return !appState.permissions.attachPermissionsGranted
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if let customIcon = IconLoader.menuBarImage {
                    Image(nsImage: customIcon)
                        .foregroundColor(.accentColor)
                } else {
                    Image(systemName: "cat.fill")
                        .foregroundColor(.accentColor)
                }
                Text("Meow")
                    .font(.headline)
                Spacer()
                statusPill
            }

            Picker(
                "Mode",
                selection: Binding(
                    get: { appState.mode },
                    set: { appState.requestModeSwitch($0) }
                )
            ) {
                ForEach(OperatingMode.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    private var statusPill: some View {
        let (text, color): (String, Color) = {
            switch appState.mode {
            case .host:
                if appState.hostRunning {
                    let active = appState.hostStatus?.active.label ?? "Running"
                    return ("Host • \(active)", .green)
                }
                return ("Host Stopped", .secondary)
            case .attach:
                if appState.attachConnected {
                    return ("Attached • \(appState.attachProfile.side.label)", .green)
                } else if appState.attachRunning {
                    return ("Connecting…", .orange)
                }
                return ("Disconnected", .secondary)
            }
        }()

        return HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(text)
                .font(.caption)
                .fontWeight(.medium)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.14))
        .cornerRadius(10)
    }

    private var permissionWarningBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "shield.lefthalf.filled.trianglebadge.exclamationmark")
                .foregroundColor(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("macOS Permissions Needed")
                    .font(.caption)
                    .fontWeight(.semibold)
                Text(
                    appState.mode == .host
                        ? "Grant Accessibility & Input Monitoring"
                        : "Grant Accessibility to inject input"
                )
                .font(.caption2)
                .foregroundColor(.secondary)
            }
            Spacer()
            Button("Grant…") {
                appState.openConfigurationWindow(tab: .permissions)
            }
            .controlSize(.small)
        }
        .padding(8)
        .background(Color.orange.opacity(0.14))
        .cornerRadius(8)
    }

    // MARK: - Host Section

    private var hostSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Host Daemon")
                        .font(.subheadline)
                        .fontWeight(.medium)
                    if let endpoint = appState.hostStatus?.endpointId ?? appState.persistedHostState?.endpointId {
                        Text("ID: \(shortId(endpoint))")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    if let relay = appState.effectiveHostRelayUrl {
                        Text("Relay: \(RelayUrlValidator.displayHost(relay))")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer()
                Toggle(
                    "",
                    isOn: Binding(
                        get: { appState.hostRunning },
                        set: { shouldRun in
                            if shouldRun {
                                appState.startHost {
                                    appState.openConfigurationWindow(tab: .permissions)
                                }
                            } else {
                                appState.stopHost()
                            }
                        }
                    )
                )
                .toggleStyle(.switch)
                .labelsHidden()
            }

            if appState.hostRunning, let status = appState.hostStatus {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Active Target")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    HStack(spacing: 4) {
                        ForEach(ActiveTarget.allCases) { target in
                            let isAttached = target.side.map { status.attached.contains($0) } ?? true
                            let isSelected = status.active == target
                            Button {
                                appState.switchTarget(target)
                            } label: {
                                Text(target.label)
                                    .font(.caption)
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .tint(isSelected ? .accentColor : nil)
                            .disabled(!isAttached)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Pointer Mode")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Picker(
                        "Pointer Mode",
                        selection: Binding(
                            get: { status.pointerMode },
                            set: { appState.setPointerMode($0) }
                        )
                    ) {
                        ForEach(RemotePointerMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Connected Sides")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        HStack(spacing: 4) {
                            Circle()
                                .fill(status.pointerTapHealthy ? Color.green : Color.orange)
                                .frame(width: 6, height: 6)
                            Text(status.pointerTapHealthy ? "Tap Healthy" : "Tap Idle/Degraded")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }

                    if status.attached.isEmpty {
                        Text("No peers attached")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(.vertical, 2)
                    } else {
                        ForEach(status.attached) { side in
                            HStack {
                                Label(side.label, systemImage: side.systemImage)
                                    .font(.caption)
                                Spacer()
                                let path = status.connectionPath(for: side)
                                Text(path.label)
                                    .font(.caption2)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(
                                        (path == .direct ? Color.green : Color.blue).opacity(0.15)
                                    )
                                    .cornerRadius(4)
                            }
                        }
                    }
                }
            }

            Button {
                appState.openConfigurationWindow(tab: .host)
            } label: {
                Label("Host Setup & Attach Command…", systemImage: "terminal")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.small)
        }
    }

    // MARK: - Attach Section

    private var attachSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Client Attach")
                        .font(.subheadline)
                        .fontWeight(.medium)
                    if appState.attachProfile.isConfigured {
                        Text(
                            "Host: \(appState.attachProfile.shortHostId) • Side: \(appState.attachProfile.side.label)"
                        )
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        if let relay = appState.attachProfile.normalizedRelayUrl {
                            Text("Relay: \(RelayUrlValidator.displayHost(relay))")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    } else {
                        Text("No host configured yet")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                Spacer()
                Button(appState.attachRunning ? "Disconnect" : "Connect") {
                    if appState.attachRunning {
                        appState.stopAttach()
                    } else {
                        appState.startAttach { tab in
                            appState.openConfigurationWindow(tab: tab)
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(appState.attachRunning ? .red : .accentColor)
                .controlSize(.small)
            }

            HStack {
                Text("Side")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Picker(
                    "Side",
                    selection: Binding(
                        get: { appState.attachProfile.side },
                        set: { newSide in
                            var updated = appState.attachProfile
                            updated.side = newSide
                            appState.saveAttachProfile(updated)
                        }
                    )
                ) {
                    ForEach(Side.allCases) { side in
                        Text(side.label).tag(side)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 210)
                .disabled(appState.attachRunning)
            }

            HStack {
                Toggle(
                    "Input Overlay",
                    isOn: Binding(
                        get: { appState.attachProfile.inputOverlay },
                        set: { enabled in
                            var updated = appState.attachProfile
                            updated.inputOverlay = enabled
                            appState.saveAttachProfile(updated)
                        }
                    )
                )
                .font(.caption)
                .disabled(appState.attachRunning)

                Spacer()

                if appState.attachProfile.inputOverlay {
                    Picker(
                        "Position",
                        selection: Binding(
                            get: { appState.attachProfile.overlayPosition },
                            set: { pos in
                                var updated = appState.attachProfile
                                updated.overlayPosition = pos
                                appState.saveAttachProfile(updated)
                            }
                        )
                    ) {
                        ForEach(OverlayPosition.allCases) { pos in
                            Text(pos.label).tag(pos)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 115)
                    .disabled(appState.attachRunning)
                }
            }

            HStack(spacing: 6) {
                Button {
                    _ = appState.parseAttachCommandFromClipboard()
                } label: {
                    Label("Paste Command", systemImage: "doc.on.clipboard")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.small)
                .disabled(appState.attachRunning)

                Button {
                    appState.openConfigurationWindow(tab: .attach)
                } label: {
                    Label("Edit Host / Secret…", systemImage: "slider.horizontal.3")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.small)
            }
        }
    }

    // MARK: - Footer Section

    private var footerSection: some View {
        HStack {
            Button {
                appState.openConfigurationWindow(tab: .permissions)
            } label: {
                Label("Permissions & Logs…", systemImage: "gearshape")
            }
            .buttonStyle(.plain)
            .font(.caption)
            .foregroundColor(.secondary)

            Spacer()

            Button("Quit Meow") {
                appState.shutdownAllOnTerminate()
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.plain)
            .font(.caption)
            .foregroundColor(.secondary)
        }
    }

    private func shortId(_ id: String) -> String {
        guard id.count > 12 else { return id }
        return "\(id.prefix(6))…\(id.suffix(6))"
    }
}
