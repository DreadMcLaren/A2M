import dnssd
import Foundation
import Network

/// Finding phones on the local network with macOS's own Bonjour (mDNSResponder).
///
/// adb has its own mDNS discovery, but on macOS it often misses a phone (several network interfaces, a
/// network change, the adb server started before Wi‑Fi was up). macOS's Bonjour is what every Mac app
/// relies on, so A2M looks both ways and uses whichever sees the phone first.
enum Bonjour {
    /// Watches the network for one kind of service (e.g. Wireless debugging's pairing service) and reports
    /// the names currently announced. Main-thread only.
    final class Watcher {
        private let browser: NWBrowser
        private(set) var names: Set<String> = []
        var onChange: ((Set<String>) -> Void)?

        init(type: String) {
            browser = NWBrowser(for: .bonjour(type: type, domain: nil), using: .tcp)
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                let names = Set(results.compactMap { result -> String? in
                    if case let .service(name, _, _, _) = result.endpoint { return name }
                    return nil
                })
                guard let self, names != self.names else { return }
                self.names = names
                self.onChange?(names)
            }
            browser.start(queue: .main)
        }

        func stop() {
            browser.browseResultsChangedHandler = nil
            browser.cancel()
            onChange = nil
        }

        deinit { browser.cancel() }
    }

    /// The IPv4 address and port of an announced service ("192.168.1.20:37099"), or nil if it can't be
    /// worked out within `timeout`. Only looks the service up; never connects to it (a stray connection
    /// to a pairing service could count as a failed pairing on the phone).
    static func address(of name: String, type: String, timeout: TimeInterval = 3) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: resolve(name: name, type: type, timeout: timeout))
            }
        }
    }

    private final class Lookup {
        var target: String?
        var port: UInt16 = 0
        var ipv4: String?
    }

    private static func resolve(name: String, type: String, timeout: TimeInterval) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        let lookup = Lookup()
        let context = Unmanaged.passUnretained(lookup).toOpaque()
        let fullType = type.hasSuffix(".") ? type : type + "."

        // 1. The service's host name and port.
        var resolveRef: DNSServiceRef?
        let resolveError = DNSServiceResolve(&resolveRef, 0, 0, name, fullType, "local.", { _, _, _, error, _, host, port, _, _, context in
            guard error == kDNSServiceErr_NoError, let host, let context else { return }
            let lookup = Unmanaged<Lookup>.fromOpaque(context).takeUnretainedValue()
            lookup.target = String(cString: host)
            lookup.port = UInt16(bigEndian: port)
        }, context)
        guard resolveError == kDNSServiceErr_NoError, let resolveRef else { return nil }
        let found = wait(resolveRef, until: deadline) { lookup.target != nil }
        DNSServiceRefDeallocate(resolveRef)
        guard found, let target = lookup.target, lookup.port != 0 else { return nil }

        // 2. That host's IPv4 address (adb takes an address, not a .local name).
        var addressRef: DNSServiceRef?
        let addressError = DNSServiceGetAddrInfo(&addressRef, 0, 0, DNSServiceProtocol(kDNSServiceProtocol_IPv4), target,
                                                 { _, _, _, error, _, address, _, context in
            guard error == kDNSServiceErr_NoError, let address, let context,
                  address.pointee.sa_family == sa_family_t(AF_INET) else { return }
            var sin = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &sin.sin_addr, &text, socklen_t(INET_ADDRSTRLEN)) != nil else { return }
            Unmanaged<Lookup>.fromOpaque(context).takeUnretainedValue().ipv4 = String(cString: text)
        }, context)
        guard addressError == kDNSServiceErr_NoError, let addressRef else { return nil }
        _ = wait(addressRef, until: deadline) { lookup.ipv4 != nil }
        DNSServiceRefDeallocate(addressRef)
        guard let ip = lookup.ipv4 else { return nil }
        return "\(ip):\(lookup.port)"
    }

    /// Feeds a lookup its answers until `done` or the deadline.
    private static func wait(_ ref: DNSServiceRef, until deadline: Date, done: () -> Bool) -> Bool {
        let fd = DNSServiceRefSockFD(ref)
        guard fd >= 0 else { return false }
        while !done() {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return false }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, Int32(min(remaining, 60) * 1000)) > 0,
                  DNSServiceProcessResult(ref) == kDNSServiceErr_NoError else { return false }
        }
        return true
    }
}
