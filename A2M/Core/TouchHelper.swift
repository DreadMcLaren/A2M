import CryptoKit
import Foundation

/// A2M's touch helper on the phone (Helper/src/com/a2m/InputPacer.java, bundled as a2m-input.jar).
///
/// Touches sent straight to the phone are injected the moment they arrive. Over Wi‑Fi they arrive in
/// clumps (some Macs' Wi‑Fi goes quiet for ~100 ms a couple of times a second), so scrolling on the phone
/// stalls and jumps, and Android's fling speed comes out wrong. The helper gets every touch with the time
/// it was made on the Mac and replays it at that same spacing a small, measured delay later, stamped with
/// its true time: dragging is as even as on the phone itself, and flings match the gesture.
///
/// Thread-safe. If the helper can't start (it needs nothing special, but a phone could refuse), A2M keeps
/// sending touches the ordinary way.
final class TouchHelper: @unchecked Sendable {
    static let devicePath = "/data/local/tmp/a2m-input.jar"

    private let lock = NSLock()
    private var process: Process?
    private var stdin: FileHandle?
    private var ready = false
    private var stopped = false
    private var pingTimer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "a2m.touch-helper", qos: .userInteractive)

    /// True once the helper is running and taking touches.
    var isReady: Bool { lock.withLock { ready && !stopped } }

    /// Copies the helper to the phone and starts it. Returns once it's running (or has failed).
    func start(serial: String) async {
        guard let jar = Bundle.main.url(forResource: "a2m-input", withExtension: "jar"),
              let data = try? Data(contentsOf: jar) else { return }
        // Copy it only when the phone's copy differs: an earlier session's helper may still be running from it.
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let check = try? await ADB.run(["shell", "sha256sum \(Self.devicePath) 2>/dev/null"], serial: serial, timeout: 8)
        if check?.stdout.hasPrefix(hash) != true {
            guard let push = try? await ADB.run(["push", jar.path, Self.devicePath], serial: serial, timeout: 30), push.ok else { return }
            _ = try? await ADB.run(["shell", "chmod 600 \(Self.devicePath)"], serial: serial, timeout: 8) // for the shell user only
        }
        guard !lock.withLock({ stopped }) else { return }
        let started = AsyncStream<Bool>.makeStream()
        let (process, input): (Process, Pipe)
        do {
            (process, input) = try ADB.spawn(
                ["shell", "-T", "CLASSPATH=\(Self.devicePath)", "app_process", "/", "com.a2m.InputPacer"],
                serial: serial
            ) { [weak self] line in
                if line == "ready" { started.continuation.yield(true) }
                else if line.hasPrefix("error") { started.continuation.yield(false) }
                else if line.hasPrefix("warn"), line.contains("INJECT_EVENTS") || line.contains("SecurityException") {
                    // The phone won't let it inject (some phones need an extra developer setting): hand touches
                    // back to scrcpy, which shows the usual advice about that setting.
                    self?.lock.withLock { self?.ready = false }
                }
            }
        } catch {
            return
        }
        process.terminationHandler = { [weak self] _ in
            started.continuation.yield(false)
            self?.lock.withLock { self?.ready = false }
        }
        // If adb goes away, writing would raise SIGPIPE (which ends the app); make it a plain error instead.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let keep = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            self.process = process
            self.stdin = input.fileHandleForWriting
            return true
        }
        guard keep else { process.terminate(); return }

        // Wait for "ready" (a few seconds at most; a slow phone just keeps the ordinary path).
        let timeout = Task { try? await Task.sleep(for: .seconds(6)); started.continuation.yield(false) }
        var ok = false
        for await value in started.stream { ok = value; break }
        timeout.cancel()
        guard ok else { stop(); return }
        lock.withLock { ready = !stopped }
        startPings()
    }

    /// Lets the helper keep its estimate of the link up to date between gestures.
    private func startPings() {
        guard !lock.withLock({ stopped }) else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            self?.write("s \(Self.micros(ProcessInfo.processInfo.systemUptime))\n")
        }
        let keep = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            pingTimer = timer
            return true
        }
        guard keep else { return }
        timer.resume()
    }

    /// One touch. `time` is when it happened on the Mac's uptime clock (NSEvent.timestamp).
    /// `pacing` is the most delay a gesture starting with this touch may use to even out the link
    /// (0: inject as soon as it arrives — for clicks, where speed matters more than spacing).
    func touch(_ action: AndroidMotionAction, pointer: Int, x: Int32, y: Int32, width: UInt16, height: UInt16,
               time: TimeInterval, pacing: Double, display: Int) {
        let cap = Int64(max(0, pacing) * 1_000_000)
        write("t \(Self.micros(time)) \(action.rawValue) \(pointer) \(x) \(y) \(width) \(height) \(cap) \(display)\n")
    }

    /// Mouse-wheel scrolling at x/y (amounts in wheel notches, may be fractional), paced like touches.
    /// `spread`: seconds to spread it over in small steps, so a clicky wheel's notch glides (0 = at once).
    func wheel(x: Int32, y: Int32, width: UInt16, height: UInt16, h: Float, v: Float,
               time: TimeInterval, pacing: Double, display: Int, spread: Double) {
        let cap = Int64(max(0, pacing) * 1_000_000)
        let spreadMs = Int(max(0, min(0.5, spread)) * 1000)
        write("w \(Self.micros(time)) \(x) \(y) \(width) \(height) \(String(format: "%.4f", h)) \(String(format: "%.4f", v)) \(cap) \(display) \(spreadMs)\n")
    }

    /// Lifts every finger now, dropping anything still waiting to be replayed (something else took over).
    func interrupt() { write("c\n") }

    /// Hands the phone a step for putting back something A2M changed (nil clears it). If the session ends
    /// without a normal goodbye (the link dropped, the Mac app crashed), the phone runs these itself.
    func setCleanup(_ key: String, script: String?) {
        write("x \(key) " + (script.map { Data($0.utf8).base64EncodedString() } ?? "-") + "\n")
    }

    func stop() {
        let (process, stdin, timer) = lock.withLock { () -> (Process?, FileHandle?, DispatchSourceTimer?) in
            stopped = true
            ready = false
            defer { self.process = nil; self.stdin = nil; self.pingTimer = nil }
            return (self.process, self.stdin, self.pingTimer)
        }
        timer?.cancel()
        queue.async {
            try? stdin?.write(contentsOf: Data("q\n".utf8))
            try? stdin?.close()
            if let process, process.isRunning { process.terminate() }
        }
    }

    private func write(_ line: String) {
        guard let stdin = lock.withLock({ ready ? self.stdin : nil }) else { return }
        let data = Data(line.utf8)
        queue.async { try? stdin.write(contentsOf: data) }
    }

    private static func micros(_ t: TimeInterval) -> Int64 { Int64((t * 1_000_000).rounded()) }
}
