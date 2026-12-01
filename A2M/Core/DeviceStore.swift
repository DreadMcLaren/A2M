import Foundation
import Observation

/// How the user prefers to reach their devices. Wireless is the default.
enum ConnectionPreference: String, CaseIterable, Identifiable {
    case wireless, usb

    var id: String { rawValue }
    var title: String { self == .wireless ? "Wireless (Wi‑Fi)" : "USB cable" }

    static var current: ConnectionPreference {
        UserDefaults.standard.string(forKey: Pref.connection).flatMap(ConnectionPreference.init(rawValue:)) ?? .wireless
    }
}

/// One physical phone or tablet. A device can be reachable over several adb "links" at once
/// (a USB cable and Wi‑Fi); A2M shows it once and uses the link the user prefers.
struct AndroidDevice: Identifiable, Hashable {
    enum State: String {
        case device, unauthorized, offline, authorizing, connecting, other
    }

    enum Kind: String {
        case usb, wifi, emulator

        static func of(_ serial: String) -> Kind {
            if serial.hasPrefix("emulator-") { return .emulator }
            if serial.contains(":") || serial.contains("._adb-tls-connect") || serial.hasPrefix("adb-") { return .wifi }
            return .usb
        }
    }

    struct Link: Hashable {
        let serial: String
        var state: State
        var kind: Kind { Kind.of(serial) }
        /// Classic adb over Wi‑Fi (port 5555): unencrypted, so Wireless debugging is preferred when both are up.
        var isClassicTCP: Bool { kind == .wifi && serial.hasSuffix(":5555") }
    }

    /// Stable identity (the phone's hardware serial number once known).
    var id: String
    var links: [Link]
    /// The adb serial A2M will use: the preferred ready link.
    var serial: String
    var state: State

    var model: String
    var manufacturer: String?
    var marketName: String?
    /// The name shown on the phone itself (Settings › About phone), e.g. "Sam's Galaxy S25".
    var deviceName: String?
    var androidVersion: String?
    var sdk: Int?
    var battery: Int?
    var charging = false
    var isTablet = false
    /// Samsung's One UI version (e.g. 80000 for 8.0); nil on other phones.
    var oneUI: Int?
    var isFoldable = false
    var hardwareSerial: String?

    /// A single-link device (used before merging, and for `-mirror <serial>`).
    init(serial: String, state: State, model: String) {
        self.id = serial
        self.links = [Link(serial: serial, state: state)]
        self.serial = serial
        self.state = state
        self.model = model
    }

    var kind: Kind { Kind.of(serial) }
    var isWireless: Bool { kind == .wifi }
    var isEmulator: Bool { links.contains { $0.kind == .emulator } }

    var readyLinks: [Link] { links.filter { $0.state == .device } }
    var usbLink: Link? { readyLinks.first { $0.kind != .wifi } }
    var wifiLink: Link? { readyLinks.first { $0.kind == .wifi && !$0.isClassicTCP } ?? readyLinks.first { $0.kind == .wifi } }
    var hasWiFi: Bool { wifiLink != nil }
    var hasCable: Bool { usbLink != nil }

    var displayName: String {
        if let deviceName, Self.isMeaningfulName(deviceName, model: model) { return deviceName }
        if let marketName, !marketName.isEmpty { return marketName }
        let m = model.replacingOccurrences(of: "_", with: " ")
        if let manufacturer, !manufacturer.isEmpty,
           !m.lowercased().hasPrefix(manufacturer.lowercased()) {
            return "\(manufacturer.capitalized) \(m)"
        }
        return m.isEmpty ? serial : m
    }

    var connectionLabel: String {
        if isEmulator && !hasWiFi { return "Emulator" }
        switch (hasWiFi, hasCable) {
        case (true, true): return "Wi‑Fi + USB"
        case (true, false): return "Wi‑Fi"
        case (false, true): return "USB"
        default: return isWireless ? "Wi‑Fi" : "USB"
        }
    }

    var connectionSymbol: String {
        if hasWiFi { return "wifi" }
        return isEmulator ? "desktopcomputer" : "cable.connector"
    }

    var symbol: String { isFoldable ? "rectangle.portrait.split.2x1" : isTablet ? "ipad.landscape" : "smartphone" }

    /// A Samsung device whose One UI is too old to open DeX in a window of its own (it needs One UI 8).
    var hasOlderOneUI: Bool { manufacturer?.lowercased() == "samsung" && (oneUI ?? 0) > 0 && (oneUI ?? 0) < 80000 }
    /// "One UI 7.1" from 70100.
    var oneUIName: String? {
        guard let v = oneUI, v > 0 else { return nil }
        let minor = (v / 100) % 100
        return "One UI \(v / 10000)" + (minor > 0 ? ".\(minor)" : "")
    }
    var noun: String { isTablet ? "tablet" : "phone" }

    /// Which desktop A2M can open on this device (see DesktopMode), if any.
    var desktopKind: DesktopKind? {
        guard state == .device, (sdk ?? 0) >= 29 else { return nil } // virtual screens need Android 10+
        if manufacturer?.lowercased() == "samsung", (oneUI ?? 0) >= 80000 { return .dex }
        return .experimental
    }

    /// Skips placeholder names like "sdk_gphone64_arm64" or a bare model code.
    static func isMeaningfulName(_ name: String, model: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, n.lowercased() != "null", !n.contains("_") else { return false }
        let flat = { (s: String) in s.lowercased().replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ") }
        return flat(n) != flat(model)
    }

    /// "adb-<serialno>-<suffix>._adb-tls-connect._tcp" → serialno
    static func hardwareSerial(fromMDNSName name: String) -> String? {
        let base = name.components(separatedBy: "._adb").first ?? name
        guard base.hasPrefix("adb-"), let dash = base.lastIndex(of: "-"), dash > base.index(base.startIndex, offsetBy: 4) else { return nil }
        return String(base[base.index(base.startIndex, offsetBy: 4)..<dash])
    }
}

@Observable
final class DeviceStore {
    static let shared = DeviceStore()

    private(set) var devices: [AndroidDevice] = []
    var adbAvailable = ADB.isAvailable
    private(set) var hasLoaded = false

    /// Per-adb-serial details (model, hardware serial, battery…).
    @ObservationIgnored private var details: [String: AndroidDevice] = [:]
    @ObservationIgnored private var detailFetchedAt: [String: Date] = [:]
    @ObservationIgnored private var rawLinks: [(serial: String, state: AndroidDevice.State, model: String)] = []
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var trackerSocket: TCPSocket?
    @ObservationIgnored private var stopping = false
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var refreshAgain = false
    @ObservationIgnored private var readyIDs: Set<String> = []
    /// Offline links of devices the user removed; hidden until they come back online.
    @ObservationIgnored private var hiddenSerials: Set<String> = []

    private init() {}

    @MainActor
    func start() {
        guard pollTask == nil else { return }
        ADB.startServer()
        startTracking()
        WirelessManager.shared.start()
        // Polling is the safety net; `adb track-devices` makes plug/unplug show up instantly.
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    /// Subscribes to the adb server's device-change feed over its socket (the same thing
    /// `adb track-devices` does). Living in-process means nothing is left running if A2M quits or crashes.
    private func startTracking() {
        let thread = Thread { [weak self] in
            while let self, !self.stopping {
                if ADB.isAvailable, let socket = try? TCPSocket(port: ADB.serverPort) {
                    self.trackerSocket = socket
                    let request = "host:track-devices"
                    let message = String(format: "%04x", request.utf8.count) + request
                    if (try? socket.write(Data(message.utf8))) != nil,
                       let status = try? socket.readExactly(4), String(decoding: status, as: UTF8.self) == "OKAY" {
                        // Each change arrives as a 4-hex-digit length followed by the device list
                        // ("0000" when the last device disconnects).
                        while let lengthData = try? socket.readExactly(4),
                              let length = Int(String(decoding: lengthData, as: UTF8.self), radix: 16),
                              (try? socket.readExactly(length)) != nil {
                            Task { @MainActor in await self.refresh() }
                        }
                    }
                    socket.close()
                    self.trackerSocket = nil
                }
                if self.stopping { return }
                if ADB.isAvailable { ADB.startServer() } // make sure a server is there to talk to
                Thread.sleep(forTimeInterval: 2) // server not up yet, or it restarted: try again
            }
        }
        thread.name = "a2m.track-devices"
        thread.qualityOfService = .utility
        thread.start()
    }

    @MainActor
    func stop() {
        stopping = true
        trackerSocket?.close()
        pollTask?.cancel()
        WirelessManager.shared.stop()
    }

    @MainActor
    func refresh() async {
        let available = ADB.isAvailable
        if adbAvailable != available { adbAvailable = available }
        guard available else {
            hasLoaded = true
            return
        }
        // Coalesce overlapping refresh requests into one follow-up run.
        if refreshing { refreshAgain = true; return }
        refreshing = true
        defer {
            refreshing = false
            if refreshAgain {
                refreshAgain = false
                Task { await self.refresh() }
            }
        }
        guard let result = try? await ADB.run(["devices", "-l"], timeout: 10), result.ok else { return }
        var raw: [(serial: String, state: AndroidDevice.State, model: String)] = []
        for line in result.stdout.split(separator: "\n").dropFirst() {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 2 else { continue }
            let state = AndroidDevice.State(rawValue: parts[1]) ?? .other
            let model = parts.dropFirst(2).first { $0.hasPrefix("model:") }.map { String($0.dropFirst(6)) } ?? ""
            raw.append((parts[0], state, model))
        }
        rawLinks = raw

        let known = Set(raw.map(\.serial))
        details = details.filter { known.contains($0.key) }
        detailFetchedAt = detailFetchedAt.filter { known.contains($0.key) }

        rebuild()
        hasLoaded = true

        for link in raw where link.state == .device {
            let last = detailFetchedAt[link.serial] ?? .distantPast
            if Date().timeIntervalSince(last) > 30 {
                detailFetchedAt[link.serial] = Date()
                Task { await self.fetchDetails(serial: link.serial) }
            }
        }
    }

    /// Groups adb links by physical device and picks the link to use for each.
    @MainActor
    private func rebuild() {
        let preference = ConnectionPreference.current
        var groups: [String: [(serial: String, state: AndroidDevice.State, model: String)]] = [:]
        var order: [String] = []
        for link in rawLinks where link.state == .device || !hiddenSerials.contains(link.serial) {
            if link.state == .device { hiddenSerials.remove(link.serial) } // it's back
            let id = identity(of: link.serial)
            if groups[id] == nil { order.append(id) }
            groups[id, default: []].append(link)
        }

        var merged: [AndroidDevice] = []
        for id in order {
            guard let group = groups[id], let first = group.first else { continue }
            let links = group.map { AndroidDevice.Link(serial: $0.serial, state: $0.state) }
            let ready = links.filter { $0.state == .device }
            let preferred: AndroidDevice.Link? = {
                let wifi = ready.first { $0.kind == .wifi && !$0.isClassicTCP } ?? ready.first { $0.kind == .wifi }
                let wired = ready.first { $0.kind != .wifi }
                return preference == .wireless ? (wifi ?? wired) : (wired ?? wifi)
            }()
            let chosen = preferred ?? links[0]
            // Details from whichever link has them (prefer the chosen one).
            var device = details[chosen.serial] ?? group.compactMap { details[$0.serial] }.first
                ?? AndroidDevice(serial: chosen.serial, state: chosen.state, model: first.model)
            device.id = id
            device.links = links
            device.serial = chosen.serial
            device.state = ready.isEmpty ? chosen.state : .device
            if device.model.isEmpty { device.model = group.first { !$0.model.isEmpty }?.model ?? "" }
            // While offline (no fresh details), show what A2M remembers about it.
            if device.manufacturer == nil, let saved = SavedDevices.shared.entry(for: id) {
                device.marketName = saved.name
                device.isFoldable = saved.isFoldable
                device.isTablet = saved.isTablet && !saved.isFoldable // saved by older versions as a tablet
            }
            merged.append(device)
        }
        devices = merged.sorted {
            ($0.state == .device ? 0 : 1, $0.displayName) < ($1.state == .device ? 0 : 1, $1.displayName)
        }

        let ready = Set(merged.filter { $0.state == .device }.map(\.id))
        for device in merged where ready.contains(device.id) && !readyIDs.contains(device.id) {
            // If A2M quit or crashed while this foldable was forced onto one screen, give it back its hinge.
            if Foldable.isMarkedForced(device.id) && !MirrorManager.shared.isMirroring(device) {
                Foldable.release(serial: device.serial, deviceID: device.id)
            }
            // …and its own lock-on-fold setting.
            if Foldable.hasSavedFoldLock(device.id) && !MirrorManager.shared.isMirroring(device) {
                Foldable.restoreFoldLock(serial: device.serial, deviceID: device.id)
            }
            // …and its own auto-rotate, if it was rotated from the Mac.
            if RotationLock.hasSaved(device.id) && !MirrorManager.shared.isMirroring(device) {
                RotationLock.restore(serial: device.serial, deviceID: device.id)
            }
            // …and its own screen timeout and Show taps.
            if DeviceSettings.hasSaved(device.id) && !MirrorManager.shared.isMirroring(device) {
                DeviceSettings.restore(serial: device.serial, deviceID: device.id)
            }
        }
        readyIDs = ready
        for device in merged where device.state == .device { SavedDevices.shared.record(device) }
        MirrorManager.shared.devicesChanged(merged)
        WirelessManager.shared.devicesChanged(merged)
    }

    /// The physical device an adb serial belongs to.
    @MainActor
    private func identity(of serial: String) -> String {
        // Every emulator reports the same built-in serial number, so emulators are told apart by their own id.
        if AndroidDevice.Kind.of(serial) == .emulator { return serial }
        if let hw = details[serial]?.hardwareSerial, !hw.isEmpty { return hw }
        if let hw = AndroidDevice.hardwareSerial(fromMDNSName: serial) { return hw }
        // An offline link A2M has seen before belongs to that saved phone.
        if let id = WirelessManager.shared.known.first(where: { $0.value.address == serial })?.key { return id }
        // The classic Wi‑Fi port (5555) of a phone A2M knows by its Wi‑Fi address.
        if serial.hasSuffix(":5555"), let ip = serial.split(separator: ":").first.map(String.init),
           let id = WirelessManager.shared.known.first(where: { $0.value.ip == ip })?.key { return id }
        if let id = SavedDevices.shared.id(forSerial: serial) { return id }
        return serial
    }

    /// Hides a removed device's offline links (e.g. a stale Wi‑Fi address) until it reconnects.
    @MainActor
    func hideOfflineLinks(of id: String, extraSerials: [String] = []) {
        if let device = devices.first(where: { $0.id == id }) {
            for link in device.links where link.state != .device { hiddenSerials.insert(link.serial) }
        }
        let ready = Set(rawLinks.filter { $0.state == .device }.map(\.serial))
        hiddenSerials.formUnion(extraSerials.filter { !ready.contains($0) })
        rebuild()
    }

    @MainActor
    private func fetchDetails(serial: String) async {
        let script = """
        getprop ro.product.manufacturer; getprop ro.product.marketname; getprop ro.product.vendor.marketname; \
        getprop ro.product.model; getprop ro.build.version.release; getprop ro.build.characteristics; \
        cmd device_state print-states 2>/dev/null | grep -ciE "name='(CLOSED|FOLDED|OPENED|UNFOLDED|FLAT)"; \
        getprop ro.serialno; getprop ro.build.version.sdk; settings get global device_name 2>/dev/null; \
        dumpsys battery | grep -E 'level:|powered:|status:'; wm size 2>/dev/null | tail -1; wm density 2>/dev/null | tail -1; \
        echo "oneui=$(getprop ro.build.version.oneui)"
        """
        guard let r = try? await ADB.run(["shell", script], serial: serial, timeout: 10), r.ok else { return }
        let lines = r.stdout.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard lines.count >= 10 else { return }
        var d = details[serial] ?? AndroidDevice(serial: serial, state: .device, model: "")
        d.manufacturer = lines[0]
        d.marketName = [lines[1], lines[2]].first { !$0.isEmpty }
        if !lines[3].isEmpty { d.model = lines[3] }
        d.androidVersion = lines[4]
        d.isTablet = lines[5].contains("tablet")
        d.isFoldable = (Int(lines[6]) ?? 0) >= 2
        d.hardwareSerial = lines[7].isEmpty ? nil : lines[7]
        d.sdk = Int(lines[8])
        d.deviceName = lines[9].isEmpty || lines[9] == "null" ? nil : lines[9]
        d.charging = false
        var screen: (w: Double, h: Double)?, density: Double?
        for line in lines.dropFirst(10) {
            if line.hasPrefix("level:") { d.battery = Int(line.dropFirst(6).trimmingCharacters(in: .whitespaces)) }
            if line.hasSuffix("powered: true") { d.charging = true }
            // "Physical size: 2560x1600" / "Override size: …", "Physical density: 320" (the last line wins)
            if line.contains("size:"), let v = line.split(separator: ":").last {
                let wh = v.trimmingCharacters(in: .whitespaces).split(separator: "x").compactMap { Double($0) }
                if wh.count == 2 { screen = (wh[0], wh[1]) }
            }
            if line.contains("density:"), let v = line.split(separator: ":").last { density = Double(v.trimmingCharacters(in: .whitespaces)) }
            if line.hasPrefix("oneui=") { d.oneUI = Int(line.dropFirst("oneui=".count)) } // e.g. 80000 = One UI 8.0
        }
        // Not every tablet says so in its build characteristics: Android's own rule is a screen at least
        // 600 dp across its shorter side. A foldable's inner screen passes that rule too, but it's a phone.
        if !d.isTablet, !d.isFoldable, let screen, let density, density > 0, min(screen.w, screen.h) / (density / 160) >= 600 {
            d.isTablet = true
        }
        guard rawLinks.contains(where: { $0.serial == serial }) else { return } // went away meanwhile
        details[serial] = d
        rebuild()
    }

    /// Re-applies the USB/Wi‑Fi preference (e.g. after it changes in Settings).
    @MainActor
    func preferenceChanged() {
        rebuild()
    }

    func device(withID id: String) -> AndroidDevice? {
        devices.first { $0.id == id }
    }
}
