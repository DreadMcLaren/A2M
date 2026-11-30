import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DeviceListView: View {
    @Environment(DeviceStore.self) private var store
    @Environment(MirrorManager.self) private var mirrors
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    /// Set to open Add Device (its own window, so it can be large and resizable).
    @State private var showAddDevice = false
    @State private var removal: SavedRow?

    /// Devices that are here now (connected, or waiting for the user to allow them).
    private var connected: [AndroidDevice] { store.devices.filter { $0.state != .offline } }

    /// Devices A2M knows but can't reach right now: offline links plus saved phones that aren't around.
    private var saved: [SavedRow] {
        let savedStore = SavedDevices.shared
        var rows = store.devices.filter { $0.state == .offline }.map { device in
            SavedRow(id: device.id, name: savedStore.entry(for: device.id)?.name ?? device.displayName,
                     symbol: savedStore.entry(for: device.id)?.symbol ?? device.symbol,
                     lastSeen: savedStore.entry(for: device.id)?.lastSeen,
                     isEmulator: device.isEmulator)
        }
        let present = Set(store.devices.map(\.id))
        rows += savedStore.entries.values
            .filter { !present.contains($0.id) }
            .sorted { $0.lastSeen > $1.lastSeen }
            .map { SavedRow(id: $0.id, name: $0.name, symbol: $0.symbol, lastSeen: $0.lastSeen, isEmulator: $0.isEmulator) }
        return rows
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Group {
                if !store.adbAvailable {
                    MissingADBView()
                } else if !store.hasLoaded {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if connected.isEmpty && saved.isEmpty {
                    EmptyDevicesView(showAddDevice: $showAddDevice)
                } else {
                    deviceList
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 560, minHeight: 500)
        .background(BackdropView())
        .onChange(of: showAddDevice) { _, showing in
            guard showing else { return }
            showAddDevice = false
            // Devices already here are frozen out, so the window recognises the one being added.
            AddDeviceSheet.baseline = Set(store.devices.filter { $0.state == .device }.map(\.id))
            openWindow(id: AddDeviceSheet.windowID)
        }
        .confirmationDialog(removal.map { "Remove \($0.name)?" } ?? "",
                            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                            presenting: removal) { row in
            Button("Remove", role: .destructive) { Task { await SavedDevices.shared.remove(row.id) } }
        } message: { _ in
            Text("A2M disconnects it, stops reconnecting over Wi‑Fi and forgets its settings. You can add it again any time.\n\nIf it's paired for Wireless debugging it may still connect on its own — to stop that, open Wireless debugging on the phone and forget this Mac under Paired devices.")
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            AppGlyph(size: 40)
            VStack(alignment: .leading, spacing: 1) {
                Text("A2M")
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                Text("Android Mirroring")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Button { showAddDevice = true } label: {
                        Label("Add Device", systemImage: "plus")
                            .padding(.horizontal, 2)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(Color(red: 0.1, green: 0.72, blue: 0.5))
                    .help("Connect a new phone or tablet over Wi‑Fi or USB")
                    Button { openSettings() } label: {
                        Image(systemName: "gearshape")
                    }
                    .buttonStyle(.glass)
                    .help("Settings")
                }
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 34)
        .padding(.bottom, 10)
    }

    /// Everything shown in the grid, in order: phones here now, saved ones, then "Add a device".
    private enum GridEntry: Identifiable {
        case device(AndroidDevice), saved(SavedRow), add
        var id: String {
            switch self {
            case .device(let d): return "device-" + d.id
            case .saved(let r): return "saved-" + r.id
            case .add: return "add"
            }
        }
    }

    private var entries: [GridEntry] { connected.map { .device($0) } + saved.map { .saved($0) } + [.add] }

    // Card sizing: as many columns as fit, cards as tall as the window allows (scrolling only when they
    // can't all fit at a comfortable size), never stretched beyond what looks right.
    private static let minCardWidth: CGFloat = 250
    private static let maxCardWidth: CGFloat = 440
    private static let minCardHeight: CGFloat = 300
    private static let maxCardHeight: CGFloat = 500
    private static let gridSpacing: CGFloat = 16
    private static let sidePadding: CGFloat = 22

    private var deviceList: some View {
        GeometryReader { geo in
            let banners = USBPhoneDetector.shared.phonesNeedingDebugging(adbDevices: store.devices)
            let items = entries
            let width = max(0, geo.size.width - Self.sidePadding * 2)
            let spacing = Self.gridSpacing
            let fit = Int((width + spacing) / (Self.minCardWidth + spacing))
            let columns = max(1, min(items.count, fit))
            let rows = Int((Double(items.count) / Double(columns)).rounded(.up))
            let cardWidth = min(Self.maxCardWidth, (width - spacing * CGFloat(columns - 1)) / CGFloat(columns))
            // Room left for cards: the view, less banners, the tip line and padding.
            let reserved = CGFloat(banners.count) * 82 + 44
            let perRow = (geo.size.height - reserved - spacing * CGFloat(rows - 1)) / CGFloat(rows)
            let cardHeight = min(Self.maxCardHeight, max(Self.minCardHeight, perRow))

            ScrollView {
                VStack(spacing: 14) {
                    ForEach(banners) { phone in
                        DebuggingOffBanner(phone: phone)
                            .transition(.scale(scale: 0.96).combined(with: .opacity))
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(cardWidth), spacing: spacing), count: columns),
                              spacing: spacing) {
                        ForEach(items) { item in
                            card(for: item)
                                .frame(width: cardWidth, height: cardHeight)
                                .transition(.scale(scale: 0.96).combined(with: .opacity))
                        }
                    }
                    Text("Tip: drop APKs or files onto a mirror window to send them. Right-click is Back.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity)
                }
                .padding(.horizontal, Self.sidePadding)
                .padding(.top, 4)
                .padding(.bottom, 14)
                .frame(minHeight: geo.size.height, alignment: .top)
                .animation(.spring(duration: 0.4), value: items.map(\.id))
            }
            .scrollContentBackground(.hidden)
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    @ViewBuilder
    private func card(for entry: GridEntry) -> some View {
        switch entry {
        case .device(let device):
            DeviceCard(device: device, isMirroring: mirrors.isMirroring(device),
                       onMirror: { serial in mirrors.open(device, serial: serial) },
                       onForget: { removal = SavedRow(device: device) })
        case .saved(let row):
            SavedDeviceCard(row: row) { removal = row }
        case .add:
            AddDeviceTile { showAddDevice = true }
        }
    }
}

// MARK: - Saved devices

/// A device A2M remembers but can't reach right now.
struct SavedRow: Identifiable, Equatable {
    let id: String
    let name: String
    let symbol: String
    let lastSeen: Date?
    let isEmulator: Bool

    init(id: String, name: String, symbol: String, lastSeen: Date?, isEmulator: Bool) {
        self.id = id; self.name = name; self.symbol = symbol; self.lastSeen = lastSeen; self.isEmulator = isEmulator
    }

    init(device: AndroidDevice) {
        self.init(id: device.id, name: device.displayName, symbol: device.symbol, lastSeen: nil, isEmulator: device.isEmulator)
    }
}

struct SavedDeviceCard: View {
    let row: SavedRow
    let onRemove: () -> Void
    @State private var hovering = false
    @State private var connecting = false

    private var wireless: WirelessManager { WirelessManager.shared }
    private var reconnectsOverWiFi: Bool { wireless.known[row.id] != nil }

    var body: some View {
        VStack(spacing: 0) {
            DeviceStage(deviceID: row.id, deviceName: row.name, symbol: row.symbol, live: false)

            VStack(alignment: .leading, spacing: 6) {
                Text(row.name)
                    .font(.system(size: 16, weight: .semibold))
                    .lineLimit(1)
                Label(row.isEmulator ? "Start the emulator to connect"
                          : reconnectsOverWiFi ? "Reconnects automatically on Wi‑Fi" : "Plug it in to connect",
                      systemImage: row.isEmulator ? "desktopcomputer" : reconnectsOverWiFi ? "wifi" : "cable.connector")
                    .labelStyle(CompactLabelStyle())
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let seen = row.lastSeen {
                    Label("Last seen " + seen.formatted(.relative(presentation: .named)), systemImage: "clock")
                        .labelStyle(CompactLabelStyle())
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                }
                Color.clear.frame(height: 4) // a little room above the buttons
                HStack(spacing: 8) {
                    if reconnectsOverWiFi {
                        Button {
                            connecting = true
                            Task {
                                await wireless.reconnectNow(row.id)
                                connecting = false
                            }
                        } label: {
                            Group {
                                if connecting { ProgressView().controlSize(.small) } else { Text("Connect") }
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glass)
                        .controlSize(.large)
                        .disabled(connecting)
                        .help("Try reaching it on Wi‑Fi now")
                    } else {
                        Spacer()
                    }
                    Menu {
                        DevicePictureMenuItems(deviceID: row.id, deviceName: row.name)
                        Divider()
                        Button("Remove Device…", systemImage: "trash", role: .destructive, action: onRemove)
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 22, height: 22)
                    }
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .buttonStyle(.glass)
                    .controlSize(.large)
                    .fixedSize()
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 14)
            .fixedSize(horizontal: false, vertical: true) // details at their natural height; the picture gets the rest
        }
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
        .opacity(hovering ? 1 : 0.92)
        .onHover { hovering = $0 }
        .contextMenu {
            DevicePictureMenuItems(deviceID: row.id, deviceName: row.name)
            Divider()
            Button("Remove Device…", systemImage: "trash", role: .destructive, action: onRemove)
        }
    }
}

/// A gentle invitation to add another device, at the end of the list.
private struct AddDeviceTile: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 14) {
                Spacer(minLength: 0)
                ZStack {
                    Circle().fill(Color(red: 0.1, green: 0.72, blue: 0.5).opacity(hovering ? 0.25 : 0.15))
                    Image(systemName: "plus")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(Color(red: 0.1, green: 0.72, blue: 0.5))
                }
                .frame(width: 72, height: 72)
                .scaleEffect(hovering ? 1.06 : 1)
                VStack(spacing: 4) {
                    Text("Add a device").font(.system(size: 16, weight: .semibold))
                    Text("Pair over Wi‑Fi, or plug a phone or tablet in — A2M recognises it.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 24)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [7, 6]))
                    .foregroundStyle(Color.primary.opacity(hovering ? 0.3 : 0.15))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
        .help("Connect a new phone or tablet over Wi‑Fi or USB")
    }
}

/// The top of a device card: the device's picture (or a large device icon) on a backdrop that fills
/// the space, so cards look right at any size. Drop a picture on it to use it for the device.
struct DeviceStage: View {
    let deviceID: String
    let deviceName: String
    let symbol: String
    /// Connected and ready (a lively backdrop), or not here right now (muted).
    let live: Bool

    var body: some View {
        GeometryReader { geo in
            let side = max(56, min(geo.size.width - 48, geo.size.height - 28))
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(live
                          ? AnyShapeStyle(LinearGradient(colors: [Color(red: 0.24, green: 0.86, blue: 0.52).opacity(0.85),
                                                                  Color(red: 0.05, green: 0.6, blue: 0.55).opacity(0.85)],
                                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                          : AnyShapeStyle(Color.primary.opacity(0.06)))
                DeviceTile(deviceID: deviceID, deviceName: deviceName, symbol: symbol, size: side,
                           cornerRadius: side * 0.16) {
                    Color.clear
                } iconStyle: {
                    live ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary)
                }
                .shadow(color: .black.opacity(live ? 0.18 : 0.08), radius: 8, y: 4)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .padding(8)
        .frame(minHeight: 120)
    }
}

/// Add Device, in a window of its own: large and resizable, with the setup steps scaling to fill it.
struct AddDeviceSheet: View {
    static let windowID = "add-device"
    /// Devices connected when Add Device was opened (set just before opening the window).
    @MainActor static var baseline: Set<String> = []

    /// Read when the window shows, so it reflects the moment Add Device was opened.
    private var alreadyConnected: Set<String> { Self.baseline }
    @Environment(\.dismiss) private var dismiss
    @Environment(DeviceStore.self) private var store

    private var newDevice: AndroidDevice? {
        store.devices.first { $0.state == .device && !alreadyConnected.contains($0.id) }
    }

    var body: some View {
        VStack(spacing: 0) {
            ConnectStep(ignoredDeviceIDs: alreadyConnected)
            Divider().opacity(0.4)
            HStack(spacing: 10) {
                Button(newDevice == nil ? "Cancel" : "Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.glass)
                    .controlSize(.large)
                Spacer()
                if let device = newDevice {
                    Button {
                        dismiss()
                        MirrorManager.shared.open(device)
                    } label: {
                        Label("Start Mirroring", systemImage: "play.fill").padding(.horizontal, 4)
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.glassProminent)
                    .tint(Color(red: 0.1, green: 0.72, blue: 0.5))
                    .controlSize(.large)
                    .transition(.scale.combined(with: .opacity))
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .animation(.spring(duration: 0.35), value: newDevice?.id)
            .onChange(of: newDevice?.id) { _, id in
                if let id { SavedDevices.shared.unforget(id) }
            }
        }
        .frame(minWidth: 640, maxWidth: .infinity, minHeight: 560, maxHeight: .infinity)
        .background(BackdropView())
    }
}

// MARK: - Device card

struct DeviceCard: View {
    let device: AndroidDevice
    let isMirroring: Bool
    /// nil = the preferred link; otherwise a specific adb serial (USB or Wi‑Fi).
    let onMirror: (String?) -> Void
    var onForget: (() -> Void)? = nil

    @State private var hovering = false

    private var ready: Bool { device.state == .device }
    private var wireless: WirelessManager { WirelessManager.shared }

    var body: some View {
        VStack(spacing: 0) {
            DeviceStage(deviceID: device.id, deviceName: device.displayName, symbol: device.symbol, live: ready)
                .overlay(alignment: .topTrailing) {
                    if isMirroring {
                        Text("LIVE")
                            .font(.system(size: 10, weight: .heavy))
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Capsule().fill(.red.opacity(0.9)))
                            .foregroundStyle(.white)
                            .padding(16)
                            .transition(.scale.combined(with: .opacity))
                    }
                }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(device.displayName)
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(1)
                    if device.isFoldable {
                        Image(systemName: "rectangle.split.2x1")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .help("Foldable — choose the outer or inner screen from the mirror window")
                    }
                }
                subtitle
                wirelessStatus
                Color.clear.frame(height: 4) // a little room above the buttons
                HStack(spacing: 8) {
                    if ready {
                        Button { onMirror(nil) } label: {
                            Label(isMirroring ? "Show" : "Mirror", systemImage: isMirroring ? "macwindow" : "play.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                        .tint(Color(red: 0.1, green: 0.72, blue: 0.5))
                        .controlSize(.large)
                        .help(isMirroring ? "Bring its mirror window forward" : "Mirror it on this Mac")
                    } else {
                        Spacer()
                    }
                    Menu {
                        if ready && device.hasWiFi && device.hasCable {
                            Section("Mirror over") {
                                Button("Wi‑Fi", systemImage: "wifi") { onMirror(device.wifiLink?.serial) }
                                Button("USB Cable", systemImage: "cable.connector") { onMirror(device.usbLink?.serial) }
                            }
                        }
                        if ready, let kind = device.desktopKind {
                            Button(kind.openTitle, systemImage: kind.symbol) { MirrorManager.shared.openDesktop(device) }
                        }
                        if ready && device.hasCable && !device.hasWiFi && !device.isEmulator {
                            Button("Set Up Wi‑Fi", systemImage: "wifi") { Task { await wireless.retry(device) } }
                        }
                        if device.hasWiFi || wireless.isKnown(device) {
                            Button("Disconnect Wi‑Fi", systemImage: "wifi.slash") { Task { await wireless.forget(device) } }
                        }
                        DevicePictureMenuItems(deviceID: device.id, deviceName: device.displayName)
                        Button("Copy Serial Number", systemImage: "doc.on.doc") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(device.hardwareSerial ?? device.serial, forType: .string)
                        }
                        if let onForget {
                            Divider()
                            Button("Forget Device…", systemImage: "trash", role: .destructive, action: onForget)
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .frame(width: 22, height: 22)
                    }
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .buttonStyle(.glass)
                    .controlSize(.large)
                    .fixedSize()
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 14)
            .fixedSize(horizontal: false, vertical: true) // details at their natural height; the picture gets the rest
        }
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 22))
        .scaleEffect(hovering && ready ? 1.01 : 1)
        .animation(.spring(duration: 0.25), value: hovering)
        .animation(.spring(duration: 0.3), value: wireless.setup[device.id])
        .animation(.spring(duration: 0.3), value: isMirroring)
        .onHover { hovering = $0 }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if ready { onMirror(nil) } }
    }

    @ViewBuilder
    private var subtitle: some View {
        switch device.state {
        case .unauthorized:
            Label(device.isWireless ? "Unlock your device and allow the connection" : "Unlock your device and allow USB debugging",
                  systemImage: "lock.fill")
                .font(.caption)
                .foregroundStyle(.orange)
        case .offline:
            Label("Offline — reconnect the device", systemImage: "bolt.horizontal.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .authorizing, .connecting:
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                Text("Connecting…")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        case .device, .other:
            // Drop the least important details rather than wrapping when the window is narrow.
            ViewThatFits(in: .horizontal) {
                detailRow(showVersion: true)
                detailRow(showVersion: false)
                detailRow(showVersion: false, showConnectionText: false)
            }
            .labelStyle(CompactLabelStyle())
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }

    /// Progress or result of switching this phone to Wi‑Fi.
    @ViewBuilder
    private var wirelessStatus: some View {
        switch wireless.setup[device.id] {
        case .working(let message):
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                Text(message)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        case .failed(let reason):
            HStack(spacing: 6) {
                Label("Wi‑Fi not set up", systemImage: "wifi.exclamationmark")
                    .labelStyle(CompactLabelStyle())
                    .foregroundStyle(.orange)
                    .help(reason)
                Button("Details") {
                    let alert = NSAlert()
                    alert.messageText = "Couldn't switch \(device.displayName) to Wi‑Fi"
                    alert.informativeText = reason + "\n\nYou can keep using the USB cable, or try again from the ⋯ menu."
                    let blocked = WirelessManager.isLocalNetworkBlock(reason)
                    if blocked {
                        alert.addButton(withTitle: "Open Local Network Settings")
                        alert.addButton(withTitle: "Close")
                    }
                    if alert.runModal() == .alertFirstButtonReturn, blocked {
                        NSWorkspace.shared.open(WirelessManager.localNetworkSettingsURL)
                    }
                }
                .buttonStyle(.link)
            }
            .font(.caption)
        case .ready where device.hasWiFi && device.hasCable:
            Label("Wi‑Fi ready — you can unplug the cable", systemImage: "checkmark.circle.fill")
                .labelStyle(CompactLabelStyle())
                .font(.caption)
                .foregroundStyle(.green)
        default:
            EmptyView()
        }
    }

    private func detailRow(showVersion: Bool, showConnectionText: Bool = true) -> some View {
        HStack(spacing: 10) {
            if showConnectionText {
                Label(device.connectionLabel, systemImage: device.connectionSymbol)
            } else {
                Image(systemName: device.connectionSymbol).imageScale(.small).help(device.connectionLabel)
            }
            if showVersion, let v = device.androidVersion, !v.isEmpty {
                Label("Android \(v)", systemImage: "info.circle")
            }
            if let b = device.battery {
                Label("\(b)%", systemImage: batterySymbol(b, charging: device.charging))
                    .foregroundStyle(b <= 15 && !device.charging ? .red : .secondary)
            }
        }
        .fixedSize()
    }

    private func batterySymbol(_ level: Int, charging: Bool) -> String {
        if charging { return "battery.100percent.bolt" }
        switch level {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }
}

struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon.imageScale(.small)
            configuration.title.lineLimit(1)
        }
        .fixedSize()
    }
}

// MARK: - Empty & error states

/// A phone is plugged in but USB debugging is off: offer the brand-specific steps.
struct DebuggingOffBanner: View {
    let phone: USBPhoneDetector.Phone

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "smartphone")
                .font(.system(size: 20))
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text("Found your \(phone.displayName)").font(.callout.weight(.semibold))
                Text(phone.hasADB
                     ? "Connecting… If it doesn't appear, unplug it and plug it back in."
                     : "USB debugging is off, so A2M can't connect yet.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Show Me How") {
                UserDefaults.standard.set("connect", forKey: "onboardingStartStep")
                UserDefaults.standard.set(phone.maker.rawValue, forKey: "onboardingPhoneMaker")
                UserDefaults.standard.set(false, forKey: Pref.onboardingComplete)
            }
            .buttonStyle(.glassProminent)
            .tint(Color(red: 0.1, green: 0.72, blue: 0.5))
        }
        .padding(14)
        .glassEffect(.regular.tint(.green.opacity(0.1)), in: .rect(cornerRadius: 16))
    }
}

struct EmptyDevicesView: View {
    @Binding var showAddDevice: Bool
    @State private var pulse = false
    @Environment(DeviceStore.self) private var store

    /// A phone plugged in with USB debugging still off.
    private var phoneNeedingDebugging: USBPhoneDetector.Phone? {
        USBPhoneDetector.shared.phonesNeedingDebugging(adbDevices: store.devices).first
    }

    var body: some View {
        VStack(spacing: 22) {
            ZStack {
                Circle()
                    .stroke(Color.green.opacity(0.25), lineWidth: 2)
                    .frame(width: 120, height: 120)
                    .scaleEffect(pulse ? 1.25 : 0.9)
                    .opacity(pulse ? 0 : 1)
                Circle()
                    .fill(Color.green.opacity(0.1))
                    .frame(width: 96, height: 96)
                Image(systemName: "smartphone")
                    .font(.system(size: 42, weight: .light))
                    .foregroundStyle(.green)
            }
            .onAppear {
                withAnimation(.easeOut(duration: 1.8).repeatForever(autoreverses: false)) { pulse = true }
            }

            VStack(spacing: 6) {
                Text("No devices yet")
                    .font(.title2.weight(.semibold))
                Text("Add your Android phone or tablet to mirror it on this Mac — over Wi‑Fi or with a USB cable.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }

            if let phone = phoneNeedingDebugging {
                DebuggingOffBanner(phone: phone)
                    .frame(maxWidth: 420)
                    .transition(.scale(scale: 0.95).combined(with: .opacity))
            } else {
                Button { showAddDevice = true } label: {
                    Label("Add Device", systemImage: "plus")
                        .font(.headline)
                        .padding(.horizontal, 10)
                }
                .buttonStyle(.glassProminent)
                .tint(Color(red: 0.1, green: 0.72, blue: 0.5))
                .controlSize(.extraLarge)

                Label("Or just plug a phone in — A2M recognises it automatically.", systemImage: "cable.connector")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(28)
        .animation(.spring(duration: 0.4), value: phoneNeedingDebugging?.id)
    }
}

struct SetupStep: View {
    let number: Int
    let text: LocalizedStringKey

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)")
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.green.opacity(0.2)))
                .foregroundStyle(.green)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct MissingADBView: View {
    @State private var copied = false
    private let command = "brew install android-platform-tools"

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "wrench.and.screwdriver")
                .font(.system(size: 40))
                .foregroundStyle(.orange)
            Text("Android Platform Tools needed")
                .font(.title3.weight(.semibold))
            Text("A2M talks to your device using adb. Install it with Homebrew, then reopen A2M.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            HStack {
                Text(command)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                Button(copied ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                    copied = true
                }
                .buttonStyle(.glass)
            }
            .padding(12)
            .glassEffect(.regular, in: .rect(cornerRadius: 12))
        }
        .padding(28)
    }
}

// MARK: - Branding

struct AppGlyph: View {
    var size: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.24, green: 0.86, blue: 0.52), Color(red: 0.02, green: 0.48, blue: 0.55)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
            Image(systemName: "rectangle.on.rectangle.angled")
                .font(.system(size: size * 0.45, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .shadow(color: .green.opacity(0.25), radius: 6, y: 3)
    }
}

struct BackdropView: View {
    var body: some View {
        ZStack {
            Rectangle().fill(.background)
            RadialGradient(colors: [Color.green.opacity(0.14), .clear], center: .topLeading, startRadius: 0, endRadius: 420)
            RadialGradient(colors: [Color.teal.opacity(0.10), .clear], center: .bottomTrailing, startRadius: 0, endRadius: 460)
        }
        .ignoresSafeArea()
    }
}

/// A device's picture tile: the user's chosen picture if there is one, otherwise the device-type icon.
/// Drop an image (a file, or one dragged from a browser or Photos) on it to use it for that device.
struct DeviceTile<Background: View>: View {
    let deviceID: String
    let deviceName: String
    let symbol: String
    let size: CGFloat
    let cornerRadius: CGFloat
    @ViewBuilder let background: () -> Background
    let iconStyle: () -> AnyShapeStyle

    @State private var dropTargeted = false
    private var pictures: DevicePictures { DevicePictures.shared }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            if let picture = pictures.picture(for: deviceID) {
                if picture.isCutout {
                    // A cut-out device: show all of it on a soft backdrop.
                    shape.fill(Color.primary.opacity(0.06))
                    Image(nsImage: picture.image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .padding(size * 0.08)
                } else {
                    // A photo: fill the tile.
                    Image(nsImage: picture.image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                        .frame(width: size, height: size)
                        .clipShape(shape)
                }
            } else {
                background()
                Image(systemName: symbol)
                    .font(.system(size: size * 0.44, weight: .medium))
                    .foregroundStyle(iconStyle())
            }
        }
        .frame(width: size, height: size)
        .overlay {
            if dropTargeted {
                shape.strokeBorder(Color.accentColor, lineWidth: 2.5)
            }
        }
        .contentShape(shape)
        .onDrop(of: [.fileURL, .image], isTargeted: $dropTargeted, perform: acceptDrop)
        .help(pictures.hasPicture(deviceID) ? "Drop a picture here to replace it"
                                             : "Drop a picture here to use it for \(deviceName)")
        .accessibilityLabel(Text(deviceName))
    }

    private func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        let id = deviceID
        // A file from Finder…
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url, url.isFileURL else { return }
                Task { @MainActor in
                    if !DevicePictures.shared.setPicture(id, from: url) { NSSound.beep() }
                }
            }
            return true
        }
        // …or image data (dragged from a browser, Photos, Preview).
        if provider.canLoadObject(ofClass: NSImage.self) {
            _ = provider.loadObject(ofClass: NSImage.self) { object, _ in
                guard let image = object as? NSImage else { return }
                Task { @MainActor in
                    if !DevicePictures.shared.setPicture(id, image: image) { NSSound.beep() }
                }
            }
            return true
        }
        return false
    }
}

/// "Choose Picture…" / "Remove Picture" for a device's menus.
struct DevicePictureMenuItems: View {
    let deviceID: String
    let deviceName: String
    private var pictures: DevicePictures { DevicePictures.shared }

    var body: some View {
        Button(pictures.hasPicture(deviceID) ? "Change Picture…" : "Choose Picture…", systemImage: "photo") {
            pictures.choosePicture(for: deviceID, deviceName: deviceName)
        }
        if pictures.hasPicture(deviceID) {
            Button("Remove Picture", systemImage: "photo.badge.minus") { pictures.removePicture(deviceID) }
        }
    }
}
