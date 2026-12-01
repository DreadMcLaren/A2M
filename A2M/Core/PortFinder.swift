import Darwin
import Foundation

/// Finds a paired phone's Wireless debugging port without relying on its network announcements.
///
/// Wireless debugging listens on a new random port each time it starts, and normally announces it over
/// mDNS. Some networks — and phones saving power — drop those announcements, which left A2M unable to
/// reconnect after the phone's Wireless debugging restarted. Android takes the port from Linux's ephemeral
/// range, so A2M checks that range on the phone's own address (connection attempts only, nothing is sent),
/// then confirms the port with `adb connect`, which only succeeds for a Mac the phone has paired with,
/// and checks the phone's serial number so a different device that took the address is never used.
enum PortFinder {
    /// Linux's default ephemeral port range, where Android's Wireless debugging port comes from.
    static let range: ClosedRange<UInt16> = 32768...60999

    /// Where Wireless debugging's port almost always is. It asks the kernel for any free port, and Linux
    /// hands those out from the odd ports of the range's lower half first (the other half and the even
    /// ports are kept for outgoing connections), so this quarter of the range is searched first.
    static let likelyPorts: [UInt16] = {
        let half = range.lowerBound + (range.upperBound - range.lowerBound) / 2
        return (range.lowerBound...half).filter { $0 % 2 == 1 }
    }()
    /// The rest of the range, searched only if the likely ports have nothing.
    static let otherPorts: [UInt16] = {
        let likely = Set(likelyPorts)
        return range.filter { !likely.contains($0) }
    }()

    /// TCP ports accepting connections on `ip` among `ports`. Runs off the main thread.
    static func openPorts(on ip: String, ports: [UInt16] = Array(range),
                          batch: Int = 512, timeout: TimeInterval = 1.2) async -> [UInt16] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: scan(ip, ports: ports, batch: batch, timeout: timeout))
            }
        }
    }

    private static func scan(_ ip: String, ports: [UInt16], batch: Int, timeout: TimeInterval) -> [UInt16] {
        var base = sockaddr_in()
        base.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        base.sin_family = sa_family_t(AF_INET)
        guard inet_pton(AF_INET, ip, &base.sin_addr) == 1 else { return [] }
        let batch = max(16, min(batch, allowedSockets()))
        var open: [UInt16] = []
        var next = 0
        while next < ports.count {
            let chunk = Array(ports[next..<min(next + batch, ports.count)])
            next += chunk.count
            open += scanBatch(base, ports: chunk, timeout: timeout)
        }
        return open.sorted()
    }

    /// Starts a connection to each port at once, then waits (up to `timeout`) for the answers.
    private static func scanBatch(_ base: sockaddr_in, ports: [UInt16], timeout: TimeInterval) -> [UInt16] {
        var fds: [Int32] = []
        var fdPorts: [Int32: UInt16] = [:]
        var open: [UInt16] = []
        defer { for fd in fds { close(fd) } }
        var on: Int32 = 1
        for port in ports {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { break } // out of sockets: scan what we have
            fds.append(fd)
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            var address = base
            address.sin_port = port.bigEndian
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            if result == 0 { open.append(port); continue }
            if errno == EINPROGRESS { fdPorts[fd] = port }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while !fdPorts.isEmpty {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            var pfds = fdPorts.keys.map { pollfd(fd: $0, events: Int16(POLLOUT), revents: 0) }
            guard poll(&pfds, nfds_t(pfds.count), Int32(remaining * 1000)) > 0 else { break }
            for pfd in pfds where pfd.revents != 0 {
                var error: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(pfd.fd, SOL_SOCKET, SO_ERROR, &error, &length)
                if error == 0, let port = fdPorts[pfd.fd] { open.append(port) }
                fdPorts[pfd.fd] = nil
            }
        }
        return open
    }

    /// How many sockets a batch may use: raises this process's open-file limit if it's low (apps start at 256).
    private static func allowedSockets() -> Int {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return 128 }
        let wanted: rlim_t = 4096
        if limit.rlim_cur < wanted {
            var raised = limit
            raised.rlim_cur = min(wanted, limit.rlim_max)
            if setrlimit(RLIMIT_NOFILE, &raised) == 0 { limit = raised }
        }
        // Leave plenty for everything else the app has open.
        return max(16, min(512, Int(limit.rlim_cur) / 4))
    }

    /// The phone's Wireless debugging address ("ip:port") found on `ip`, connected through adb, or nil.
    /// `serial`: the phone's hardware serial, when known — a device that answers with a different one is
    /// disconnected again and not used.
    static func findWirelessDebugging(on ip: String, serial: String?) async -> String? {
        guard await LocalNetwork.probe(ip) == .reachable else { return nil } // not there: don't bother
        // Connections adb already has are never dropped here (one may be mirroring); one to this phone is
        // simply the answer.
        let existing = await connectedAddresses(on: ip)
        for ports in [likelyPorts, otherPorts] {
            let candidates = await openPorts(on: ip, ports: ports)
            if let found = await firstWirelessDebugging(ip, candidates, existing: existing, serial: serial) { return found }
        }
        return nil
    }

    private static func firstWirelessDebugging(_ ip: String, _ candidates: [UInt16], existing: Set<String>,
                                               serial: String?) async -> String? {
        for port in candidates.prefix(12) { // a phone has very few open ports; never try many
            let address = "\(ip):\(port)"
            // Only a port that answers like adb: pointing adb at another service leaves it retrying forever.
            guard await speaksADB(ip, port: port) else { continue }
            if existing.contains(address) {
                if await isUsable(address, serial: serial) { return address }
                continue
            }
            let r = try? await ADB.run(["connect", address], timeout: 8)
            let out = r?.combined.lowercased() ?? ""
            if out.contains("connected to"), !out.contains("failed"), !out.contains("cannot"),
               await isUsable(address, serial: serial) {
                return address
            }
            _ = try? await ADB.run(["disconnect", address], timeout: 5) // not it: don't leave adb retrying
        }
        return nil
    }

    /// Whether `ip:port` answers the adb hello (CNXN) like adbd: with CNXN, AUTH or — for Wireless
    /// debugging — STLS (start TLS). Nothing more is sent; the connection is closed straight after.
    static func speaksADB(_ ip: String, port: UInt16, timeout: TimeInterval = 2) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: helloBlocking(ip, port: port, timeout: timeout))
            }
        }
    }

    private static func helloBlocking(_ ip: String, port: UInt16, timeout: TimeInterval) -> Bool {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &address.sin_addr) == 1 else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if result != 0 {
            guard errno == EINPROGRESS else { return false }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&pfd, 1, Int32(timeout * 1000)) > 0 else { return false }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length)
            guard error == 0 else { return false }
        }
        _ = fcntl(fd, F_SETFL, flags) // blocking again, with time limits
        var limit = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - Double(Int(timeout))) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))

        // adb's packet: six little-endian 32-bit words (command, arg0, arg1, length, checksum, magic), then data.
        let cnxn: UInt32 = 0x4E58_4E43, auth: UInt32 = 0x4854_5541, stls: UInt32 = 0x534C_5453
        let payload = Array("host::\0".utf8)
        var packet = Data()
        let checksum: UInt32 = payload.reduce(0) { $0 &+ UInt32($1) }
        let words: [UInt32] = [cnxn, 0x0100_0001, 256 * 1024, UInt32(payload.count), checksum, cnxn ^ 0xFFFF_FFFF]
        for word in words {
            withUnsafeBytes(of: word.littleEndian) { packet.append(contentsOf: $0) }
        }
        packet.append(contentsOf: payload)
        let sent = packet.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        guard sent == packet.count else { return false }
        var header = [UInt8](repeating: 0, count: 24)
        var got = 0
        while got < header.count {
            let wanted = 24 - got
            let n = header.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, wanted, 0) }
            guard n > 0 else { return false }
            got += n
        }
        let command = UInt32(header[0]) | UInt32(header[1]) << 8 | UInt32(header[2]) << 16 | UInt32(header[3]) << 24
        let magic = UInt32(header[20]) | UInt32(header[21]) << 8 | UInt32(header[22]) << 16 | UInt32(header[23]) << 24
        return [cnxn, auth, stls].contains(command) && magic == command ^ 0xFFFF_FFFF
    }

    /// Addresses on `ip` adb is connected to (or trying to reach) right now.
    private static func connectedAddresses(on ip: String) async -> Set<String> {
        guard let list = try? await ADB.run(["devices"], timeout: 5) else { return [] }
        return Set(list.stdout.split(separator: "\n").compactMap { line in
            let serial = line.split(separator: "\t").first.map(String.init) ?? ""
            return serial.hasPrefix(ip + ":") ? serial : nil
        })
    }

    /// The connection is authorized (paired) and, if a serial is given, it's that phone.
    private static func isUsable(_ address: String, serial: String?) async -> Bool {
        var authorized = false
        for _ in 0..<6 {
            if let list = try? await ADB.run(["devices"], timeout: 5) {
                let ready = list.stdout.split(separator: "\n").filter { $0.hasSuffix("device") }
                    .compactMap { $0.split(separator: "\t").first.map(String.init) }
                if ready.contains(address) { authorized = true; break }
                // adb keeps one connection per phone: already connected under its announced name, adb
                // drops this one as a duplicate. That's the phone connected all the same.
                if let serial, !serial.isEmpty,
                   ready.contains(where: { AndroidDevice.hardwareSerial(fromMDNSName: $0) == serial }) { return true }
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        guard authorized else { return false }
        guard let serial, !serial.isEmpty else { return true }
        let r = try? await ADB.run(["shell", "getprop ro.serialno"], serial: address, timeout: 8)
        return r?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == serial
    }
}
