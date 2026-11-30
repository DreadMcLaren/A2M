import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        DeviceStore.shared.start()
        USBPhoneDetector.shared.start()
        Task { @MainActor in
            await MirrorSession.removeLeftoverTunnels() // from a previous run that crashed or was force-quit
            // `A2M -mirror <serial>` opens a mirror window straight away (handy for scripts and Shortcuts).
            if let serial = UserDefaults.standard.string(forKey: "mirror") {
                MirrorManager.shared.open(AndroidDevice(serial: serial, state: .device, model: serial))
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MirrorManager.shared.stopAll()
        DeviceStore.shared.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Clicking the Dock icon with no windows open brings back the device list.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { AppActions.openDevices?() }
        return true
    }
}

/// Bridges SwiftUI's window-opening action to AppKit callers.
enum AppActions {
    static var openDevices: (() -> Void)?
}

@main
struct A2MApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        Pref.registerDefaults()
    }

    var body: some Scene {
        Window("Devices", id: "devices") {
            RootView()
                .environment(DeviceStore.shared)
                .environment(MirrorManager.shared)
                .background(OpenWindowBridge())
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 820, height: 600)
        .commands { DeviceCommands() }

        Window("Add Device", id: AddDeviceSheet.windowID) {
            AddDeviceSheet()
                .environment(DeviceStore.shared)
                .environment(MirrorManager.shared)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1040, height: 800)
        .defaultPosition(.center)
        .restorationBehavior(.disabled) // opens when asked, not by itself at the next launch

        Settings {
            SettingsView()
        }
    }
}

private struct OpenWindowBridge: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear.onAppear {
            let open = openWindow
            AppActions.openDevices = { open(id: "devices") }
        }
    }
}

struct DeviceCommands: Commands {
    private var manager = MirrorManager.shared
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {}
        CommandGroup(after: .appSettings) {
            Button("Setup Assistant…") {
                UserDefaults.standard.set(false, forKey: Pref.onboardingComplete)
                openWindow(id: "devices")
            }
        }
        CommandGroup(before: .windowList) {
            Button("Devices") { openWindow(id: "devices") }
                .keyboardShortcut("0")
            Divider()
        }
        CommandMenu("Device") {
            let s = manager.keySession
            let live = s?.phase == .running
            Group {
                Button("Back") { s?.back() }.keyboardShortcut("b")
                Button("Home") { s?.home() }.keyboardShortcut("1")
                Button("Recent Apps") { s?.recents() }.keyboardShortcut("2")
                Divider()
                Button("Notifications") { s?.showNotifications() }.keyboardShortcut("n")
                Button("Quick Settings") { s?.showQuickSettings() }.keyboardShortcut("n", modifiers: [.command, .shift])
                Divider()
                Button("Volume Up") { s?.volumeUp() }.keyboardShortcut(.upArrow)
                Button("Volume Down") { s?.volumeDown() }.keyboardShortcut(.downArrow)
                Button(s?.rotateTitle ?? "Rotate") { s?.rotate() }.keyboardShortcut("r")
                    .disabled(s?.isDesktop == true)
                Divider()
                Button("Take Screenshot") { if let s { Task { await s.takeScreenshot() } } }.keyboardShortcut("s")
                Button("Send Files…") { manager.keyController?.chooseFilesToSend() }.keyboardShortcut("u")
                Divider()
                Button(s?.screenOff == true ? "Turn Device Screen On" : "Turn Device Screen Off") { s?.toggleScreen() }
                    .keyboardShortcut("o")
                    .disabled(s?.isDesktop == true)
                Button("Power Button") { s?.powerButton() }.keyboardShortcut("l")
            }
            .disabled(!live)
            Divider()
            Group {
                ForEach(ScreenChoice.allCases) { choice in
                    Toggle(choice == .automatic ? "Follow Device Fold" : "Use \(choice.title)",
                           isOn: Binding(get: { s?.screenChoice == choice },
                                         set: { on in if on, let s { Task { await s.setScreen(choice) } } }))
                        .keyboardShortcut(choice == .outer ? "o" : choice == .inner ? "i" : "f",
                                          modifiers: [.command, .option])
                }
            }
            .disabled(!live || s?.foldInfo == nil || s?.isDesktop == true)
            Divider()
            let desktopDevice = s.flatMap { DeviceStore.shared.device(withID: $0.deviceID) }
            Button(desktopDevice?.desktopKind?.openTitle ?? "Open Samsung DeX") {
                if let desktopDevice { manager.openDesktop(desktopDevice) }
            }
            .keyboardShortcut("e", modifiers: [.command, .option])
            .disabled(desktopDevice?.desktopKind == nil || s?.isDesktop == true)
            Divider()
            Button("Reconnect") { s?.start() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(s == nil)
            Button("Disconnect") { manager.keyController?.disconnect() }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(manager.keyController == nil)
            Button(manager.keyController?.isPinned == true ? "Don't Keep on Top" : "Keep on Top") {
                if let c = manager.keyController { c.isPinned.toggle() }
            }
            .keyboardShortcut("t", modifiers: [.command, .option])
            .disabled(manager.keyController == nil)
            .id(manager.pinRevision)
        }
    }
}
