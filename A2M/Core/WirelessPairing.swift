import AppKit
import CoreImage.CIFilterBuiltins
import Foundation
import Observation

/// QR-code and code-based Wireless debugging pairing (Android 11+), plus direct connect.
///
/// The phone announces itself on the network while its pairing screen is open. A2M looks for it two
/// ways at once — macOS's Bonjour and adb's own discovery — and uses whichever sees it first, because
/// either can miss it on some networks. A QR pairing that fails on a network hiccup is retried while the
/// phone is still showing its pairing screen (the code is A2M's own, so it can't be wrong).
@Observable
final class WirelessPairing {
    enum Status: Equatable {
        case idle
        case waiting
        case working(String)
        case success(String)
        case failure(String)
        /// Paired, but the phone's connection port couldn't be found on the network (its announcements
        /// don't reach this Mac): the user enters the port shown on the phone. Holds the phone's IP.
        case needsPort(String)
    }

    /// Why the last port the user entered didn't connect (shown with the port field).
    private(set) var portProblem: String?

    private(set) var status: Status = .idle
    let qrImage: NSImage
    /// A phone showing "Pair device with pairing code" right now, found on the network ("ip:port"), so
    /// only the six-digit code needs typing. Nil if none (or more than one, which would be a guess).
    private(set) var foundPairingAddress: String?

    @ObservationIgnored private let serviceName: String
    @ObservationIgnored private let password: String
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var discoveryTask: Task<Void, Never>?
    @ObservationIgnored private var pairingWatcher: Bonjour.Watcher?

    static let pairingType = "_adb-tls-pairing._tcp"
    static let connectType = "_adb-tls-connect._tcp"

    init() {
        let alphabet = Array("abcdefghijkmnpqrstuvwxyz23456789")
        serviceName = "a2m-" + String((0..<8).map { _ in alphabet.randomElement()! })
        password = String((0..<10).map { _ in alphabet.randomElement()! })
        qrImage = Self.makeQR("WIFI:T:ADB;S:\(serviceName);P:\(password);;")
    }

    deinit {
        task?.cancel()
        discoveryTask?.cancel()
        pairingWatcher?.stop()
    }

    private struct Service { let name: String; let type: String; let address: String }

    /// What adb's own discovery sees.
    private static func adbServices() async -> [Service] {
        guard let r = try? await ADB.run(["mdns", "services"], timeout: 5), r.ok else { return [] }
        return r.stdout.split(separator: "\n").compactMap { line in
            let parts = line.split(whereSeparator: { $0 == "\t" || $0 == " " }).map(String.init)
            guard parts.count >= 3, parts[1].hasPrefix("_adb") else { return nil }
            return Service(name: parts[0], type: parts[1], address: parts[parts.count - 1])
        }
    }

    /// Where a pairing service with this name is, by either kind of discovery (nil if neither sees it).
    @MainActor
    private func pairingAddress(named name: String) async -> String? {
        if pairingWatcher?.names.contains(name) == true,
           let address = await Bonjour.address(of: name, type: Self.pairingType) { return address }
        return await Self.adbServices().first { $0.name == name && $0.type.contains("pairing") }?.address
    }

    /// Whether the phone still shows its pairing screen (still announcing the service).
    @MainActor
    private func stillAnnounced(_ name: String) async -> Bool {
        if pairingWatcher?.names.contains(name) == true { return true }
        return await Self.adbServices().contains { $0.name == name && $0.type.contains("pairing") }
    }

    @MainActor
    private func watchPairingServices() {
        if pairingWatcher == nil { pairingWatcher = Bonjour.Watcher(type: Self.pairingType) }
    }

    // MARK: QR flow

    func startQRListening() {
        task?.cancel()
        status = .waiting
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            self.watchPairingServices()
            while !Task.isCancelled {
                if let address = await self.pairingAddress(named: self.serviceName) {
                    if await self.pair(address: address, code: self.password, retryWhile: self.serviceName) { return }
                    // Failed: keep listening, so scanning the code again just works. First wait for the
                    // phone to leave the pairing screen it failed on (the message stays up meanwhile).
                    while !Task.isCancelled, await self.stillAnnounced(self.serviceName) {
                        try? await Task.sleep(for: .seconds(1))
                    }
                    continue
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Listens for the QR code unless it already is (keeps a failure message on screen meanwhile).
    func ensureQRListening() {
        if task == nil { startQRListening() }
    }

    func stop() {
        task?.cancel()
        task = nil
        stopCodeDiscovery()
        pairingWatcher?.stop()
        pairingWatcher = nil
    }

    // MARK: Code flow

    /// Looks for a phone showing its pairing-code screen, to fill in its address.
    func startCodeDiscovery() {
        discoveryTask?.cancel()
        discoveryTask = Task { @MainActor [weak self] in
            self?.watchPairingServices()
            while !Task.isCancelled {
                guard let self else { return }
                // Bonjour first; adb's discovery as well, in case Bonjour misses it.
                var names = self.pairingWatcher?.names ?? []
                let adb = await Self.adbServices().filter { $0.type.contains("pairing") }
                names.formUnion(adb.map(\.name))
                // QR pairings (A2M's own codes, named a2m-…) aren't a phone showing its pairing code.
                names = names.filter { !$0.hasPrefix("a2m-") }
                var found: String?
                if names.count == 1, let name = names.first {
                    found = await Bonjour.address(of: name, type: Self.pairingType)
                        ?? adb.first { $0.name == name }?.address
                }
                if !Task.isCancelled, found != self.foundPairingAddress { self.foundPairingAddress = found }
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }

    func stopCodeDiscovery() {
        discoveryTask?.cancel()
        discoveryTask = nil
    }

    func pairWithCode(address: String, code: String) {
        task?.cancel()
        let address = address.trimmingCharacters(in: .whitespaces)
        let code = code.filter { !$0.isWhitespace }
        task = Task { @MainActor [weak self] in
            _ = await self?.pair(address: address, code: code, retryWhile: nil)
        }
    }

    func connect(address: String) {
        task?.cancel()
        var addr = address.trimmingCharacters(in: .whitespaces)
        if !addr.contains(":") { addr += ":5555" }
        status = .working("Connecting to \(addr)…")
        task = Task { @MainActor [weak self] in
            let r = try? await ADB.run(["connect", addr], timeout: 15)
            let out = r?.combined ?? ""
            if out.contains("connected to") && !out.contains("failed") {
                self?.status = .success("Connected to \(addr)")
            } else {
                self?.status = .failure(Self.explain(out, pairing: false))
            }
        }
    }

    /// Pairs, then connects. `retryWhile`: the QR flow's service name — a failure that looks like the
    /// network (not a wrong code) is tried again while the phone still shows its pairing screen.
    @MainActor @discardableResult
    private func pair(address: String, code: String, retryWhile service: String?) async -> Bool {
        var address = address
        var out = ""
        var restartedADB = false
        for attempt in 1...3 {
            status = .working(attempt == 1 ? "Pairing…" : "Pairing (try \(attempt))…")
            let mark = LocalNetwork.logMark()
            let started = Date()
            let r = try? await ADB.run(["pair", address, code], timeout: 20)
            let elapsed = Date().timeIntervalSince(started)
            out = r?.combined ?? ""
            if out.lowercased().contains("successfully paired") { break }
            guard !Task.isCancelled else { return false }
            // adb only says "protocol fault"; its log has the real reason (e.g. "No route to host").
            let reason = LocalNetwork.adbReason(for: address, since: mark)
            if let reason { out += "\n" + reason }
            if !restartedADB, let ip = address.split(separator: ":").first.map(String.init) {
                switch await LocalNetwork.recover(ip: ip, reason: reason, elapsed: elapsed) {
                case .restartedADB:
                    // macOS was refusing adb's server, not A2M: it runs as A2M now, so try again.
                    restartedADB = true
                    status = .working("Letting adb reach your network…")
                    continue
                case .adbBlockedWhileMirroring:
                    status = .failure(LocalNetwork.adbBlockedWhileMirroringMessage)
                    return false
                case .appBlocked:
                    status = .failure(WirelessManager.localNetworkMessage)
                    return false
                case .unreachable:
                    status = .failure(LocalNetwork.unreachableMessage)
                    return false
                case .other:
                    break
                }
            }
            guard let service, attempt < 3, Self.isTransient(out) else { break }
            try? await Task.sleep(for: .seconds(1))
            // Still on the pairing screen? (Its port can change if it restarted.)
            guard await stillAnnounced(service), let again = await pairingAddress(named: service) else { break }
            address = again
        }
        guard out.lowercased().contains("successfully paired") else {
            status = .failure(Self.explain(out, pairing: true, qr: service != nil))
            return false
        }
        status = .working("Paired! Connecting…")
        await connectAfterPairing(host: address.split(separator: ":").first.map(String.init) ?? address, pairOutput: out)
        return true
    }

    /// After pairing the phone announces its connect service; adb often connects by itself, but help it
    /// along with whichever discovery sees the service.
    @MainActor
    private func connectAfterPairing(host: String, pairOutput: String) async {
        // adb reports the phone's identity ("guid=adb-XXXX"); its connect service is named after it.
        var guid: String?
        if let r = pairOutput.range(of: #"guid=([^\]\s]+)"#, options: .regularExpression) {
            guid = String(pairOutput[r].dropFirst(5))
        }
        let connectWatcher = Bonjour.Watcher(type: Self.connectType)
        defer { connectWatcher.stop() }
        for _ in 0..<8 {
            if Task.isCancelled { return }
            var address = await Self.adbServices().first { s in
                s.type.contains("connect") && (s.address.hasPrefix(host + ":") || (guid.map { s.name.hasPrefix($0) } ?? false))
            }?.address
            if address == nil {
                for name in connectWatcher.names where guid.map({ name.hasPrefix($0) }) ?? true {
                    if let a = await Bonjour.address(of: name, type: Self.connectType, timeout: 2), a.hasPrefix(host + ":") {
                        address = a
                        break
                    }
                }
            }
            if let address { _ = try? await ADB.run(["connect", address], timeout: 10) }
            if let devices = try? await ADB.run(["devices"], timeout: 5),
               devices.stdout.split(separator: "\n").contains(where: { line in
                   (line.contains(host + ":") || (guid.map { line.contains($0) } ?? false)) && line.hasSuffix("device")
               }) {
                status = .success("Your device is connected over Wi‑Fi.")
                return
            }
            try? await Task.sleep(for: .seconds(1))
        }
        // Its connection port never showed up: some networks (and phones saving power) drop the
        // announcements. Look for it on the phone directly; failing that, ask for the port it shows.
        status = .working("Finding the phone's connection port…")
        let serial = guid.flatMap { AndroidDevice.hardwareSerial(fromMDNSName: $0) }
        if await PortFinder.findWirelessDebugging(on: host, serial: serial) != nil, !Task.isCancelled {
            status = .success("Your device is connected over Wi‑Fi.")
            await DeviceStore.shared.refresh()
            return
        }
        if Task.isCancelled { return }
        portProblem = nil
        status = .needsPort(host)
    }

    /// Connects to the paired phone at the port the user read off its Wireless debugging screen.
    func connect(host: String, port: String) {
        guard let number = UInt16(port.trimmingCharacters(in: .whitespaces)), number > 0 else {
            portProblem = "Enter the number after the colon, like 41234."
            return
        }
        task?.cancel()
        let address = "\(host):\(number)"
        portProblem = nil
        status = .working("Connecting to \(address)…")
        task = Task { @MainActor [weak self] in
            let r = try? await ADB.run(["connect", address], timeout: 15)
            let out = r?.combined ?? ""
            guard let self, !Task.isCancelled else { return }
            if out.contains("connected to") && !out.contains("failed") && !out.contains("cannot") {
                self.status = .success("Your device is connected over Wi‑Fi.")
                await DeviceStore.shared.refresh()
            } else {
                self.portProblem = Self.explain(out, pairing: false)
                self.status = .needsPort(host)
            }
        }
    }

    // MARK: Errors

    /// A failure worth trying again (the network), rather than a wrong code or a closed pairing screen.
    private static func isTransient(_ out: String) -> Bool {
        let text = out.lowercased()
        if WirelessManager.blockedByPrivacy(text) { return false }
        return text.isEmpty || text.contains("protocol fault") || text.contains("unable to start pairing")
            || text.contains("timed out") || text.contains("timeout") || text.contains("connection reset")
            || text.contains("connection was dropped") // the QR code's password is A2M's own: never wrong
    }

    /// adb's message, said plainly with what to do about it.
    static func explain(_ out: String, pairing: Bool, qr: Bool = false) -> String {
        let text = out.lowercased()
        if WirelessManager.blockedByPrivacy(text) { return WirelessManager.localNetworkMessage }
        if text.contains("wrong password") {
            if qr { return "Pairing was interrupted. Keep the phone's QR scanner open and scan the code again." }
            return "The phone didn't accept the code. Check the six digits (they change each time the pairing screen opens) and try again."
        }
        if text.contains("connection refused") {
            return pairing
                ? "The phone's pairing screen closed or moved to a new port. Open it again on the phone and retry."
                : "The phone isn't accepting connections there. Check that Wireless debugging is on and the address matches."
        }
        if text.isEmpty || text.contains("timed out") || text.contains("timeout") || text.contains("protocol fault")
            || text.contains("unable to start pairing") || text.contains("connection reset") || text.contains("host is down") {
            if qr {
                return "Couldn't reach the phone's pairing screen. Check both are on the same Wi‑Fi (not a guest network), then scan the code again."
            }
            return pairing
                ? "Couldn't reach the phone's pairing screen. Keep it open on the phone (its screen on), check both are on the same Wi‑Fi, then try again. Guest or public Wi‑Fi often blocks devices from reaching each other."
                : "Couldn't reach the phone. Make sure it's on the same Wi‑Fi as this Mac and its screen stays on, then try again. Guest or public Wi‑Fi often blocks devices from reaching each other."
        }
        if text.contains("failed to parse address") || text.contains("cannot parse") {
            return "That address doesn't look right. Use the IP address & port shown on the phone, like 192.168.1.20:37099."
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func makeQR(_ text: String) -> NSImage {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 12, y: 12)),
              let cg = CIContext().createCGImage(output, from: output.extent) else {
            return NSImage()
        }
        return NSImage(cgImage: cg, size: NSSize(width: output.extent.width / 2, height: output.extent.height / 2))
    }
}
