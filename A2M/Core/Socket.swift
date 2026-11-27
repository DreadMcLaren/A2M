import Darwin
import Foundation

enum SocketError: LocalizedError {
    case create, connect(Int32), closed, write

    var errorDescription: String? {
        switch self {
        case .create: return "Could not create socket"
        case .connect(let e): return "Could not connect (errno \(e))"
        case .closed: return "Connection closed"
        case .write: return "Could not send data"
        }
    }
}

/// Minimal blocking TCP socket to localhost, used for the adb-forwarded scrcpy streams.
final class TCPSocket {
    private let fd: Int32
    private let lock = NSLock()
    private var isClosed = false

    init(port: UInt16) throws {
        fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.create }
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            let e = errno
            Darwin.close(fd)
            throw SocketError.connect(e)
        }
    }

    deinit {
        close()
        Darwin.close(fd)
    }

    func readExactly(_ count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        var offset = 0
        let fd = self.fd
        try data.withUnsafeMutableBytes { (buf: UnsafeMutableRawBufferPointer) in
            let base = buf.baseAddress!
            while offset < count {
                let n = Darwin.recv(fd, base + offset, count - offset, 0)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw SocketError.closed
                }
            }
        }
        return data
    }

    func write(_ data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        guard !isClosed else { throw SocketError.closed }
        let fd = self.fd
        try data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            guard let base = buf.baseAddress else { return }
            var offset = 0
            while offset < buf.count {
                let n = Darwin.send(fd, base + offset, buf.count - offset, 0)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw SocketError.write
                }
            }
        }
    }

    /// Unblocks any pending reads; safe to call from any thread, multiple times.
    func close() {
        lock.lock(); defer { lock.unlock() }
        guard !isClosed else { return }
        isClosed = true
        Darwin.shutdown(fd, SHUT_RDWR)
    }
}

extension Data {
    func be16(_ offset: Int) -> UInt16 {
        UInt16(self[startIndex + offset]) << 8 | UInt16(self[startIndex + offset + 1])
    }

    func be32(_ offset: Int) -> UInt32 {
        var v: UInt32 = 0
        for i in 0..<4 { v = v << 8 | UInt32(self[startIndex + offset + i]) }
        return v
    }

    func be64(_ offset: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 { v = v << 8 | UInt64(self[startIndex + offset + i]) }
        return v
    }

    mutating func appendBE<T: FixedWidthInteger>(_ value: T) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }
}
