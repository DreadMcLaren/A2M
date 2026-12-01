import Darwin
import Foundation

/// macOS's Local Network privacy, as it affects adb.
///
/// macOS lets an app reach devices on the local network only with the user's OK, and judges adb's
/// background server as the app that started it. A server started by another app — or by an earlier copy
/// of A2M (an unsigned app counts as a new app after every update) — can be refused while A2M itself is
/// allowed: it then fails with "No route to host" although the phone is right there. adb only passes
/// "protocol fault" on to A2M, so the real reason is read from adb's own log.
enum LocalNetwork {
    enum Reach {
        /// A2M reached the phone (it answered, even if only to refuse the port).
        case reachable
        /// macOS refused at once: A2M itself isn't allowed on the local network.
        case blockedForApp
        /// No answer: the network itself (or the phone) didn't let it through.
        case unreachable
    }

    /// Tries a connection from A2M itself to `ip` (a closed port is fine — any answer proves the route).
    static func probe(_ ip: String, port: UInt16 = 9, timeout: TimeInterval = 2) async -> Reach {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: probeBlocking(ip, port: port, timeout: timeout))
            }
        }
    }

    private static func probeBlocking(_ ip: String, port: UInt16, timeout: TimeInterval) -> Reach {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &address.sin_addr) == 1 else { return .unreachable }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return .unreachable }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let started = Date()
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var error: Int32 = result == 0 ? 0 : errno
        if result != 0, error == EINPROGRESS {
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&pfd, 1, Int32(timeout * 1000)) > 0 else { return .unreachable } // no answer in time
            var length = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length)
        }
        switch error {
        case 0, ECONNREFUSED, ECONNRESET: return .reachable
        // macOS refuses a blocked app at once; a network that can't find the phone takes a while.
        case EHOSTUNREACH, EPERM, ENETUNREACH, EACCES:
            return Date().timeIntervalSince(started) < 0.5 ? .blockedForApp : .unreachable
        default: return .unreachable
        }
    }

    // MARK: adb's log

    private static var logURL: URL {
        let tmp = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        return URL(fileURLWithPath: tmp).appendingPathComponent("adb.\(getuid()).log")
    }

    /// Where adb's log ends now; pass it to `adbReason` after running adb.
    static func logMark() -> UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: logURL.path))?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    /// adb's own reason for failing to reach `address` since `mark` (e.g. "No route to host"), if it logged one.
    static func adbReason(for address: String, since mark: UInt64) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: logURL) else { return nil }
        defer { try? handle.close() }
        let end = (try? handle.seekToEnd()) ?? 0
        let start = end >= mark ? max(mark, end > 256_000 ? end - 256_000 : 0) : 0 // a new log: read it all
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd() else { return nil }
        let needle = "failed to connect to '\(address)': "
        let line = String(decoding: data, as: UTF8.self).split(separator: "\n").last { $0.contains(needle) }
        guard let line, let range = line.range(of: needle) else { return nil }
        // Some lines wrap the message in brackets ("…[failed to connect to '…': No route to host]").
        let reason = line[range.upperBound...].trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "]")))
        return reason.isEmpty ? nil : String(reason.prefix(200))
    }

    static func isBlockReason(_ reason: String) -> Bool {
        let r = reason.lowercased()
        return r.contains("no route to host") || r.contains("not permitted") || r.contains("permission denied")
    }

    // MARK: Recovery

    enum Diagnosis {
        /// adb's server was refused but A2M isn't: it was restarted, try again.
        case restartedADB
        /// Same, but a mirror window is using adb right now, so it wasn't restarted.
        case adbBlockedWhileMirroring
        /// A2M itself isn't allowed on the local network.
        case appBlocked
        /// Not a privacy block: the phone doesn't answer on the network at all (asleep, off Wi‑Fi, or the
        /// router keeps Wi‑Fi devices apart). adb reports this as "No route to host" too.
        case unreachable
        /// Not a privacy block (or not one A2M can fix).
        case other
    }

    @MainActor private static var lastRestart = Date.distantPast

    /// After adb failed to reach `ip` with `reason` (taking `elapsed` seconds): works out whether macOS is
    /// blocking adb's server rather than A2M, and if so restarts the server so it runs as this A2M.
    ///
    /// adb reports "No route to host" both for macOS's block and for a phone that missed the network's
    /// address lookup (common while it saves power). macOS refuses at once; a missed lookup takes seconds —
    /// so only a quick refusal can be the block, and a phone that answers A2M a moment later doesn't make
    /// a slow one look like it.
    @MainActor
    static func recover(ip: String, reason: String?, elapsed: TimeInterval) async -> Diagnosis {
        guard let reason, isBlockReason(reason) else { return .other }
        guard elapsed < 1.0 else { return await probe(ip) == .unreachable ? .unreachable : .other }
        switch await probe(ip) {
        case .blockedForApp: return .appBlocked
        case .unreachable: return .unreachable
        case .reachable: break
        }
        if MirrorManager.shared.hasLiveSession { return .adbBlockedWhileMirroring }
        // Once a minute at most: if a fresh server is refused too, restarting again won't help.
        guard Date().timeIntervalSince(lastRestart) > 60 else { return .other }
        lastRestart = Date()
        _ = try? await ADB.run(["kill-server"], timeout: 10)
        _ = try? await ADB.run(["start-server"], timeout: 15) // started by A2M: macOS judges it as A2M
        await DeviceStore.shared.refresh()
        return .restartedADB
    }

    static let unreachableMessage = "This Mac can see the phone on your network but can't reach it. Keep the phone unlocked with Wireless debugging open, and check both are on the same Wi‑Fi. If it keeps happening, your router may be keeping Wi‑Fi devices apart (often called client or AP isolation)."

    static let adbBlockedWhileMirroringMessage = "macOS is blocking adb's background service (started by another app or an earlier copy of A2M) from your network. Close A2M's mirror windows and try again: A2M restarts it so it's allowed."
}
