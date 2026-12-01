import AppKit
import CoreMedia
import Foundation
import Observation

struct Toast: Equatable, Identifiable {
    let id = UUID()
    var symbol: String
    var message: String
    var persistent = false
}

/// One live mirroring connection to a device: pushes and launches scrcpy-server,
/// reads video/audio/device streams and sends input.
@Observable
final class MirrorSession {
    enum Phase: Equatable {
        case connecting(String)
        case running
        case failed(String)
        case stopped

        /// Connecting or mirroring.
        var isLive: Bool {
            switch self {
            case .connecting, .running: return true
            case .failed, .stopped: return false
            }
        }
    }

    /// The adb link in use; the manager may switch it (USB ↔ Wi‑Fi) before a reconnect.
    var serial: String
    /// The physical device (stable across USB and Wi‑Fi); used for saved per-device settings.
    var deviceID: String
    var title: String
    var isWireless: Bool { AndroidDevice.Kind.of(serial) == .wifi }
    /// Connected over adb's classic Wi‑Fi port (older phones), which isn't encrypted: anything typed is
    /// readable on the network, so A2M won't send a PIN or password over it.
    var isUnencryptedLink: Bool { AndroidDevice.Link(serial: serial, state: .device).isClassicTCP }
    private(set) var phase: Phase = .connecting("Starting…")
    private(set) var videoSize: CGSize = .zero
    private(set) var hasAudio = false
    private(set) var toast: Toast?
    /// True when the last failure was the device going away (unplugged, Wi‑Fi dropped), so it's safe to auto-reconnect.
    private(set) var lostConnection = false
    var isDropTargeted = false
    /// The phone went to sleep (power button, or its own timeout); clicking the mirror wakes it.
    private(set) var deviceAsleep = false
    /// The phone is locked behind a PIN/password. Android blocks capturing the PIN pad (it mirrors as
    /// black), so A2M shows its own unlock panel instead.
    private(set) var deviceLocked = false
    enum UnlockState: Equatable { case idle, working, failed(String) }
    private(set) var unlockState: UnlockState = .idle
    /// The user chose to deal with the lock screen themselves this time.
    var unlockPanelDismissed = false {
        didSet { if unlockPanelDismissed && !oldValue { onKeyboardToPhone?() } }
    }
    /// A desktop's lock panel can't be dismissed: Android keeps a desktop screen usable while the phone is
    /// locked, so A2M keeps it covered (and ignores its input) until the phone is unlocked.
    var showsUnlockPanel: Bool { phase == .running && deviceLocked && (isDesktop || !unlockPanelDismissed) }
    /// Called when the unlock panel goes away, so the window gives the keyboard back to the phone.
    @ObservationIgnored var onKeyboardToPhone: (() -> Void)?
    /// Set for foldables; drives the outer/inner screen picker.
    private(set) var foldInfo: FoldInfo?
    /// The screen a foldable is showing right now (updates live as it's folded and unfolded).
    private(set) var activePanel: ScreenChoice?
    @ObservationIgnored private var foldDetectRetries = 0
    private(set) var screenChoice: ScreenChoice = .automatic
    /// Capturable displays (only interesting when there's more than one, e.g. an external monitor or DeX).
    private(set) var displays: [DisplayInfo] = []
    private(set) var displayId = 0
    var screenOff = false
    var muted = false {
        didSet { audioPlayer?.muted = muted }
    }

    // Callbacks wired up by the window. `onSample` is called on the video thread.
    /// The sample, and the most delay the view may add to smooth out network jitter.
    @ObservationIgnored var onSample: ((CMSampleBuffer, Double) -> Void)?
    /// Smoothing for this stream: up to 150 ms on Wi‑Fi (where frames arrive in clumps, and some Macs'
    /// Wi‑Fi pauses briefly twice a second), 20 ms on USB. It only uses what the link actually needs.
    /// Set before the stream threads start, read once by the video thread.
    @ObservationIgnored private var playbackSmoothing: Double = 0
    @ObservationIgnored var onVideoSizeChange: ((CGSize) -> Void)?
    @ObservationIgnored var onReset: (() -> Void)?

    @ObservationIgnored private var _generation = 0
    @ObservationIgnored private let stateLock = NSLock()
    @ObservationIgnored private var videoSocket: TCPSocket?
    @ObservationIgnored private var audioSocket: TCPSocket?
    @ObservationIgnored private var _controlSocket: TCPSocket?
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var serverProcess: Process?
    /// This run's copy of the server on the phone. The server deletes it as it starts; if mirroring ends
    /// before it got that far, the copy is removed here.
    @ObservationIgnored private var serverJar: String?
    @ObservationIgnored private var serverStdin: Pipe?
    /// Replays touches on the phone at the spacing they were made (see TouchHelper); nil until started.
    @ObservationIgnored private var touchHelper: TouchHelper?
    @ObservationIgnored private var forwardPort: UInt16?
    @ObservationIgnored private var audioPlayer: AudioPlayer?
    /// Keeps this window's sound and picture together (see AVSync).
    let avSync = AVSync()
    @ObservationIgnored private var serverLog: [String] = []
    @ObservationIgnored private let logLock = NSLock()
    @ObservationIgnored private let controlQueue = DispatchQueue(label: "a2m.control", qos: .userInteractive)
    @ObservationIgnored private var clipboardSequence: UInt64 = 1
    @ObservationIgnored private var pasteboardChangeCount = NSPasteboard.general.changeCount
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var options = MirrorOptions.current
    /// Set when H.265 isn't available on the device, so we quietly retry with H.264.
    @ObservationIgnored private var codecOverride: String?
    /// Last text we put on the device clipboard; the device echoes it back, and that echo must not
    /// overwrite the Mac clipboard (e.g. after typing an emoji, which is delivered by pasting).
    @ObservationIgnored private var lastClipboardSentToDevice: String?
    @ObservationIgnored private var warnedInputBlocked = false
    /// Liveness for Wi‑Fi sessions. A static or sleeping screen sends no video at all, so silence alone
    /// proves nothing; when video is quiet we ask the phone directly.
    @ObservationIgnored private var lastPacketAt = Date()
    @ObservationIgnored private let packetLock = NSLock()
    @ObservationIgnored private var livenessTask: Task<Void, Never>?
    @ObservationIgnored private var powerTask: Task<Void, Never>?
    @ObservationIgnored private var lastInputAt = Date.distantPast
    @ObservationIgnored private var hingeTask: Task<Void, Never>?
    /// The physical hinge posture when we forced a screen; moving the hinge away from it hands control back.
    @ObservationIgnored private var hingeBaseline: Int?
    @ObservationIgnored private var pendingTransfers: [URL] = []
    @ObservationIgnored private var transferring = false

    /// Generation counter: every start/stop bumps it so stale threads and callbacks quietly bow out.
    private var generation: Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return _generation
    }

    private func bumpGeneration() -> Int {
        stateLock.lock(); defer { stateLock.unlock() }
        _generation += 1
        return _generation
    }

    private func isCurrent(_ gen: Int) -> Bool { gen == generation }

    private var controlSocket: TCPSocket? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _controlSocket }
        set { stateLock.lock(); _controlSocket = newValue; stateLock.unlock() }
    }

    /// Automatic-reconnect backoff.
    @ObservationIgnored var autoRetryCount = 0
    @ObservationIgnored var nextAutoRetry = Date.distantPast

    /// Set for a desktop window (Samsung DeX / Desktop Mode): mirrors a virtual screen A2M creates on the
    /// phone instead of the phone's own screen. The phone window and a desktop window can be open together.
    let desktop: DesktopKind?
    var isDesktop: Bool { desktop != nil }
    /// A tablet rather than a phone: only changes how A2M refers to it ("tablet", its icon).
    var isTablet = false
    var noun: String { isTablet ? "tablet" : "phone" }
    var nounSymbol: String { isTablet ? "ipad.landscape" : "smartphone" }
    /// The desktop's virtual screen (set by its window from the Mac screen it opens on).
    @ObservationIgnored var desktopGeometry: DesktopMode.Geometry?
    /// What the window shows as its title.
    var windowTitle: String { desktop.map { "\($0.title) · \(title)" } ?? title }
    /// Phone settings this session needs while it runs (see DeviceSettings); other windows of the same
    /// phone keep them in place while any of them still needs them.
    @ObservationIgnored private(set) var wantedSettings: [DeviceSetting] = []
    /// This session captures the phone's audio (only one window per phone does, so they don't clash).
    @ObservationIgnored private(set) var capturesAudio = false

    init(serial: String, deviceID: String, title: String, desktop: DesktopKind? = nil) {
        self.serial = serial
        self.deviceID = deviceID
        self.title = title
        self.desktop = desktop
        if let saved = UserDefaults.standard.string(forKey: screenChoiceKey).flatMap(ScreenChoice.init(rawValue:)) {
            screenChoice = saved
        }
    }

    private var screenChoiceKey: String { "ScreenChoice." + deviceID }

    // MARK: - Lifecycle

    /// Removes mirroring tunnels left in adb by an earlier A2M that didn't get to close them (it crashed or
    /// was force-quit). Call at launch, before any session starts: every scrcpy tunnel then is a leftover.
    static func removeLeftoverTunnels() async {
        guard let r = try? await ADB.run(["forward", "--list"], timeout: 5), r.ok else { return }
        for line in r.stdout.split(separator: "\n") {
            let parts = line.split(separator: " ").map(String.init) // "<serial> tcp:<port> localabstract:scrcpy_…"
            guard parts.count == 3, parts[1].hasPrefix("tcp:"), parts[2].hasPrefix("localabstract:scrcpy_") else { continue }
            _ = try? await ADB.run(["forward", "--remove", parts[1]], serial: parts[0], timeout: 5)
        }
    }

    func start() {
        teardown()
        let gen = bumpGeneration()
        options = MirrorOptions.current
        if let codecOverride { options.codec = codecOverride }
        if isWireless { options.bitRateMbps = min(options.bitRateMbps, options.wirelessBitRateMbps) }
        playbackSmoothing = options.smoothPlayback ? (isWireless ? 0.15 : 0.02) : 0
        screenOff = false
        litForUnlock = false
        lostConnection = false
        avSync.reset() // a new stream: its timing is learned afresh
        avSync.setPictureWaits(isWireless && options.smoothPlayback) // a cable stays real time (see AVSync)
        if activity == nil {
            // Keep App Nap from throttling the stream threads when the window is in the background.
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical],
                                                             reason: "Mirroring an Android device")
        }
        phase = .connecting(desktop.map { "Starting \($0.title) on \(title)…" }
                            ?? (isWireless ? "Connecting to \(title) over Wi‑Fi…" : "Connecting to \(title)…"))
        wantedSettings = settingsNeeded(options) // known from the start, so another window closing keeps them
        onReset?()
        Task { await self.run(gen) }
    }

    func stop() {
        _ = bumpGeneration()
        restorePhone()
        teardown()
        endActivity()
        phase = .stopped
    }

    /// The phone settings mirroring changes with these options (see DeviceSettings).
    private func settingsNeeded(_ o: MirrorOptions) -> [DeviceSetting] {
        var changes = (o.stayAwake ? [DeviceSetting.screenOffTimeout] : []) + (o.showTouches ? [.showTouches] : [])
        if desktop == .experimental { changes.append(.forceDesktopMode) } // with the user's OK (DesktopMode)
        return changes
    }

    /// Puts back everything A2M changed on the phone for mirroring: whenever mirroring ends — closed, or
    /// failed (the error may stay on screen for a long time, and a retry sets things up again).
    private func restorePhone() {
        if !isDesktop {
            // The phone window's own changes to the phone's screen: a forced screen and a held rotation.
            if foldInfo != nil, screenChoice != .automatic { Foldable.release(serial: serial, deviceID: deviceID) }
            RotationLock.restore(serial: serial, deviceID: deviceID)
        }
        restoreShared()
    }

    /// The changes all windows of this phone share (its lock-on-fold setting, timeout, Show taps, desktop
    /// setting): put back only when no other window of the phone is still open.
    private func restoreShared() {
        let others = MirrorManager.shared.otherSessions(of: deviceID, besides: self)
        for other in others { other.keepScreenDarkAfterOtherWindowClosed() }
        guard others.isEmpty else {
            // Another window of this phone is still open: keep what it needs, put back only the rest
            // (e.g. the experimental desktop setting once its window closes).
            let needed = DeviceSetting.allCases.filter { setting in others.contains { $0.wantedSettings.contains(setting) } }
            // Through the other window's link: this one's may be the link that just dropped.
            let serial = others.first?.serial ?? serial, deviceID = deviceID, epoch = DeviceSettings.currentEpoch(deviceID)
            Task { await DeviceSettings.apply(needed, serial: serial, deviceID: deviceID, ifEpoch: epoch) }
            return
        }
        Foldable.restoreFoldLock(serial: serial, deviceID: deviceID) // the phone's own lock-on-fold setting
        DeviceSettings.restore(serial: serial, deviceID: deviceID)   // …and its timeout, Show taps, desktop setting
    }

    private func endActivity() {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    private func teardown() {
        stopHingeWatch()
        livenessTask?.cancel()
        livenessTask = nil
        powerTask?.cancel()
        powerTask = nil
        deviceAsleep = false
        videoSocket?.close(); videoSocket = nil
        audioSocket?.close(); audioSocket = nil
        controlSocket?.close(); controlSocket = nil
        audioPlayer?.stop(); audioPlayer = nil
        if let p = serverProcess, p.isRunning { p.terminate() }
        serverProcess = nil
        if let jar = serverJar { ADB.detached(["shell", "rm -f \(jar)"], serial: serial) } // gone already if it started
        serverJar = nil
        serverStdin = nil
        touchHelper?.stop() // a normal goodbye: the phone's safety net stands down (see syncPhoneCleanup)
        touchHelper = nil
        sentCleanup.removeAll()
        ordinaryPointers.removeAll()
        if let port = forwardPort {
            ADB.detached(["forward", "--remove", "tcp:\(port)"], serial: serial)
        }
        forwardPort = nil
        hasAudio = false
    }

    @MainActor
    private func run(_ gen: Int) async {
        do {
            let scid = UInt32.random(in: 1..<0x7FFF_FFFF)
            let (serverPath, push) = try await Scrcpy.pushServer(serial: serial, runID: scid)
            guard push.ok else { throw ADBError.failed(Self.friendly(push.combined)) }
            // Until the server starts (and deletes its file itself), a stop must remove this run's copy.
            var serverStarted = false
            defer { if !serverStarted { ADB.detached(["shell", "rm -f \(serverPath)"], serial: serial) } }
            guard gen == generation else { return }

            let socketName = String(format: "scrcpy_%08x", scid)
            let fwd = try await ADB.run(["forward", "tcp:0", "localabstract:\(socketName)"], serial: serial)
            guard fwd.ok, let port = UInt16(fwd.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw ADBError.failed("Could not open a tunnel to the device. \(Self.friendly(fwd.combined))")
            }
            guard gen == generation else {
                // Stopped while we were setting up: don't leave the tunnel behind.
                ADB.detached(["forward", "--remove", "tcp:\(port)"], serial: serial)
                return
            }
            forwardPort = port

            // Foldables: learn the postures once, and put the device on the chosen screen before
            // capture starts so the window opens at the right shape.
            if foldInfo == nil { foldInfo = await Foldable.detect(serial: serial) }
            guard gen == generation else { return }
            // Switching to the outer screen counts as folding: keep the phone unlocked through it.
            if foldInfo != nil {
                await Foldable.keepAwakeOnFold(serial: serial, deviceID: deviceID)
                guard gen == generation else {
                    if phase == .stopped { restoreShared() } // closed meanwhile: don't leave it changed
                    return
                }
            }
            if !isDesktop, let info = foldInfo, screenChoice != .automatic { // the phone window's choice
                let target = screenChoice == .outer ? info.outer.id : info.inner.id
                let before = await Foldable.status(serial: serial)
                if await Foldable.apply(screenChoice, info: info, serial: serial, deviceID: deviceID) == nil, before?.committed != target {
                    try? await Task.sleep(for: .milliseconds(700)) // let the panel switch settle
                }
                guard gen == generation else {
                    // Closed while we were switching screens: undo it rather than leave the phone forced.
                    if phase == .stopped { Foldable.release(serial: serial, deviceID: deviceID) }
                    return
                }
            }

            let o = options
            // Phone settings A2M changes while mirroring: saved first, always put back (see DeviceSettings).
            // scrcpy can do this itself, but its clean-up is lost if the phone restarts or the link drops at
            // the wrong moment, and a quick restart can make it save A2M's value as the phone's own.
            let changes = settingsNeeded(o)
            wantedSettings = changes
            // Together with what other windows of this phone need, so none of theirs is put back.
            let others = MirrorManager.shared.otherSessions(of: deviceID, besides: self)
            let needed = DeviceSetting.allCases.filter { setting in
                changes.contains(setting) || others.contains { $0.wantedSettings.contains(setting) }
            }
            await DeviceSettings.apply(needed, serial: serial, deviceID: deviceID)
            guard gen == generation else {
                if phase == .stopped { restoreShared() }
                return
            }
            if isDesktop {
                // Android keeps a desktop usable while the phone is locked: know the lock state before the
                // desktop appears, so it's covered from its first frame (the power watch keeps it current).
                let r = try? await ADB.run(["shell", "dumpsys trust 2>/dev/null | grep -m1 -o 'deviceLocked=[01]'"],
                                           serial: serial, timeout: 5)
                guard gen == generation else { return }
                // A phone that doesn't report it is treated as the power watch treats it (not locked).
                updateLocked(r?.stdout.contains("deviceLocked=1") == true)
            }
            var args = [
                "shell", "CLASSPATH=\(serverPath)", "app_process", "/",
                "com.genymobile.scrcpy.Server", Scrcpy.serverVersion,
                String(format: "scid=%08x", scid),
                "log_level=info",
                "tunnel_forward=true",
                "video_codec=\(o.codec)",
                "video_bit_rate=\(o.bitRateMbps * 1_000_000)",
            ]
            if let g = desktopGeometry, isDesktop {
                // A virtual screen of its own, sized for the Mac (DesktopMode.geometry); when it closes,
                // apps still open on it move to the phone's screen instead of being closed.
                args += ["new_display=\(g.width)x\(g.height)/\(g.dpi)", "vd_system_decorations=true",
                         "vd_destroy_content=false"]
            } else if o.maxSize > 0 {
                args.append("max_size=\(o.maxSize)")
            }
            // No cap = the phone's own rate. Capping a 90/120 Hz screen makes the encoder drop frames
            // unevenly (judder); extra frames are paced smoothly onto the Mac's display instead.
            if o.maxFps > 0 { args.append("max_fps=\(o.maxFps)") }
            if displayId != 0, !isDesktop { args.append("display_id=\(displayId)") }
            // One window per phone plays its audio: a second capture would clash with the first.
            capturesAudio = o.audio && !others.contains { $0.capturesAudio }
            if capturesAudio { args.append("audio_codec=raw") } else { args.append("audio=false") }
            // "Lock device when closing the window" isn't left to the server (it would lock the phone whenever
            // any window closes, including when the phone window hands over to its desktop): MirrorManager
            // locks it when the last window of the phone closes.

            logLock.withLock { serverLog = [] }
            let (process, stdin) = try ADB.spawn(args, serial: serial) { [weak self] line in
                guard let self else { return }
                if line.contains("INJECT_EVENTS") || line.contains("injecting input") || line.contains("Injecting input") {
                    DispatchQueue.main.async { self.warnInputBlocked() }
                }
                self.logLock.lock()
                self.serverLog.append(line)
                if self.serverLog.count > 40 { self.serverLog.removeFirst() }
                self.logLock.unlock()
            }
            serverProcess = process
            serverStdin = stdin
            serverStarted = true
            serverJar = serverPath

            let wantAudio = capturesAudio
            let sockets = try await Task.detached(priority: .userInitiated) { [weak self] () throws -> (TCPSocket, TCPSocket?, TCPSocket, String) in
                guard let self else { throw SocketError.closed }
                return try self.connect(port: port, audio: wantAudio, gen: gen)
            }.value
            guard gen == generation else {
                sockets.0.close(); sockets.1?.close(); sockets.2.close()
                return
            }
            videoSocket = sockets.0
            audioSocket = sockets.1
            controlSocket = sockets.2
            if !sockets.3.isEmpty, title == serial { title = sockets.3 }
            phase = .connecting("Waiting for video…")
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                guard let self, self.isCurrent(gen), case .connecting = self.phase else { return }
                self.fail("The device didn't send any video. Unlock it and try again.", gen: gen)
            }

            spawnThread("a2m.video") { [weak self] in self?.videoLoop(sockets.0, gen: gen) }
            if let a = sockets.1 {
                spawnThread("a2m.audio") { [weak self] in self?.audioLoop(a, gen: gen) }
            }
            spawnThread("a2m.device") { [weak self] in self?.deviceLoop(sockets.2, gen: gen) }
            syncClipboardToDevice(force: true)
            // Touches go the ordinary way until the helper is up (a second or so), then through it.
            let helper = TouchHelper()
            touchHelper = helper
            let serial = serial
            Task(priority: .userInitiated) { @MainActor [weak self] in
                await helper.start(serial: serial) // runs off the main thread (TouchHelper isn't main-bound)
                self?.syncPhoneCleanup()
            }
        } catch {
            guard gen == generation else { return }
            // The phone's link is gone (e.g. Wireless debugging was switched off): that's a lost connection,
            // so the window picks up again by itself when the phone is back.
            if Self.isLinkGone(error.localizedDescription) {
                lostConnection = true
                if isWireless {
                    fail("The \(noun) isn't reachable over Wi‑Fi. If Wireless debugging was turned off, turn it back on in Developer options on the \(noun).", gen: gen)
                    return
                }
            }
            fail(error.localizedDescription, gen: gen)
        }
    }

    /// What A2M has changed on the phone (held rotation, a forced screen, staying unlocked when folded) and
    /// how to put each back, kept on the phone by the helper. A normal stop puts things back from the Mac
    /// (and says goodbye, so the helper stands down); if the session ends any other way — the link drops,
    /// Wireless debugging is switched off, the Mac app crashes — the phone puts them back itself.
    @ObservationIgnored private var sentCleanup: [String: String] = [:]

    /// Turns the phone's screen off — locking it — as its power button would, only if it's on. A moment's
    /// wait first: the mirroring server turns a screen it switched off back on as it exits.
    static let lockScript = "sleep 1; dumpsys power | grep -q 'mWakefulness=Awake' && input keyevent KEYCODE_POWER"

    /// A step every window of the phone shares (its timeout, Show taps, lock-on-fold), made to run only if
    /// no other A2M window's helper is still alive on the phone: when a phone window and a desktop window
    /// use different links and only one drops, the other window still needs those settings. The last helper
    /// to end runs it. (The helper runs its file as `sh <file>`, so $0 is its own file, named by its pid.)
    private static func unlessOtherWindowLives(_ step: String) -> String {
        let others = "for f in /data/local/tmp/a2m-cleanup-*.sh; do [ \"$f\" = \"$0\" ] && continue; "
            + "p=${f##*/a2m-cleanup-}; p=${p%.sh}; case $p in ''|*[!0-9]*) continue;; esac; "
            + "[ -d \"/proc/$p\" ] && echo y; done"
        return "if [ -z \"$(\(others))\" ]; then \(step); fi"
    }

    func syncPhoneCleanup() {
        guard let helper = touchHelper, helper.isReady else { return }
        var wanted: [(String, String?)] = [
            ("fold", Foldable.foldLockCleanupScript(deviceID: deviceID).map(Self.unlessOtherWindowLives)),
            ("settings", DeviceSettings.restoreScript(deviceID: deviceID).map(Self.unlessOtherWindowLives)),
        ]
        if !isDesktop { // the phone window's own changes to the phone's screen
            wanted += [("rotation", RotationLock.cleanupScript(deviceID: deviceID)),
                       ("screen", Foldable.forcedScreenCleanupScript(deviceID: deviceID))]
        }
        // "Lock device when closing the window" also when mirroring ends without a goodbye (the link dropped,
        // A2M quit unexpectedly) — once no window of the phone is left. Named to run last (steps run in
        // name order), after everything else is put back.
        wanted.append(("zz-lock", options.powerOffOnClose ? Self.unlessOtherWindowLives(Self.lockScript) : nil))
        for (key, script) in wanted where sentCleanup[key] != script {
            helper.setCleanup(key, script: script)
            sentCleanup[key] = script
        }
    }

    /// adb reporting that the phone's link is gone (as raw adb text or as `friendly` put it). Only these:
    /// anything else (e.g. the server failing to start) must not be retried endlessly.
    private static func isLinkGone(_ message: String) -> Bool {
        let m = message.lowercased()
        return m.contains("device offline") || m.contains("device is offline") || m.contains("device disconnected")
            || (m.contains("device") && m.contains("not found")) || m.contains("no devices/emulators found")
    }

    // The most the phone's side may make A2M read in one message (each a 32-bit length on the wire).
    // Real ones are far smaller; a broken or tampered server can't make the Mac set aside gigabytes.
    private static let maxVideoPacket = 32 << 20  // a large 4K key frame is a few MB
    private static let maxAudioPacket = 1 << 20   // raw audio packets are a few KB
    private static let maxClipboard = 1 << 20     // scrcpy caps clipboard text at 256 KB
    private static let unexpectedData = ADBError.failed("The device sent data A2M didn't expect, so it disconnected.")

    private func spawnThread(_ name: String, _ body: @escaping () -> Void) {
        let t = Thread(block: body)
        t.name = name
        t.qualityOfService = .userInteractive
        t.start()
    }

    /// Connects video (with dummy-byte handshake), then audio, then control — the order the server accepts in.
    private func connect(port: UInt16, audio: Bool, gen: Int) throws -> (TCPSocket, TCPSocket?, TCPSocket, String) {
        var video: TCPSocket?
        for _ in 0..<100 {
            guard gen == generation else { throw SocketError.closed }
            if let p = serverProcess, !p.isRunning { break }
            if let s = try? TCPSocket(port: port) {
                if (try? s.readExactly(1)) != nil {
                    video = s
                    break
                }
                s.close()
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard let video else {
            Thread.sleep(forTimeInterval: 0.3) // let the server's last log lines arrive
            throw ADBError.failed(serverFailureMessage())
        }
        let audioSocket = audio ? try TCPSocket(port: port) : nil
        let control = try TCPSocket(port: port)
        let meta = try video.readExactly(64)
        let name = String(decoding: meta.prefix { $0 != 0 }, as: UTF8.self)
        return (video, audioSocket, control, name)
    }

    private func serverFailureMessage() -> String {
        logLock.lock(); let log = serverLog; logLock.unlock()
        if let err = log.last(where: { $0.contains("ERROR") || $0.contains("Exception") || $0.contains("error:") }) {
            return Self.friendly(err)
        }
        return "The device didn't start the mirroring service. Make sure it's unlocked and USB debugging is allowed."
    }

    private static func friendly(_ message: String) -> String {
        let m = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if m.contains("unauthorized") { return "Unlock your device and tap Allow on the USB debugging prompt." }
        if m.contains("not found") && m.contains("device") { return "The device disconnected." }
        if m.contains("offline") { return "The device is offline. Try reconnecting it." }
        return m.replacingOccurrences(of: "[server] ", with: "")
    }

    // MARK: - Stream loops (background threads)

    private func videoLoop(_ socket: TCPSocket, gen: Int) {
        do {
            let codecID = try socket.readExactly(4).be32(0)
            if codecID == Scrcpy.streamDisabled || codecID == Scrcpy.streamError {
                throw ADBError.failed("The device couldn't start screen capture. \(serverFailureMessage())")
            }
            let assembler = VideoAssembler(codec: codecID == Scrcpy.CodecID.h265.rawValue ? .h265 : .h264)
            let smoothing = playbackSmoothing
            var first = true
            while true {
                let header = try socket.readExactly(12)
                let flags = header.be64(0)
                if flags & Scrcpy.flagSession != 0 {
                    let size = CGSize(width: Int(header.be32(4)), height: Int(header.be32(8)))
                    DispatchQueue.main.async { [weak self] in
                        guard let self, gen == self.generation, size.width > 0, size.height > 0 else { return }
                        if self.videoSize != size {
                            let wasRunning = self.videoSize != .zero
                            self.videoSize = size
                            self.onVideoSizeChange?(size)
                            // Folding/unfolding switches to the other panel, which turns itself on.
                            if wasRunning { self.keepDark(after: 0.6) }
                        }
                    }
                    continue
                }
                let length = Int(header.be32(8))
                guard length <= Self.maxVideoPacket else { throw Self.unexpectedData }
                let payload = try socket.readExactly(length)
                packetLock.withLock { lastPacketAt = Date() }
                let sample = assembler.handle(
                    packet: payload,
                    isConfig: flags & Scrcpy.flagConfig != 0,
                    isKeyFrame: flags & Scrcpy.flagKeyFrame != 0,
                    pts: flags & Scrcpy.ptsMask)
                if let sample, isCurrent(gen) {
                    onSample?(sample, smoothing)
                    if first {
                        first = false
                        DispatchQueue.main.async { [weak self] in self?.didShowFirstFrame(gen) }
                    }
                }
            }
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self, gen == self.generation else { return }
                let message = (error as? ADBError)?.errorDescription ?? "The connection to the device was lost."
                self.lostConnection = !(error is ADBError)
                self.fail(message, gen: gen)
            }
        }
    }

    private func audioLoop(_ socket: TCPSocket, gen: Int) {
        do {
            let codecID = try socket.readExactly(4).be32(0)
            guard codecID == Scrcpy.CodecID.raw.rawValue else { return } // disabled or unsupported (Android < 11)
            let player = AudioPlayer(sync: avSync)
            try player.start()
            DispatchQueue.main.async { [weak self] in
                guard let self, gen == self.generation else { player.stop(); return }
                player.muted = self.muted
                self.audioPlayer = player
                self.hasAudio = true
            }
            while true {
                let header = try socket.readExactly(12)
                let flags = header.be64(0)
                if flags & Scrcpy.flagSession != 0 { continue }
                let length = Int(header.be32(8))
                guard length <= Self.maxAudioPacket else { return } // audio is optional: just stop it
                let payload = try socket.readExactly(length)
                if flags & Scrcpy.flagConfig == 0 { player.enqueue(payload, pts: flags & Scrcpy.ptsMask) }
            }
        } catch {
            // Audio is optional; video loop reports connection loss.
        }
    }

    private func deviceLoop(_ socket: TCPSocket, gen: Int) {
        do {
            while true {
                let type = try socket.readExactly(1)[0]
                switch type {
                case 0: // clipboard
                    let len = Int(try socket.readExactly(4).be32(0))
                    guard len <= Self.maxClipboard else { return } // larger than scrcpy ever sends
                    let text = String(decoding: try socket.readExactly(len), as: UTF8.self)
                    DispatchQueue.main.async { [weak self] in
                        guard let self, gen == self.generation else { return }
                        if text == self.lastClipboardSentToDevice { return } // our own echo
                        self.lastClipboardSentToDevice = nil
                        let pb = NSPasteboard.general
                        if pb.string(forType: .string) != text {
                            pb.clearContents()
                            pb.setString(text, forType: .string)
                        }
                        self.pasteboardChangeCount = pb.changeCount
                    }
                case 1: // ack clipboard
                    _ = try socket.readExactly(8)
                case 2: // uhid output
                    _ = try socket.readExactly(2)
                    let size = Int(try socket.readExactly(2).be16(0))
                    _ = try socket.readExactly(size)
                default:
                    return
                }
            }
        } catch {}
    }

    @MainActor
    private func didShowFirstFrame(_ gen: Int) {
        guard gen == generation else { return }
        phase = .running
        autoRetryCount = 0
        if isWireless { startLivenessCheck(gen) }
        startPowerWatch(gen)
        // "Turn device screen off while mirroring": the phone's own screen goes dark whichever window
        // mirrors it — the phone window, or its desktop (which runs on a screen of its own). A locked
        // phone keeps its screen until it's unlocked (it may be unlocked by hand), then goes dark.
        if options.screenOff {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, gen == self.generation else { return }
                if self.deviceLocked { self.screenOff = true } else { self.setScreenOff(true, announce: false) }
            }
        }
        // The rest concerns the phone's own screen: the phone window's job, not a desktop's.
        guard !isDesktop else {
            let tipKey = "DesktopTipShown"
            if !UserDefaults.standard.bool(forKey: tipKey) {
                UserDefaults.standard.set(true, forKey: tipKey)
                showToast("cursorarrow.click.2", "Right-click opens menus, scroll to scroll. Close this window to end \(desktop?.title ?? "the desktop") — open apps move to the \(noun)'s own screen.", duration: 7)
            }
            return
        }
        if foldInfo != nil { announceFoldableOnce() }
        if screenChoice != .automatic, foldInfo != nil { startHingeWatch() }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let found = await DisplayInfo.list(serial: self.serial)
            if self.isCurrent(gen), !found.isEmpty { self.displays = found }
        }
    }

    /// Another window of this phone just closed (e.g. the phone window handing over to its desktop, or
    /// back): its server turns the phone's screen back on as it exits, which can land just after this
    /// window darkened it. Darken it again a moment later.
    func keepScreenDarkAfterOtherWindowClosed() {
        let gen = generation
        for delay in [1.0, 2.5, 4.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.isCurrent(gen), self.phase == .running, self.screenOff, !self.litForUnlock,
                      !self.deviceLocked else { return }
                self.send(.setDisplayPower(false))
            }
        }
    }

    /// Watches whether the phone is awake. Shows an "asleep" hint, and — with the screen-off option —
    /// darkens the phone again whenever something wakes it (its power button, or a wake from the Mac).
    private func startPowerWatch(_ gen: Int) {
        powerTask?.cancel()
        let serial = self.serial
        powerTask = Task { @MainActor [weak self] in
            var last: String?
            while !Task.isCancelled {
                guard let self, self.isCurrent(gen), self.phase == .running else { return }
                // A hiccup at connect (e.g. over Wi‑Fi) shouldn't hide the screen picker for good.
                if self.foldInfo == nil, self.foldDetectRetries < 2 {
                    self.foldDetectRetries += 1
                    if let info = await Foldable.detect(serial: serial), self.isCurrent(gen) {
                        self.foldInfo = info
                        if !self.isDesktop { self.announceFoldableOnce() } // the screen picker is the phone window's
                        await Foldable.keepAwakeOnFold(serial: serial, deviceID: self.deviceID)
                        if !self.isCurrent(gen), self.phase == .stopped { self.restoreShared() }
                    }
                }
                self.syncPhoneCleanup()
                let foldQuery = self.foldInfo != nil ? "; cmd device_state print-state 2>/dev/null" : ""
                let lockQuery = "; dumpsys trust 2>/dev/null | grep -m1 -o 'deviceLocked=[01]'"
                if let r = try? await ADB.run(["shell", "dumpsys power 2>/dev/null | grep -m1 'mWakefulness='" + foldQuery + lockQuery],
                                              serial: serial, timeout: 5),
                   self.isCurrent(gen) {
                    let lines = r.stdout.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    // Pick each answer out by its shape, so a missing line can't be mistaken for another.
                    if let info = self.foldInfo, let id = lines.compactMap({ Int($0) }).first {
                        let panel = info.panel(for: id)
                        if self.activePanel != panel { self.activePanel = panel }
                    }
                    if let lockLine = lines.first(where: { $0.hasPrefix("deviceLocked=") }) {
                        self.updateLocked(lockLine.hasSuffix("1"))
                    }
                    guard let wakeLine = lines.first(where: { $0.hasPrefix("mWakefulness=") }) else {
                        try? await Task.sleep(for: .seconds(3)); continue
                    }
                    let state = String(wakeLine.dropFirst("mWakefulness=".count))
                    let asleep = state != "Awake"
                    if self.deviceAsleep != asleep { self.deviceAsleep = asleep }
                    if let last, last != "Awake", state == "Awake" { self.keepDark(after: 0.5) }
                    last = state
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func updateLocked(_ locked: Bool) {
        if locked != deviceLocked {
            deviceLocked = locked
            if locked {
                unlockPanelDismissed = false // a fresh lock shows the panel again
            } else {
                unlockState = .idle
                onKeyboardToPhone?()
                if litForUnlock {
                    // Unlocked on the phone itself: darken it again, as before.
                    litForUnlock = false
                    let gen = generation
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                        guard let self, self.isCurrent(gen), self.phase == .running, !self.screenOff else { return }
                        self.setScreenOff(true, announce: false)
                    }
                } else if screenOff {
                    // It was left lit while locked (see keepDark): dark again now it's unlocked.
                    keepDark(after: 1)
                }
            }
        }
    }

    /// The phone's screen was turned on so it can be unlocked by hand; dark again once it's unlocked.
    @ObservationIgnored private var litForUnlock = false

    /// "Unlock on the phone instead": A2M normally keeps the phone's screen dark, so light it, wake it
    /// and open its PIN pad, ready to unlock with a finger, face or fingerprint.
    @MainActor
    func unlockOnPhone() {
        unlockPanelDismissed = true
        if screenOff {
            setScreenOff(false, announce: false)
            litForUnlock = true
        }
        press(AndroidKey.wakeup)
        deviceAsleep = false
        let gen = generation
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard let self, self.isCurrent(gen), self.deviceLocked else { return }
            await self.swipeUp()
        }
        showToast("hand.point.up.left", "Unlock it on the \(noun) — its screen is on."
                  + (litForUnlock ? " It goes dark again once unlocked." : ""), duration: 5)
    }

    /// Unlocks the phone with a PIN or password typed on the Mac. The secret goes straight to the phone
    /// over the existing connection and is never stored or put on any clipboard.
    @MainActor
    func unlock(with secret: String) async {
        guard phase == .running, !secret.isEmpty, unlockState != .working, !isUnencryptedLink else { return }
        let gen = generation
        unlockState = .working
        // 1. Wake the phone and open the PIN pad with a swipe up from the bottom.
        press(AndroidKey.wakeup)
        deviceAsleep = false
        try? await Task.sleep(for: .milliseconds(450))
        await swipeUp()
        try? await Task.sleep(for: .milliseconds(650))
        guard isCurrent(gen) else { return }
        // 2. Type it (in small pieces, as key presses) and confirm.
        var chunk = ""
        for ch in secret {
            if chunk.utf8.count + String(ch).utf8.count > 200 { send(.text(chunk)); chunk = "" }
            chunk.append(ch)
        }
        if !chunk.isEmpty { send(.text(chunk)) }
        try? await Task.sleep(for: .milliseconds(150))
        press(AndroidKey.enter)
        keepDark(after: 0.8)
        // 3. Check it worked.
        for _ in 0..<6 {
            try? await Task.sleep(for: .milliseconds(500))
            guard isCurrent(gen) else { return }
            if let r = try? await ADB.run(["shell", "dumpsys trust 2>/dev/null | grep -m1 -o 'deviceLocked=[01]'"], serial: serial, timeout: 4),
               r.stdout.contains("deviceLocked=0") {
                updateLocked(false)
                showToast("lock.open.fill", "Unlocked")
                return
            }
        }
        // Leave the PIN pad open: Android clears the field after a wrong entry, ready for the next try.
        unlockState = .failed("That didn't unlock it. Check your PIN or password and try again.")
    }

    /// A finger swipe up the middle of the screen (opens the PIN pad from the lock screen).
    private func swipeUp() async {
        guard videoSize.width > 0 else { return }
        let w = UInt16(videoSize.width), h = UInt16(videoSize.height)
        let x = Int32(videoSize.width / 2)
        let startY = videoSize.height * 0.85, endY = videoSize.height * 0.3
        func touch(_ action: AndroidMotionAction, _ y: CGFloat) {
            send(.touch(action: action, pointer: Scrcpy.pointerFinger, x: x, y: Int32(y), width: w, height: h,
                        pressure: action == .up ? 0 : 1, actionButton: 0, buttons: 0))
        }
        touch(.down, startY)
        for i in 1...8 {
            try? await Task.sleep(for: .milliseconds(25))
            touch(.move, startY + (endY - startY) * CGFloat(i) / 8)
        }
        touch(.up, endY)
    }

    /// The first time A2M sees a foldable, point out the screen picker.
    private func announceFoldableOnce() {
        let key = "FoldHintShown." + deviceID
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        showToast("square.split.2x1", "Foldable detected — choose the outer or inner screen from the title bar.", duration: 6)
    }

    #if DEBUG
    /// Development only: pretend the phone is locked (for previews).
    func simulateLocked(_ locked: Bool, dismissed: Bool) {
        deviceLocked = locked
        unlockPanelDismissed = dismissed
    }

    /// Development only: pretend this is a foldable showing `panel`.
    func simulateFoldable(_ info: FoldInfo?, panel: ScreenChoice?) {
        foldInfo = info
        activePanel = panel
    }
    #endif

    /// Call before forwarding a click, scroll or key: wakes a sleeping phone so it can be used and
    /// unlocked from the Mac. WAKEUP does nothing on an awake phone, so this is always safe.
    func wakeForInput() {
        let idle = Date().timeIntervalSince(lastInputAt)
        lastInputAt = Date()
        guard deviceAsleep || idle > 4 else { return }
        press(AndroidKey.wakeup)
        if deviceAsleep {
            deviceAsleep = false
            keepDark(after: 0.6) // waking turns the panel back on
        }
    }

    /// With the screen-off option on, turns the phone's panel off again after something lit it.
    /// Not while the phone is locked: its screen is how it gets unlocked by hand (a press of its power
    /// button would otherwise be darkened straight away). It goes dark once unlocked (updateLocked).
    private func keepDark(after delay: Double) {
        guard screenOff else { return }
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isCurrent(gen), self.screenOff, self.phase == .running, !self.deviceLocked else { return }
            self.send(.setDisplayPower(false))
        }
    }

    /// Every few seconds of video silence on Wi‑Fi, check the phone still answers. Two missed checks
    /// mean the link is gone (out of range, network changed) even if the socket hasn't noticed yet.
    private func startLivenessCheck(_ gen: Int) {
        livenessTask?.cancel()
        let serial = self.serial
        livenessTask = Task { @MainActor [weak self] in
            var misses = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard let self, !Task.isCancelled, self.isCurrent(gen), self.phase == .running else { return }
                let quiet = self.packetLock.withLock { Date().timeIntervalSince(self.lastPacketAt) }
                if quiet < 4 { misses = 0; continue } // video is flowing, so the link is alive
                let reply = try? await ADB.run(["shell", "echo", "a2m-alive"], serial: serial, timeout: 5)
                if reply?.stdout.contains("a2m-alive") == true {
                    misses = 0
                } else {
                    misses += 1
                    if misses >= 2 {
                        self.lostConnection = true
                        self.fail("Lost the Wi‑Fi connection to the device.", gen: gen)
                        return
                    }
                }
            }
        }
    }

    private func fail(_ message: String, gen: Int) {
        guard isCurrent(gen) else { return }
        // Inside an automatic recovery cycle, keep treating failures as a lost link so retries continue.
        if autoRetryCount > 0 { lostConnection = true }
        _ = bumpGeneration() // retire this attempt's threads and pending callbacks
        teardown()
        endActivity()
        if options.codec == "h265", codecOverride == nil, !lostConnection, isEncoderProblem(message) {
            codecOverride = "h264"
            start()
            return
        }
        if displayId != 0, !lostConnection {
            // The chosen secondary display went away (monitor unplugged, DeX closed): fall back to the main one.
            displayId = 0
            start()
            return
        }
        restorePhone()
        phase = .failed(message)
    }

    private func isEncoderProblem(_ message: String) -> Bool {
        logLock.lock(); let log = serverLog.joined(separator: "\n"); logLock.unlock()
        let text = (message + "\n" + log).lowercased()
        return text.contains("encoder") || text.contains("codec") || text.contains("screen capture")
            || text.contains("didn't send any video")
    }

    // MARK: - Input

    func send(_ message: ControlMessage) {
        // A locked phone stays locked from the Mac too: Android keeps a desktop screen usable while the
        // phone is locked, so a desktop window passes on nothing but waking it until it's unlocked.
        if isDesktop, deviceLocked, !Self.allowedWhileLocked(message) { return }
        if case let .touch(action, pointer, x, y, width, height, _, _, _) = message {
            sendTouch(action, pointer: pointer, x: x, y: y, width: width, height: height,
                      time: ProcessInfo.processInfo.systemUptime, paced: false)
            return
        }
        guard let socket = controlSocket else { return }
        if case let .setClipboard(_, _, text) = message { lastClipboardSentToDevice = text }
        let data = message.serialize()
        controlQueue.async { try? socket.write(data) }
    }

    /// True when touches are replayed on the phone at the spacing they were made, so flings come out at
    /// the gesture's real speed even over a Wi‑Fi link that delivers them in clumps.
    var pacesTouches: Bool { touchHelper?.isReady == true && ordinaryPointers.isEmpty }
    @ObservationIgnored private var ordinaryPointers: Set<UInt64> = []

    /// What a desktop window still passes on while the phone is locked: waking it, and housekeeping.
    private static func allowedWhileLocked(_ message: ControlMessage) -> Bool {
        switch message {
        case let .keycode(_, keycode, _, _): return keycode == AndroidKey.wakeup || keycode == AndroidKey.power
        case .setClipboard, .setDisplayPower, .resetVideo: return true
        default: return false
        }
    }

    /// The desktop window's mouse: a real pointer (hover, buttons) on the virtual screen, sent straight to
    /// the mirroring server, which knows which screen it's for. Nothing goes through while the phone is locked.
    func sendMouse(_ action: AndroidMotionAction, x: Int32, y: Int32, width: UInt16, height: UInt16,
                   actionButton: UInt32, buttons: UInt32) {
        guard isDesktop, !deviceLocked || action == .up, let socket = controlSocket else { return }
        let data = ControlMessage.touch(action: action, pointer: Scrcpy.pointerMouse, x: x, y: y, width: width, height: height,
                                        pressure: action == .down || (action == .move && buttons != 0) ? 1 : 0,
                                        actionButton: actionButton, buttons: buttons).serialize()
        controlQueue.async { try? socket.write(data) }
    }

    /// Mouse-wheel scrolling on the phone window. Through the helper (see TouchHelper) it's replayed at the
    /// spacing it was made — over Wi‑Fi, wheel steps otherwise reach the phone in clumps and the content
    /// jumps — and a clicky wheel's notch is spread into small steps so it glides like on a Mac.
    func sendWheel(x: Int32, y: Int32, width: UInt16, height: UInt16, h: Float, v: Float,
                   time: TimeInterval, discrete: Bool) {
        guard h.isFinite, v.isFinite else { return }
        if !isDesktop, let helper = touchHelper, helper.isReady {
            helper.wheel(x: x, y: y, width: width, height: height, h: h, v: v, time: time,
                         pacing: playbackSmoothing, display: displayId, spread: discrete ? 0.1 : 0)
            return
        }
        send(.scroll(x: x, y: y, width: width, height: height, h: h, v: v, buttons: 0))
    }

    /// Sends a touch. `time` is when it happened (NSEvent.timestamp). A `paced` gesture (scrolling, pinching)
    /// is replayed on the phone a small, measured delay later so it moves as evenly as it was made; an
    /// unpaced one (a click) is used the moment it arrives.
    func sendTouch(_ action: AndroidMotionAction, pointer: UInt64, x: Int32, y: Int32, width: UInt16, height: UInt16,
                   time: TimeInterval, paced: Bool) {
        // A gesture that started the ordinary way (before the helper was up) finishes that way; a new
        // gesture first clears any finger that path never got to lift.
        if let helper = touchHelper, helper.isReady, !ordinaryPointers.isEmpty,
           action == .down, pointer == Scrcpy.pointerFinger, let socket = controlSocket {
            let cancel = ControlMessage.touch(action: .cancel, pointer: pointer, x: x, y: y, width: width, height: height,
                                              pressure: 0, actionButton: 0, buttons: 0).serialize()
            controlQueue.async { try? socket.write(cancel) }
            ordinaryPointers.removeAll()
        }
        // The helper injects on the phone's own screen; a desktop window's input goes through scrcpy, which
        // knows its virtual screen.
        if !isDesktop, let helper = touchHelper, helper.isReady, ordinaryPointers.isEmpty {
            helper.touch(action, pointer: pointer == Scrcpy.pointerVirtualFinger ? 1 : 0, x: x, y: y,
                         width: width, height: height, time: time, pacing: paced ? playbackSmoothing : 0,
                         display: displayId)
            return
        }
        switch action {
        case .down: ordinaryPointers.insert(pointer)
        case .up: ordinaryPointers.remove(pointer)
        case .cancel: ordinaryPointers.removeAll()
        case .move, .hoverMove: break
        }
        guard let socket = controlSocket else { return }
        let data = ControlMessage.touch(action: action, pointer: pointer, x: x, y: y, width: width, height: height,
                                        pressure: action == .up || action == .cancel ? 0 : 1,
                                        actionButton: 0, buttons: 0).serialize()
        controlQueue.async { try? socket.write(data) }
    }

    /// Something else took over mid-gesture (a click, a pinch, the window losing focus): lift every finger
    /// now. Returns false when touches go the ordinary way, where the caller sends its own cancel.
    func interruptTouches() -> Bool {
        guard let helper = touchHelper, helper.isReady, ordinaryPointers.isEmpty else { return false }
        helper.interrupt()
        return true
    }

    func press(_ keycode: UInt32, meta: UInt32 = 0) {
        send(.keycode(action: .down, keycode: keycode, repeatCount: 0, meta: meta))
        send(.keycode(action: .up, keycode: keycode, repeatCount: 0, meta: meta))
    }

    func home() { wakeForInput(); press(AndroidKey.home) }
    func recents() { wakeForInput(); press(AndroidKey.appSwitch) }
    func volumeUp() { press(AndroidKey.volumeUp) }
    func volumeDown() { press(AndroidKey.volumeDown) }
    func powerButton() { press(AndroidKey.power) }
    /// Turns the phone between portrait and landscape and holds it there (auto-rotate would undo it
    /// at once otherwise). The phone's own rotation settings come back when mirroring ends.
    func rotate() {
        guard !isDesktop, !rotating else { return } // one at a time, so a quick double press can't turn it the same way twice
        wakeForInput()
        // The hold applies to the phone's main screen; another display (e.g. DeX) gets a one-off rotate.
        guard displayId == 0 else { send(.rotateDevice); return }
        rotating = true
        let gen = generation
        let wasLandscape = isLandscape
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.rotating = false }
            if await !RotationLock.toggle(serial: self.serial, deviceID: self.deviceID) {
                guard self.isCurrent(gen) else { return }
                self.send(.rotateDevice) // the phone refused the setting: fall back to a one-off rotate
            }
            self.syncPhoneCleanup()
            // Wait for the new picture shape (up to 2.5 s) before deciding whether anything turned.
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(250))
                guard self.isCurrent(gen), self.phase == .running else { return }
                if self.isLandscape != wasLandscape { return }
            }
            // Rotation is held, but the app showing (e.g. the home screen) only supports one orientation.
            self.showToast(self.rotateSymbol,
                           "What's on screen only works in \(wasLandscape ? "landscape" : "portrait"). Other apps will rotate.",
                           duration: 4)
        }
    }
    @ObservationIgnored private var rotating = false

    /// Whether the phone is currently showing landscape, judged from the shape of its picture.
    var isLandscape: Bool { videoSize.width > videoSize.height }
    /// "Rotate to Landscape" / "Rotate to Portrait", for menus.
    var rotateTitle: String {
        guard videoSize.width > 0, videoSize.height > 0 else { return "Rotate" }
        return isLandscape ? "Rotate to Portrait" : "Rotate to Landscape"
    }
    var rotateSymbol: String { isLandscape ? "rectangle.portrait.rotate" : "rectangle.landscape.rotate" }
    func showNotifications() { wakeForInput(); send(.expandNotifications) }
    func showQuickSettings() { wakeForInput(); send(.expandSettings) }
    func requestKeyframe() { send(.resetVideo) }

    func back() {
        send(.backOrScreenOn(.down))
        send(.backOrScreenOn(.up))
    }

    /// The desktop window's current picture (set by its window), for screenshots.
    @ObservationIgnored var captureFrame: (() -> CGImage?)?

    func toggleScreen() {
        litForUnlock = false // the user chose; don't darken it later on their behalf
        setScreenOff(!screenOff, announce: true)
    }

    func setScreenOff(_ off: Bool, announce: Bool) {
        screenOff = off
        send(.setDisplayPower(!off))
        if announce {
            showToast(off ? "moon.fill" : "sun.max.fill",
                      off ? "Device screen off — still mirroring" : "Device screen on")
        }
    }

    func typeText(_ text: String) {
        // Android can only synthesize key events for characters on its keyboard map (roughly ASCII).
        // Anything else (accents, emoji, CJK) is delivered by pasting it instead.
        guard text.unicodeScalars.allSatisfy({ $0.isASCII }) else {
            clipboardSequence += 1
            send(.setClipboard(sequence: clipboardSequence, paste: true, text: text))
            return
        }
        // INJECT_TEXT is limited to 300 bytes; chunk longer strings.
        var chunk = ""
        for ch in text {
            if chunk.utf8.count + String(ch).utf8.count > 280 {
                send(.text(chunk)); chunk = ""
            }
            chunk.append(ch)
        }
        if !chunk.isEmpty { send(.text(chunk)) }
    }

    func pasteFromMac() {
        guard let text = NSPasteboard.general.string(forType: .string) else { return }
        clipboardSequence += 1
        send(.setClipboard(sequence: clipboardSequence, paste: true, text: text))
        pasteboardChangeCount = NSPasteboard.general.changeCount
    }

    func copyToMac(cut: Bool) {
        send(.getClipboard(copyKey: cut ? 2 : 1))
    }

    /// Pushes the Mac clipboard to the device if it changed since we last looked.
    func syncClipboardToDevice(force: Bool = false) {
        let pb = NSPasteboard.general
        guard force || pb.changeCount != pasteboardChangeCount else { return }
        pasteboardChangeCount = pb.changeCount
        // Respect password managers: never sync concealed or transient clipboard contents.
        let private_ = [NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
                        NSPasteboard.PasteboardType("org.nspasteboard.TransientType")]
        if pb.types?.contains(where: private_.contains) == true { return }
        guard let text = pb.string(forType: .string), !text.isEmpty else { return }
        clipboardSequence += 1
        send(.setClipboard(sequence: clipboardSequence, paste: false, text: text))
    }

    /// Some phones (Xiaomi, OPPO, realme) block computer input until an extra switch is turned on.
    @MainActor
    private func warnInputBlocked() {
        guard !warnedInputBlocked else { return }
        warnedInputBlocked = true
        showToast("hand.raised.fill",
                  "Your \(noun) is blocking taps and typing. Xiaomi: turn on “USB debugging (Security settings)”. OPPO/realme: turn on “Disable permission monitoring”. Then reconnect.",
                  duration: 9)
    }

    // MARK: - Foldables & displays

    @MainActor
    func setScreen(_ choice: ScreenChoice) async {
        guard let info = foldInfo, choice != screenChoice else { return }
        let previous = screenChoice
        screenChoice = choice
        if let error = await Foldable.apply(choice, info: info, serial: serial, deviceID: deviceID) {
            screenChoice = previous
            showToast("exclamationmark.triangle", error)
            return
        }
        if phase == .stopped {
            // The window closed while the switch was in flight.
            Foldable.release(serial: serial, deviceID: deviceID)
            return
        }
        UserDefaults.standard.set(choice.rawValue, forKey: screenChoiceKey)
        syncPhoneCleanup()
        if choice == .automatic { stopHingeWatch() } else { startHingeWatch() }
        switch choice {
        case .automatic: showToast(choice.symbol, "Following the device's fold")
        case .outer: showToast(choice.symbol, "Mirroring the outer screen")
        case .inner: showToast(choice.symbol, "Mirroring the inner screen")
        }
    }

    /// While a screen is forced, watch the physical hinge. If the user folds or unfolds the phone
    /// (or something else cancels the override) give control back, so the screen they're looking at works.
    private func startHingeWatch() {
        stopHingeWatch()
        hingeBaseline = nil
        hingeTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.5))
                guard let self, !Task.isCancelled, self.phase == .running, self.screenChoice != .automatic else { return }
                guard let status = await Foldable.status(serial: self.serial), !Task.isCancelled else { continue }
                if self.hingeBaseline == nil {
                    self.hingeBaseline = status.base
                    continue
                }
                if let base = status.base, base != self.hingeBaseline {
                    self.handBackToHinge(base: base, release: true)
                    return
                }
                if !status.overrideActive {
                    self.handBackToHinge(base: status.base, release: false)
                    return
                }
            }
        }
    }

    private func stopHingeWatch() {
        hingeTask?.cancel()
        hingeTask = nil
    }

    @MainActor
    private func handBackToHinge(base: Int?, release: Bool) {
        stopHingeWatch()
        if release { Foldable.release(serial: serial, deviceID: deviceID) } else { Foldable.markForced(deviceID, false) }
        syncPhoneCleanup()
        screenChoice = .automatic
        UserDefaults.standard.set(ScreenChoice.automatic.rawValue, forKey: screenChoiceKey)
        let message: String
        if let base, base == foldInfo?.inner.id {
            message = "Device unfolded — following the hinge again"
        } else if let base, base == foldInfo?.outer.id {
            message = "Device folded — following the hinge again"
        } else {
            message = "Following the device's fold again"
        }
        showToast(ScreenChoice.automatic.symbol, message)
    }

    func selectDisplay(_ id: Int) {
        guard id != displayId else { return }
        displayId = id
        start()
    }

    // MARK: - Utilities

    func showToast(_ symbol: String, _ message: String, persistent: Bool = false, duration: Double = 2.4) {
        toastTask?.cancel()
        toast = Toast(symbol: symbol, message: message, persistent: persistent)
        guard !persistent else { return }
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    @MainActor
    func takeScreenshot() async {
        showToast("camera.viewfinder", "Taking screenshot…", persistent: true)
        if deviceAsleep {
            wakeForInput()
            try? await Task.sleep(for: .milliseconds(900)) // let the screen draw before capturing
        }
        do {
            let png: Data
            if isDesktop {
                // The phone's screenshot tool only sees its own screen: take the desktop's current picture.
                guard let frame = captureFrame?(),
                      let data = NSBitmapImageRep(cgImage: frame).representation(using: .png, properties: [:]) else {
                    throw ADBError.failed("no picture")
                }
                png = data
            } else {
                let r = try await ADB.run(["exec-out", "screencap", "-p"], serial: serial, timeout: 20)
                guard r.ok, r.data.count > 100 else { throw ADBError.failed(r.combined) }
                png = r.data
            }
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
            let name = "\(windowTitle) \(formatter.string(from: Date())).png"
                .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            let desktopFolder = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
            let url = desktopFolder.appendingPathComponent(name)
            try png.write(to: url)
            if let image = NSImage(data: png) {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.writeObjects([image])
                pasteboardChangeCount = pb.changeCount
            }
            NSSound(named: "Grab")?.play()
            showToast("camera.viewfinder", "Screenshot saved to Desktop and copied")
        } catch {
            showToast("exclamationmark.triangle", "Screenshot failed")
        }
    }

    /// Installs APKs and copies other files to the device's Download folder.
    /// Drops made while a transfer is running are queued and handled in order.
    @MainActor
    func transfer(_ urls: [URL]) async {
        pendingTransfers.append(contentsOf: urls)
        guard !transferring else { return }
        transferring = true
        defer { transferring = false }
        var installed = 0, copied = 0, failed = 0
        var done = 0
        while !pendingTransfers.isEmpty {
            let url = pendingTransfers.removeFirst()
            done += 1
            let total = done + pendingTransfers.count
            let counter = total > 1 ? " (\(done)/\(total))" : ""
            if url.pathExtension.lowercased() == "apk" {
                showToast("shippingbox", "Installing \(url.lastPathComponent)…\(counter)", persistent: true)
                let r = try? await ADB.run(["install", "-r", url.path], serial: serial, timeout: 600)
                if r?.ok == true && r?.stdout.contains("Success") == true { installed += 1 } else { failed += 1 }
            } else {
                showToast("tray.and.arrow.down", "Sending \(url.lastPathComponent)…\(counter)", persistent: true)
                let dest = "/sdcard/Download/" + url.lastPathComponent
                let r = try? await ADB.run(["push", url.path, dest], serial: serial, timeout: 1800)
                if r?.ok == true {
                    copied += 1
                    send(.scanFile(dest)) // make photos/videos show up in the gallery right away
                } else { failed += 1 }
            }
        }
        var parts: [String] = []
        if installed > 0 { parts.append(installed == 1 ? "App installed" : "\(installed) apps installed") }
        if copied > 0 { parts.append(copied == 1 ? "File saved to Downloads" : "\(copied) files saved to Downloads") }
        if failed > 0 { parts.append("\(failed) failed") }
        showToast(failed > 0 && installed + copied == 0 ? "exclamationmark.triangle" : "checkmark.circle.fill",
                  parts.joined(separator: " · "))
    }
}
