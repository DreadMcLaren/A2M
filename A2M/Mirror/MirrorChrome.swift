import AppKit
import SwiftUI

/// Slim title strip above the mirrored screen: device name, navigation and a menu of extras.
struct MirrorTitleBar: View {
    var session: MirrorSession
    weak var controller: MirrorWindowController?
    /// Narrow windows show the foldable control as an icon, so the device name stays readable.
    @State private var compact = false

    var body: some View {
        HStack(spacing: 2) {
            Color.clear.frame(width: 76)
            Text(session.windowTitle)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1) // the name keeps its space; the screen control shrinks to an icon first
                .foregroundStyle(.white.opacity(0.9))
            if session.screenOff {
                Image(systemName: "moon.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.white.opacity(0.5))
                    .help("Device screen is off")
            }
            Spacer(minLength: 6)
            if !session.isDesktop && session.deviceLocked && session.unlockPanelDismissed {
                // Clearly visible way back to the unlock panel while the phone is locked.
                Button { session.unlockPanelDismissed = false } label: {
                    Group {
                        if compact { Image(systemName: "lock.fill") } else { Label("Unlock", systemImage: "lock.fill") }
                    }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, compact ? 7 : 9)
                        .frame(height: 22)
                        .background(Capsule().fill(Color.orange))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help("The \(session.noun) is locked — click to unlock it from your Mac")
                .accessibilityLabel("Unlock the \(session.noun) from your Mac")
                .padding(.trailing, 4)
            }
            if !session.isDesktop && session.foldInfo != nil {
                screenMenu
            }
            ChromeButton(symbol: "chevron.backward", help: "Back  ⌘B") { session.back() }
            ChromeButton(symbol: "circle", help: "Home  ⌘1") { session.home() }
            ChromeButton(symbol: "square.on.square", help: "Recent Apps  ⌘2") { session.recents() }
            moreMenu
        }
        .padding(.trailing, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: Bool.self) { $0.size.width < 380 } action: { compact = $0 }
        .background(WindowDragArea())
        .background(Color(white: 0.07))
        .disabled(session.phase != .running)
    }

    /// Outer / inner screen picker, shown only for foldables.
    private var screenMenu: some View {
        Menu {
            if let panel = session.activePanel {
                Text("Showing the \(panel == .outer ? "outer" : "inner") screen")
            }
            Picker("Screen", selection: Binding(get: { session.screenChoice },
                                                set: { choice in Task { await session.setScreen(choice) } })) {
                ForEach(ScreenChoice.allCases) { choice in
                    Label(choice == .automatic ? "Follow Device Fold" : choice.title, systemImage: choice.symbol).tag(choice)
                }
            }
            .pickerStyle(.inline)
        } label: {
            // Shows which screen is live ("Outer"/"Inner"); falls back to the icon when the window is narrow.
            let shown = session.activePanel ?? (session.screenChoice == .automatic ? nil : session.screenChoice)
            Group {
                if !compact {
                HStack(spacing: 4) {
                    Image(systemName: (shown ?? .automatic).symbol)
                        .contentTransition(.symbolEffect(.replace))
                    Text(shown?.shortTitle ?? "Screen")
                        .contentTransition(.opacity)
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).opacity(0.6)
                }
                .font(.system(size: 11, weight: .semibold))
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(Capsule().fill(.white.opacity(0.1)))
                } else {
                Image(systemName: (shown ?? .automatic).symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 26, height: 24)
                }
            }
            .contentShape(Rectangle())
            .animation(.spring(duration: 0.3), value: shown)
        }
        .menuStyle(.button)
        .buttonStyle(ChromeButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help(session.screenChoice == .automatic
              ? "Foldable: following the device's fold. Click to pick the outer or inner screen."
              : "Foldable: mirroring the \(session.screenChoice == .outer ? "outer" : "inner") screen")
        .accessibilityLabel(Text("Foldable screen"))
    }

    /// The phone as A2M knows it (for opening its desktop or phone window from here).
    private var device: AndroidDevice? { DeviceStore.shared.device(withID: session.deviceID) }

    @ViewBuilder
    private var moreMenu: some View {
        if session.isDesktop { desktopMenu } else { phoneMenu }
    }

    /// The desktop window's menu: what applies to a desktop (no rotate, screen picker or Back-style extras).
    private var desktopMenu: some View {
        Menu {
            Section {
                Button("Volume Up", systemImage: "speaker.plus") { session.volumeUp() }
                Button("Volume Down", systemImage: "speaker.minus") { session.volumeDown() }
                if session.hasAudio {
                    Toggle(isOn: Binding(get: { session.muted }, set: { session.muted = $0 })) {
                        Label("Mute on Mac", systemImage: "speaker.slash")
                    }
                }
            }
            Section {
                Button("Take Screenshot", systemImage: "camera.viewfinder") { Task { await session.takeScreenshot() } }
                Button("Send Files or Install APK…", systemImage: "square.and.arrow.up") { controller?.chooseFilesToSend() }
            }
            Section {
                if let device {
                    Button("Show \(session.isTablet ? "Tablet" : "Phone") Window", systemImage: session.nounSymbol) { MirrorManager.shared.open(device) }
                }
                Toggle(isOn: Binding(get: { controller?.isPinned ?? false }, set: { controller?.isPinned = $0 })) {
                    Label("Keep on Top", systemImage: "pin")
                }
                Button("Reconnect", systemImage: "arrow.clockwise") { session.start() }
                Button("Close \(session.desktop?.title ?? "Desktop")", systemImage: "xmark.circle") { controller?.window?.close() }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(ChromeButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More")
    }

    private var phoneMenu: some View {
        Menu {
            if let device, let kind = device.desktopKind {
                Section {
                    Button(kind.openTitle, systemImage: kind.symbol) { MirrorManager.shared.openDesktop(device) }
                }
            }
            Section {
                Button("Volume Up", systemImage: "speaker.plus") { session.volumeUp() }
                Button("Volume Down", systemImage: "speaker.minus") { session.volumeDown() }
                if session.hasAudio {
                    Toggle(isOn: Binding(get: { session.muted }, set: { session.muted = $0 })) {
                        Label("Mute on Mac", systemImage: "speaker.slash")
                    }
                }
            }
            Section {
                Button("Notifications", systemImage: "bell") { session.showNotifications() }
                Button("Quick Settings", systemImage: "switch.2") { session.showQuickSettings() }
                Button(session.rotateTitle, systemImage: session.rotateSymbol) { session.rotate() }
            }
            if session.displays.count > 1 {
                Picker(selection: Binding(get: { session.displayId }, set: { session.selectDisplay($0) })) {
                    ForEach(session.displays) { Text($0.label).tag($0.id) }
                } label: {
                    Label("Display", systemImage: "display.2")
                }
                .pickerStyle(.menu)
            }
            Section {
                Button("Take Screenshot", systemImage: "camera.viewfinder") { Task { await session.takeScreenshot() } }
                Button("Send Files or Install APK…", systemImage: "square.and.arrow.up") { controller?.chooseFilesToSend() }
            }
            Section {
                Button(session.screenOff ? "Turn Device Screen On" : "Turn Device Screen Off",
                       systemImage: session.screenOff ? "sun.max" : "moon") { session.toggleScreen() }
                Button("Power Button", systemImage: "power") { session.powerButton() }
            }
            Section {
                Toggle(isOn: Binding(get: { controller?.isPinned ?? false }, set: { controller?.isPinned = $0 })) {
                    Label("Keep on Top", systemImage: "pin")
                }
                Button("Reconnect", systemImage: "arrow.clockwise") { session.start() }
                Button("Disconnect", systemImage: "xmark.circle") { controller?.disconnect() }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(ChromeButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More")
    }
}

struct ChromeButton: View {
    let symbol: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(ChromeButtonStyle())
        .focusable(false)
        .help(help)
        .accessibilityLabel(Text(help.components(separatedBy: "  ").first ?? help))
    }
}

struct ChromeButtonStyle: ButtonStyle {
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white.opacity(isEnabled ? (hovering ? 1 : 0.75) : 0.3))
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(.white.opacity(configuration.isPressed ? 0.2 : hovering ? 0.1 : 0))
            )
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.spring(duration: 0.2), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.15), value: hovering)
            .onHover { hovering = $0 }
    }
}

/// Lets the empty parts of the title strip drag the window.
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                // Honour the system "double-click a window's title bar to" preference.
                let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize"
                if action == "Minimize" { window?.performMiniaturize(nil) } else if action != "None" { window?.performZoom(nil) }
            } else {
                window?.performDrag(with: event)
            }
        }
    }

    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Status (connecting / failed), drop target and toasts layered over the video.
struct MirrorOverlay: View {
    var session: MirrorSession

    var body: some View {
        ZStack {
            switch session.phase {
            case .connecting(let message):
                StatusCard {
                    ProgressView()
                        .controlSize(.large)
                        .tint(.white)
                    Text(message)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                }
                .transition(.opacity)
            case .failed(let message):
                StatusCard {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 34))
                        .symbolRenderingMode(.multicolor)
                    Text(session.lostConnection ? "Connection to \(session.title) lost"
                         : session.desktop.map { "Couldn't open \($0.title) on \(session.title)" } ?? "Couldn't mirror \(session.title)")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.65))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Try Again") { session.start() }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                        .padding(.top, 6)
                    if session.lostConnection {
                        Label("A2M reconnects automatically when the device is back.", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }
                .transition(.opacity)
            case .running, .stopped:
                EmptyView()
            }

            if session.isDropTargeted {
                ZStack {
                    Color.black.opacity(0.55)
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(style: StrokeStyle(lineWidth: 2.5, dash: [9, 7]))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(18)
                    VStack(spacing: 10) {
                        Image(systemName: "tray.and.arrow.down.fill")
                            .font(.system(size: 38))
                        Text("Drop to send")
                            .font(.title3.weight(.semibold))
                        Text("APKs are installed.\nOther files go to Downloads.")
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.7))
                            .multilineTextAlignment(.center)
                    }
                    .foregroundStyle(.white)
                }
                .transition(.opacity)
            }

            if session.showsUnlockPanel {
                Group {
                    if session.isDesktop { DesktopLockedPanel(session: session) } else { UnlockPanel(session: session) }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.97)))
            }

            if session.phase == .running && session.deviceAsleep && !session.deviceLocked && session.toast == nil {
                VStack {
                    Spacer()
                    Label("\(session.isTablet ? "Tablet" : "Phone") is asleep — click or press a key to wake it", systemImage: "moon.zzz.fill")
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .glassEffect(.regular, in: .capsule)
                        .environment(\.colorScheme, .dark)
                        .padding(.bottom, 28)
                        .padding(.horizontal, 16)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if let toast = session.toast {
                VStack {
                    Spacer()
                    HStack(spacing: 8) {
                        if toast.persistent {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: toast.symbol)
                        }
                        Text(toast.message)
                            .lineLimit(5)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect(.regular, in: .capsule)
                    .environment(\.colorScheme, .dark)
                    .padding(.bottom, 28)
                    .padding(.horizontal, 16)
                }
                .id(toast.id)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.spring(duration: 0.35), value: session.phase)
        .animation(.spring(duration: 0.35), value: session.toast)
        .animation(.easeOut(duration: 0.15), value: session.isDropTargeted)
        .animation(.spring(duration: 0.35), value: session.deviceAsleep)
        .animation(.spring(duration: 0.35), value: session.showsUnlockPanel)
    }
}

/// A desktop window while the phone is locked: unlocking happens in the phone window (whose unlock panel
/// types the PIN for you) or on the phone itself; the desktop carries on once it's unlocked.
struct DesktopLockedPanel: View {
    var session: MirrorSession

    var body: some View {
        ZStack {
            Color.black.opacity(0.72)
            VStack(spacing: 14) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.white.opacity(0.9))
                Text("\(session.title) is locked")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text("Unlock it to use \(session.desktop?.title ?? "the desktop"). You can unlock it from the \(session.noun) window, or on the \(session.noun) itself.")
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.7))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if let device = DeviceStore.shared.device(withID: session.deviceID) {
                    Button { MirrorManager.shared.open(device) } label: {
                        Label("Unlock in \(session.isTablet ? "Tablet" : "Phone") Window", systemImage: session.nounSymbol).padding(.horizontal, 4)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(Color(red: 0.1, green: 0.72, blue: 0.5))
                    .controlSize(.large)
                }
            }
            .padding(24)
            .frame(maxWidth: 360)
            .glassEffect(.regular, in: .rect(cornerRadius: 22))
            .environment(\.colorScheme, .dark)
            .padding(16)
        }
    }
}

/// Shown while the phone is locked: Android won't let the PIN pad be mirrored, so the PIN or
/// password is typed here and sent straight to the phone.
struct UnlockPanel: View {
    var session: MirrorSession
    @State private var secret = ""
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.72)
            VStack(spacing: 14) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.white.opacity(0.9))
                Text("\(session.title) is locked")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                Text(session.isUnencryptedLink
                     ? "This Wi‑Fi connection isn't encrypted, so A2M won't send your PIN or password over it. Unlock the \(session.noun) by hand, or connect with a USB cable."
                     : "Enter its PIN or password to unlock it from your Mac.")
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.7))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if !session.isUnencryptedLink {
                HStack(spacing: 8) {
                    SecureField("PIN or password", text: $secret)
                        .textFieldStyle(.roundedBorder)
                        .focused($focused)
                        .onSubmit(submit)
                        .disabled(session.unlockState == .working)
                    Button(action: submit) {
                        if session.unlockState == .working {
                            ProgressView().controlSize(.small).frame(width: 52)
                        } else {
                            Text("Unlock").frame(width: 52)
                        }
                    }
                    .buttonStyle(.glassProminent)
                    .tint(Color(red: 0.1, green: 0.72, blue: 0.5))
                    .disabled(secret.isEmpty || session.unlockState == .working)
                }
                .frame(maxWidth: 280)
                if case .failed(let message) = session.unlockState {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("Sent straight to your \(session.noun) — never stored.")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.45))
                }
                Button("Unlock on the \(session.noun) instead") { session.unlockOnPhone() }
                    .buttonStyle(.link)
                    .font(.caption)
                    .help("Turns the \(session.noun)'s screen on and opens its lock screen, so you can unlock it by hand")
                Text("Pattern locks can't be entered from a computer — unlock those on the \(session.noun).")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.4))
                    .multilineTextAlignment(.center)
            }
            .padding(24)
            .frame(maxWidth: 340)
            .glassEffect(.regular, in: .rect(cornerRadius: 22))
            .environment(\.colorScheme, .dark)
            .padding(16)
        }
        .onAppear { focused = !session.isUnencryptedLink }
        .onChange(of: session.unlockState) { _, state in
            if case .failed = state { secret = ""; focused = true }
        }
    }

    private func submit() {
        let value = secret
        secret = "" // don't keep it around
        Task { await session.unlock(with: value) }
    }
}

private struct StatusCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(white: 0.09), Color(white: 0.02)], startPoint: .top, endPoint: .bottom)
            VStack(spacing: 14) { content }
                .padding(28)
                .frame(maxWidth: 320)
        }
    }
}
