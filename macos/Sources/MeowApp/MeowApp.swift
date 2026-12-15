import AppKit
import Combine
import SwiftUI

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private struct StatusBarAppearance: Equatable {
        let usesCustomIcon: Bool
        let symbolName: String
        let title: String
    }

    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var configWindow: NSWindow?
    private let appState = AppState()
    private var cancellables = Set<AnyCancellable>()
    private var lastStatusBarAppearance: StatusBarAppearance?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // Keep Meow as a pure status-bar agent (never show a Dock icon)
        NSApp.setActivationPolicy(.accessory)

        setupPopover()
        setupStatusItem()
        bindStateUpdates()

        appState.onOpenConfigWindow = { [weak self] tab in
            self?.openConfigWindow(tab: tab)
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        appState.shutdownAllOnTerminate()
    }

    private func setupPopover() {
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(togglePopover(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        updateStatusBarButton()
    }

    private func bindStateUpdates() {
        appState.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateStatusBarButton()
            }
            .store(in: &cancellables)
    }

    private func updateStatusBarButton() {
        guard let button = statusItem?.button else { return }
        let customIcon = IconLoader.menuBarImage
        let appearance = StatusBarAppearance(
            usesCustomIcon: customIcon != nil,
            symbolName: appState.menuBarSymbolName,
            title: appState.menuBarTitleText
        )
        guard appearance != lastStatusBarAppearance else { return }

        let imageChanged = lastStatusBarAppearance?.usesCustomIcon != appearance.usesCustomIcon
            || (!appearance.usesCustomIcon && lastStatusBarAppearance?.symbolName != appearance.symbolName)
        lastStatusBarAppearance = appearance

        if imageChanged {
            if let customIcon {
                button.image = customIcon
            } else {
                let symbol = NSImage(
                    systemSymbolName: appearance.symbolName,
                    accessibilityDescription: "Meow"
                )
                symbol?.isTemplate = true
                button.image = symbol
            }
        }

        button.title = appearance.title.isEmpty ? "" : " \(appearance.title)"
        button.imagePosition = appearance.title.isEmpty ? .imageOnly : .imageLeading
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            appState.setPopoverVisible(true)
            appState.refreshAll(force: true)
            let hostingController = NSHostingController(rootView: PopoverView(appState: appState))
            hostingController.sizingOptions = [.preferredContentSize]
            popover.contentViewController = hostingController
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    public func popoverDidClose(_ notification: Notification) {
        popover.contentViewController = nil
        appState.setPopoverVisible(false)
    }

    private func openConfigWindow(tab: WindowTab) {
        appState.selectedWindowTab = tab
        if popover.isShown {
            popover.performClose(nil)
        }
        appState.setConfigWindowVisible(true)
        appState.refreshAll(force: true)

        if configWindow == nil {
            let view = ConfigWindowView(appState: appState) { [weak self] in
                self?.configWindow?.close()
            }
            let hostingController = NSHostingController(rootView: view)
            let window = NSWindow(contentViewController: hostingController)
            window.title = "Meow Configuration"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            configWindow = window
        }

        NSApp.setActivationPolicy(.accessory)
        configWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func windowWillClose(_ notification: Notification) {
        guard let closingWindow = notification.object as? NSWindow,
              closingWindow === configWindow else {
            return
        }
        closingWindow.contentViewController = nil
        closingWindow.delegate = nil
        configWindow = nil
        appState.setConfigWindowVisible(false)
    }
}

@main
@MainActor
public enum MeowMain {
    private static var retainedDelegate: AppDelegate?

    public static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        retainedDelegate = delegate
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
