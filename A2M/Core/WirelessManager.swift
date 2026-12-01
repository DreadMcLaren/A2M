import Foundation
import Network
import Observation

/// Makes Wi‑Fi the effortless default:
/// - switches a cabled phone to Wi‑Fi (Android 11+ Wireless debugging first, classic adb-over-TCP otherwise),
/// - remembers every phone that has connected over Wi‑Fi,
/// - quietly reconnects remembered phones whenever they're reachable (at once when the network changes
///   or a phone announces Wireless debugging).
@MainActor
@Observable
final class WirelessManager {
    static let shared = WirelessManager()

    enum SetupState: Equatable {
        case working(String)
        case ready(String)      // address
        case failed(String)     // reason
    }

    struct Endpoint: Codable, Equatable {
        var address: String     // "ip:port" or an mDNS service name
        var method: String      // "tls" (Wireless debugging) or "tcpip" (adb tcpip 5555)
        var name: String
        /// The phone's Wi‑Fi address, for reaching its classic port when Wireless debugging is off.
        var ip: String? = nil
    }

    /// Per device id.
    private(set) var setup: [String: SetupState] = [:]
    private(set) var known: [String: Endpoint] = [:]

    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var autoAttempted: Set<String> = []
    /// Reconnect backoff per device: unreachable phones are retried less and less often (up to every 2 min).
    @ObservationIgnored private var failures: [String: Int] = [:]
    @ObservationIgnored private var nextAttempt: [String: Date] = [:]
    @ObservationIgnored private var devices: [AndroidDevice] = []
    /// The most recent `adb connect` failure text, to explain what went wrong.
    @ObservationIgnored private var lastConnectError = ""
    /// Stale Wi‑Fi addresses already let go of (see `dropStaleLinks`).
    @ObservationIgnored private var droppedLinks: Set<String> = []
    /// Classic-port standby links from an earlier A2M already let go of this launch.
    @ObservationIgnored private var releasedStandby: Set<String> = []
    @ObservationIgnored private var sleeper: Task<Void, Never>?
    @ObservationIgnored private var kicked = false
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    /// Phones announcing Wireless debugging, seen by macOS's Bonjour (see Bonjour).
    @ObservationIgnored private var connectWatcher: Bonjour.Watcher?
    /// When each phone's port was last looked for directly (see PortFinder): at most every few minutes.
    @ObservationIgnored private var lastPortSearch: [String: Date] = [:]
    static let portSearchInterval: TimeInterval = 90
    /// Right after a phone drops off Wi‑Fi (e.g. Wireless debugging was switched off and on), its new port
    /// is searched for often, so it's back within seconds; after this long, every `portSearchInterval`.
    static let eagerSearchWindow: TimeInterval = 180
    static let eagerSearchInterval: TimeInterval = 10
    /// When each remembered phone was first found missing from Wi‑Fi (cleared once it's back).
    @ObservationIgnored private var missingSince: [String: Date] = [:]

    /// How often a missing phone's port is searched for: often right after it dropped off, then less and
    /// less (a phone left with Wireless debugging off isn't probed all day).
    private func searchInterval(_ id: String) -> TimeInterval {
        let missing = missingSince[id].map { Date().timeIntervalSince($0) } ?? 0
        if missing < Self.eagerSearchWindow { return Self.eagerSearchInterval }
        return missing < 15 * 60 ? Self.portSearchInterval : 5 * 60
    }

    /// Whether the phone dropped off recently enough to be looked for eagerly.
    private func recentlyLost(_ id: String) -> Bool {
        missingSince[id].map { Date().timeIntervalSince($0) < Self.eagerSearchWindow } ?? false
    }
    /// Phones whose Wi‑Fi address was looked up this launch (known only by their announced name so far);
    /// once each, so a phone that doesn't say isn't asked on every update.
    @ObservationIgnored private var lookedUpIP: Set<String> = []

    static let localNetworkSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!
    nonisolated static let localNetworkMessage = "macOS is blocking A2M from your local network. Turn on A2M in System Settings › Privacy & Security › Local Network, then try again."

    /// True when a failure reason is macOS's Local Network privacy setting.
    static func isLocalNetworkBlock(_ reason: String) -> Bool { reason == localNetworkMessage }
    private let storeKey = "A2M.WirelessEndpoints"
    /// Phones the user disconnected from Wi‑Fi on purpose; never switched back automatically.
    private let optOutKey = "A2M.WirelessOptOut"
    private var optedOut: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: optOutKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: optOutKey) }
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: storeKey),
           let decoded = try? JSONDecoder().decode([String: Endpoint].self, from: data) {
            known = decoded
        }
    }

    // MARK: - Lifecycle

    func start() {
        guard loop == nil else { return }
        loop = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            while !Task.isCancelled {
                self?.kicked = false
                await self?.reconnectKnown()
                guard let self else { return }
                if self.kicked { continue } // something changed while that ran: go again now
                // A phone that just dropped off is looked for again almost at once; otherwise every 8 s.
                let rest: Double = self.missingSince.keys.contains(where: { self.recentlyLost($0) }) ? 2 : 8
                let nap = Task { _ = try? await Task.sleep(for: .seconds(rest)) }
                self.sleeper = nap
                await nap.value
                self.sleeper = nil
            }
        }
        watchNetwork()
    }

    func stop() {
        loop?.cancel()
        loop = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        connectWatcher?.stop()
        connectWatcher = nil
    }

    /// Try remembered phones again right away, forgetting the backoff: something changed that may let
    /// them through (this Mac joined a network, or a phone just announced Wireless debugging).
    private func kick() {
        failures.removeAll()
        nextAttempt.removeAll()
        // Something changed (e.g. this Mac rejoined the network): look for missing phones eagerly again.
        for id in missingSince.keys { missingSince[id] = Date() }
        kicked = true
        sleeper?.cancel()
    }

    /// Reconnects within moments instead of on the next timed retry: when this Mac's network changes,
    /// and when a phone starts announcing Wireless debugging on the network.
    private func watchNetwork() {
        let monitor = NWPathMonitor()
        var lastPath: String?
        monitor.pathUpdateHandler = { [weak self] path in
            let summary = "\(path.status)|" + path.availableInterfaces.map(\.name).joined(separator: ",")
            Task { @MainActor in
                defer { lastPath = summary }
                guard lastPath != nil, lastPath != summary, path.status == .satisfied else { return }
                self?.kick()
            }
        }
        monitor.start(queue: .main)
        pathMonitor = monitor

        let watcher = Bonjour.Watcher(type: WirelessPairing.connectType)
        var seen: Set<String> = []
        watcher.onChange = { [weak self] names in
            defer { seen = names }
            guard !names.subtracting(seen).isEmpty else { return } // only when a phone appears
            Task { @MainActor in self?.kick() }
        }
        connectWatcher = watcher
    }

    // MARK: - Device updates

    @MainActor
    func devicesChanged(_ devices: [AndroidDevice]) {
        self.devices = devices
        let liveLinks = Set(devices.flatMap { $0.readyLinks.map(\.serial) })
        droppedLinks.subtract(liveLinks) // back in use: may be let go of again later
        for device in devices {
            // Remember every working Wi‑Fi link so it can be re-established later.
            // Only remember once we know which physical phone this is, so entries never duplicate.
            if let wifi = device.wifiLink, device.hardwareSerial != nil, !SavedDevices.shared.isForgotten(device.id) {
                let previous = known[device.id]
                let ip = Self.host(of: wifi.serial) ?? previous?.ip
                var endpoint: Endpoint
                if wifi.isClassicTCP, var tls = previous, tls.method == "tls" {
                    // On the classic port (e.g. set up outside A2M) while Wireless debugging is off:
                    // Wireless debugging is still the way to reach it next time.
                    tls.ip = ip
                    endpoint = tls
                } else {
                    // Port 5555 means classic adb-over-TCP; anything else is Android 11+ Wireless debugging.
                    endpoint = Endpoint(address: wifi.serial, method: wifi.isClassicTCP ? "tcpip" : "tls",
                                        name: device.displayName, ip: ip)
                }
                if previous != endpoint { remember(device.id, endpoint) }
                // Known only by its announced name: learn its Wi‑Fi address, so its new port can be found
                // directly later if the announcements don't reach this Mac.
                if endpoint.ip == nil, !lookedUpIP.contains(device.id) {
                    lookedUpIP.insert(device.id)
                    let id = device.id, serial = wifi.serial
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        guard let ip = await self.wifiAddress(serial: serial), var current = self.known[id] else { return }
                        current.ip = ip
                        self.remember(id, current)
                    }
                }
                // It's on Wi‑Fi now, so an earlier failure no longer applies.
                if case .failed = setup[device.id] { setup[device.id] = nil }
                missingSince[device.id] = nil // back, however it came back
            }
            autoSetupIfNeeded(device)
            dropStaleLinks(device)
        }
    }

    /// Wireless debugging moves to a new port each time it restarts, leaving the old address behind as an
    /// "offline" entry that adb keeps retrying in the background. Once the phone is connected over Wireless
    /// debugging again, let go of those.
    ///
    /// Also lets go of a classic-port link (5555) to a phone that uses Wireless debugging: an earlier A2M
    /// kept one as a standby, and it isn't encrypted. Never one a mirror is using, and never for phones
    /// that only connect that way (older Android).
    @MainActor
    private func dropStaleLinks(_ device: AndroidDevice) {
        guard device.readyLinks.contains(where: { $0.kind == .wifi && !$0.isClassicTCP }) else { return }
        let inUse = MirrorManager.shared.controller(for: device)?.session.serial
        for link in device.links where link.kind == .wifi && Self.host(of: link.serial) != nil
            && link.serial != inUse && !droppedLinks.contains(link.serial) {
            let stale = link.state == .offline && !link.isClassicTCP
            // Once per launch: a classic link set up by hand later is left alone.
            let standby = link.isClassicTCP && known[device.id]?.method == "tls" && !releasedStandby.contains(link.serial)
            guard stale || standby else { continue }
            if standby { releasedStandby.insert(link.serial) } else { droppedLinks.insert(link.serial) }
            Task { _ = try? await ADB.run(["disconnect", link.serial], timeout: 5) }
        }
    }

    /// The IPv4 address in "a.b.c.d:port", if that's what the serial is.
    private static func host(of serial: String) -> String? {
        let parts = serial.split(separator: ":")
        guard parts.count == 2, parts[0].split(separator: ".").count == 4,
              parts[0].allSatisfy({ $0.isNumber || $0 == "." }) else { return nil }
        return String(parts[0])
    }

    /// With Wi‑Fi preferred, a phone that shows up on a cable is switched to Wi‑Fi automatically
    /// (once per launch), so the user can simply unplug it.
    @MainActor
    private func autoSetupIfNeeded(_ device: AndroidDevice) {
        guard ConnectionPreference.current == .wireless,
              device.state == .device, device.hasCable, !device.hasWiFi, !device.isEmulator,
              !autoAttempted.contains(device.id),
              !optedOut.contains(device.id),
              !SavedDevices.shared.isForgotten(device.id),
              !MirrorManager.shared.isMirroring(device),
              device.hardwareSerial != nil // wait until we know which phone this is
        else { return }
        autoAttempted.insert(device.id)
        Task {
            // A remembered phone may just need reconnecting; only redo the switch if that fails
            // (e.g. the phone restarted, which turns classic adb-over-Wi‑Fi off).
            if self.known[device.id] != nil {
                self.setup[device.id] = .working("Reconnecting over Wi‑Fi…")
                await self.reconnect(device.id, force: true)
                await DeviceStore.shared.refresh()
                if DeviceStore.shared.device(withID: device.id)?.hasWiFi == true {
                    self.setup[device.id] = .ready(self.known[device.id]?.address ?? "")
                    return
                }
                self.setup[device.id] = nil
            }
            await self.enableWireless(DeviceStore.shared.device(withID: device.id) ?? device)
        }
    }

    // MARK: - Switching a cabled phone to Wi‑Fi

    @MainActor
    @discardableResult
    func enableWireless(_ device: AndroidDevice) async -> Bool {
        guard let usb = device.usbLink?.serial else {
            setup[device.id] = .failed("Connect the phone with a USB cable first.")
            return false
        }
        if case .working = setup[device.id] { return false }
        setup[device.id] = .working("Finding the phone on your Wi‑Fi…")

        guard let ip = await wifiAddress(serial: usb) else {
            setup[device.id] = .failed("The phone isn't on Wi‑Fi. Connect it to the same network as this Mac.")
            return false
        }

        // 1. Android 11+: turn on Wireless debugging and connect to it. This survives the cable being
        //    unplugged and keeps working after the phone restarts.
        if (device.sdk ?? 0) >= 30 {
            setup[device.id] = .working("Turning on Wireless debugging — tap Allow if your phone asks")
            if let address = await connectViaWirelessDebugging(usbSerial: usb, ip: ip, hardwareSerial: device.hardwareSerial) {
                remember(device.id, Endpoint(address: address, method: "tls", name: device.displayName))
                setup[device.id] = .ready(address)
                await DeviceStore.shared.refresh()
                return true
            }
        }

        // 2. Any Android version: adb over TCP on port 5555 (needs the cable again after a phone restart).
        setup[device.id] = .working("Switching to Wi‑Fi…")
        let tcp = try? await ADB.run(["tcpip", "5555"], serial: usb, timeout: 15)
        guard tcp?.ok == true else {
            setup[device.id] = .failed("The phone refused to switch to Wi‑Fi. \(tcp?.combined ?? "")")
            return false
        }
        try? await Task.sleep(for: .seconds(2)) // adbd restarts in network mode
        let address = "\(ip):5555"
        for _ in 0..<6 {
            if await connect(address) {
                remember(device.id, Endpoint(address: address, method: "tcpip", name: device.displayName))
                setup[device.id] = .ready(address)
                await DeviceStore.shared.refresh()
                return true
            }
            try? await Task.sleep(for: .seconds(1.5))
        }
        setup[device.id] = .failed(Self.blockedByPrivacy(lastConnectError)
            ? Self.localNetworkMessage
            : "Couldn't reach the phone at \(ip). Make sure the Mac and phone are on the same Wi‑Fi, and that the network allows devices to talk to each other.")
        return false
    }

    @MainActor
    private func connectViaWirelessDebugging(usbSerial: String, ip: String, hardwareSerial: String?) async -> String? {
        _ = try? await ADB.run(["shell", "settings put global adb_wifi_enabled 1"], serial: usbSerial, timeout: 10)
        var tried: String?
        for _ in 0..<15 { // the phone may be waiting for the user to allow this network
            if let service = await mdnsConnectService(ip: ip, hardwareSerial: hardwareSerial) {
                tried = service.address
                if await connect(service.address) { return service.address }
            }
            try? await Task.sleep(for: .seconds(1))
        }
        // Don't leave a half-open (unauthorized/offline) link behind.
        if let tried { _ = try? await ADB.run(["disconnect", tried], timeout: 5) }
        return nil
    }

    // MARK: - Reconnecting remembered phones

    @MainActor
    func reconnectKnown() async {
        // With USB preferred, A2M leaves Wi‑Fi alone.
        guard ADB.isAvailable, !known.isEmpty, ConnectionPreference.current == .wireless else { return }
        for id in known.keys {
            if let device = devices.first(where: { $0.id == id }), device.hasWiFi { continue }
            if case .working = setup[id] { continue }
            await reconnect(id, force: false)
        }
    }

    /// One reconnect attempt for a remembered phone (respecting backoff unless `force`).
    @MainActor
    private func reconnect(_ id: String, force: Bool) async {
        guard let endpoint = known[id] else { return }
        if !force, let next = nextAttempt[id], Date() < next { return }
        if missingSince[id] == nil { missingSince[id] = Date() }
        let ok = await attempt(endpoint, id: id)
        if ok {
            failures[id] = nil
            nextAttempt[id] = nil
            missingSince[id] = nil
        } else {
            let n = (failures[id] ?? 0) + 1
            failures[id] = n
            // Just dropped off: keep trying every round; later, back off to every 30 s.
            nextAttempt[id] = recentlyLost(id) ? nil : Date().addingTimeInterval(min(8 * pow(2, Double(n - 1)), 30))
        }
    }

    @MainActor
    private func attempt(_ endpoint: Endpoint, id: String) async -> Bool {
        var address = endpoint.address
        let ip = Self.host(of: address) ?? endpoint.ip
        if endpoint.method == "tls" {
            // Wireless debugging picks a new port each time it's turned on; look it up — adb's discovery,
            // then macOS's (either can miss it on some networks).
            if let service = await mdnsConnectService(ip: ip, hardwareSerial: id) {
                address = service.address
            } else if let found = await bonjourConnectAddress(serial: id) {
                address = found
            }
        }
        if Self.host(of: address) != nil, await connect(address) { return true }
        // The saved port no longer answers and the new one wasn't announced: look for it on the phone itself.
        guard endpoint.method == "tls", let ip else { return false }
        let interval = searchInterval(id)
        if let last = lastPortSearch[id], Date().timeIntervalSince(last) < interval { return false }
        // Only a phone that's on the network counts as a search (so it's searched as soon as it's back).
        guard await LocalNetwork.probe(ip) == .reachable else { return false }
        lastPortSearch[id] = Date()
        guard await PortFinder.findWirelessDebugging(on: ip, serial: id) != nil else { return false }
        await DeviceStore.shared.refresh() // the new address is remembered as the phone's Wi‑Fi link appears
        return true
    }

    /// The address macOS's Bonjour finds for this phone's Wireless debugging, if it's announcing.
    @MainActor
    private func bonjourConnectAddress(serial: String) async -> String? {
        for name in connectWatcher?.names ?? [] where AndroidDevice.hardwareSerial(fromMDNSName: name) == serial {
            if let address = await Bonjour.address(of: name, type: WirelessPairing.connectType, timeout: 2) { return address }
        }
        return nil
    }

    // MARK: - Helpers

    @MainActor
    private func remember(_ id: String, _ endpoint: Endpoint) {
        // One entry per phone and per address.
        known = known.filter { $0.key == id || $0.value.address != endpoint.address }
        known[id] = endpoint
        if let data = try? JSONEncoder().encode(known) { UserDefaults.standard.set(data, forKey: storeKey) }
    }

    /// Disconnects the phone's Wi‑Fi link and stops reconnecting to it.
    @MainActor
    func forget(_ device: AndroidDevice) async {
        known[device.id] = nil
        setup[device.id] = nil
        missingSince[device.id] = nil
        lastPortSearch[device.id] = nil
        optedOut.insert(device.id) // the user chose the cable for this phone; respect that from now on
        if let data = try? JSONEncoder().encode(known) { UserDefaults.standard.set(data, forKey: storeKey) }
        for link in device.links where link.kind == .wifi {
            _ = try? await ADB.run(["disconnect", link.serial], timeout: 5)
        }
        await DeviceStore.shared.refresh()
    }

    /// "Connect" on a saved device: try reaching it on Wi‑Fi right away (ignoring backoff).
    func reconnectNow(_ id: String) async {
        failures[id] = nil
        nextAttempt[id] = nil
        await reconnect(id, force: true)
        await DeviceStore.shared.refresh()
    }

    /// Part of removing a saved device: drop everything Wi‑Fi related and disconnect its Wi‑Fi links.
    func removeDevice(_ id: String, extraSerials: [String] = []) async {
        let address = known[id]?.address
        known[id] = nil
        setup[id] = nil
        failures[id] = nil
        nextAttempt[id] = nil
        autoAttempted.remove(id)
        optedOut.remove(id)
        if let data = try? JSONEncoder().encode(known) { UserDefaults.standard.set(data, forKey: storeKey) }
        var serials = Set(devices.first { $0.id == id }?.links.filter { $0.kind == .wifi }.map(\.serial) ?? [])
        if let address { serials.insert(address) }
        serials.formUnion(extraSerials.filter { AndroidDevice.Kind.of($0) == .wifi })
        for serial in serials { _ = try? await ADB.run(["disconnect", serial], timeout: 5) }
    }

    @MainActor
    func forgetAll() async {
        let ids = Array(known.keys)
        known = [:]
        UserDefaults.standard.removeObject(forKey: storeKey)
        for id in ids {
            if let device = devices.first(where: { $0.id == id }) {
                for link in device.links where link.kind == .wifi {
                    _ = try? await ADB.run(["disconnect", link.serial], timeout: 5)
                }
            }
        }
        await DeviceStore.shared.refresh()
    }

    /// Clears a failed state and tries again.
    @MainActor
    func retry(_ device: AndroidDevice) async {
        optedOut.remove(device.id) // asking for Wi‑Fi again lifts an earlier "Disconnect Wi‑Fi"
        setup[device.id] = nil
        await enableWireless(device)
    }

    func isKnown(_ device: AndroidDevice) -> Bool { known[device.id] != nil }

    /// `adb connect`; true once the link is up and authorized.
    private func connect(_ address: String, recovering: Bool = true) async -> Bool {
        let started = Date()
        guard let r = try? await ADB.run(["connect", address], timeout: 8) else { return false }
        let elapsed = Date().timeIntervalSince(started)
        let out = r.combined.lowercased()
        guard out.contains("connected to") && !out.contains("failed") && !out.contains("cannot") else {
            lastConnectError = out
            // macOS may be refusing adb's server rather than A2M (see LocalNetwork): fix that and retry.
            if recovering, Self.blockedByPrivacy(out), let ip = Self.host(of: address),
               await LocalNetwork.recover(ip: ip, reason: out, elapsed: elapsed) == .restartedADB {
                return await connect(address, recovering: false)
            }
            return false
        }
        // Give adb a moment to authenticate, then confirm it's usable.
        for _ in 0..<6 {
            if let list = try? await ADB.run(["devices"], timeout: 5),
               list.stdout.split(separator: "\n").contains(where: { $0.hasPrefix(address + "\t") && $0.hasSuffix("device") }) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return false
    }

    /// macOS Local Network privacy shows up as "not permitted" / "no route to host" on LAN connects.
    nonisolated static func blockedByPrivacy(_ error: String) -> Bool {
        let error = error.lowercased()
        return error.contains("not permitted") || error.contains("no route to host")
    }

    struct MDNSService { let name: String; let type: String; let address: String }

    /// The Wireless-debugging "connect" service for a phone, matched by IP or hardware serial.
    private func mdnsConnectService(ip: String?, hardwareSerial: String?) async -> MDNSService? {
        guard let r = try? await ADB.run(["mdns", "services"], timeout: 5), r.ok else { return nil }
        let services: [MDNSService] = r.stdout.split(separator: "\n").compactMap { line in
            let parts = line.split(whereSeparator: { $0 == "\t" || $0 == " " }).map(String.init)
            guard parts.count >= 3, parts[1].hasPrefix("_adb-tls-connect") else { return nil }
            return MDNSService(name: parts[0], type: parts[1], address: parts[parts.count - 1])
        }
        return services.first { s in
            if let ip, s.address.hasPrefix(ip + ":") { return true }
            if let hw = hardwareSerial, AndroidDevice.hardwareSerial(fromMDNSName: s.name) == hw { return true }
            return false
        }
    }

    /// The phone's Wi‑Fi IPv4 address (the interface isn't always called wlan0).
    private func wifiAddress(serial: String) async -> String? {
        guard let r = try? await ADB.run(["shell", "ip -o -4 addr show"], serial: serial, timeout: 10) else { return nil }
        let candidates: [(iface: String, ip: String)] = r.stdout.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard let i = parts.firstIndex(of: "inet"), i + 1 < parts.count, parts.count > 1 else { return nil }
            let ip = String(parts[i + 1].split(separator: "/")[0])
            return ip.hasPrefix("127.") ? nil : (parts[1], ip)
        }
        return (candidates.first { $0.iface.hasPrefix("wlan") }
            ?? candidates.first { !$0.iface.hasPrefix("rmnet") && !$0.iface.hasPrefix("dummy") && !$0.iface.hasPrefix("ccmni") })?.ip
    }
}
