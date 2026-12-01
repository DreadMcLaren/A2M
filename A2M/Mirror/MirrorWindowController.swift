import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Hosting view that ignores clicks while the video is live, so the overlay never steals input.
final class OverlayHostingView<Content: View>: NSHostingView<Content> {
    weak var session: MirrorSession?

    override func hitTest(_ point: NSPoint) -> NSView? {
        // While mirroring, clicks go to the phone — except when the unlock panel is up.
        if let session, session.phase == .running, !session.showsUnlockPanel { return nil }
        return super.hitTest(point)
    }
}

final class MirrorContainerView: NSView {
    static let stripHeight: CGFloat = 34
    let videoView: MirrorVideoView
    let titleBar: NSView
    let overlay: NSView

    init(videoView: MirrorVideoView, titleBar: NSView, overlay: NSView) {
        self.videoView = videoView
        self.titleBar = titleBar
        self.overlay = overlay
        super.init(frame: NSRect(x: 0, y: 0, width: 360, height: 760))
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        addSubview(videoView)
        addSubview(overlay)
        addSubview(titleBar)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let h = Self.stripHeight
        titleBar.frame = NSRect(x: 0, y: bounds.height - h, width: bounds.width, height: h)
        let videoRect = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - h))
        videoView.frame = videoRect
        overlay.frame = videoRect
    }
}

final class MirrorWindowController: NSWindowController, NSWindowDelegate {
    let session: MirrorSession
    let videoView = MirrorVideoView(frame: .zero)
    private var aspect: CGFloat = 9.0 / 19.5
    private var hasSized = false

    var isPinned = false {
        didSet { applyPinned() }
    }

    private func applyPinned() {
        window?.level = isPinned ? .floating : .normal
        MirrorManager.shared.objectWillChangeKeyState()
    }

    private var frameKey: String { (session.isDesktop ? "MirrorFrame.desktop." : "MirrorFrame.") + session.deviceID }

    init(device: AndroidDevice, serial: String? = nil, desktop: DesktopKind? = nil) {
        session = MirrorSession(serial: serial ?? device.serial, deviceID: device.id, title: device.displayName, desktop: desktop)
        session.isTablet = device.isTablet
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 780),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = session.windowTitle
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = false
        // A desktop can go full screen, like DeX on a monitor; a phone window keeps its phone shape.
        window.collectionBehavior = desktop != nil ? [.fullScreenPrimary, .managed] : [.fullScreenNone, .managed]
        window.minSize = desktop != nil ? NSSize(width: 560, height: 380) : NSSize(width: 240, height: 300)
        window.tabbingMode = .disallowed
        window.appearance = NSAppearance(named: .darkAqua)

        super.init(window: window)

        let titleBar = NSHostingView(rootView: MirrorTitleBar(session: session, controller: nil))
        let overlay = OverlayHostingView(rootView: MirrorOverlay(session: session))
        overlay.session = session
        titleBar.safeAreaRegions = []
        overlay.safeAreaRegions = []
        titleBar.rootView = MirrorTitleBar(session: session, controller: self)
        window.contentView = MirrorContainerView(videoView: videoView, titleBar: titleBar, overlay: overlay)
        window.delegate = self
        window.initialFirstResponder = videoView

        videoView.session = session
        let video = videoView
        session.onSample = { [weak video] sample, smoothing in video?.enqueue(sample, smoothing: smoothing) }
        session.onVideoSizeChange = { [weak self] size in
            guard let self else { return }
            self.window?.title = self.session.windowTitle
            self.adapt(to: size)
        }
        session.onReset = { [weak video] in video?.reset() }
        session.onKeyboardToPhone = { [weak self] in
            guard let self, let window = self.window, window.isKeyWindow else { return }
            window.makeFirstResponder(self.videoView)
        }

        isPinned = UserDefaults.standard.bool(forKey: Pref.alwaysOnTop)
        applyPinned()
        if desktop != nil {
            // The virtual screen is sized for the Mac screen this window opens on, shown at 1:1.
            let geometry = DesktopMode.geometry(for: NSScreen.main)
            session.desktopGeometry = geometry
            aspect = geometry.points.width / geometry.points.height
            session.captureFrame = { [weak video] in video?.currentFrameImage() }
        }
        sizeWindow(videoSize: session.desktopGeometry.map { CGSize(width: $0.width, height: $0.height) }
                   ?? CGSize(width: 9, height: 19.5), animate: false)
        if let saved = UserDefaults.standard.string(forKey: frameKey) {
            // Reopen where this device's window was last time.
            let old = NSRectFromString(saved)
            window.setFrameOrigin(NSPoint(x: old.midX - window.frame.width / 2, y: old.midY - window.frame.height / 2))
        } else {
            window.center()
            // Cascade so several devices don't open exactly on top of each other.
            let offset = CGFloat(MirrorManager.shared.controllers.count) * 28
            window.setFrameOrigin(NSPoint(x: window.frame.minX + offset, y: window.frame.minY - offset))
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Sizing

    private var lastVideoSize: CGSize?

    private func adapt(to size: CGSize) {
        let newAspect = size.width / size.height
        defer {
            aspect = newAspect
            lastVideoSize = size
            hasSized = true
        }
        guard hasSized, let old = lastVideoSize, old.width > 0, old.height > 0, let window else {
            sizeWindow(videoSize: size, animate: hasSized)
            return
        }
        let strip = MirrorContainerView.stripHeight
        let area = CGSize(width: window.frame.width, height: window.frame.height - strip)
        let oldAspect = old.width / old.height
        let target: CGSize
        if abs(newAspect / oldAspect - 1) < 0.02 {
            // Same shape (e.g. resolution changed on reconnect): keep the window as it is.
            target = CGSize(width: area.width, height: area.width / newAspect)
        } else if abs(newAspect * oldAspect - 1) < 0.04 {
            // Rotation: keep the longest edge so the device feels like it turned in place.
            let longest = max(area.width, area.height)
            target = newAspect < 1 ? CGSize(width: longest * newAspect, height: longest)
                                   : CGSize(width: longest, height: longest / newAspect)
        } else {
            // Fold/unfold or a different display: keep the on-screen scale, so unfolding a
            // Fold makes the window grow sideways just like the device does.
            let scale = area.width / old.width
            target = CGSize(width: size.width * scale, height: size.height * scale)
        }
        place(videoArea: target, animate: true)
    }

    /// Resizes the window to show `videoArea` (in points), centred where it is now and kept on screen.
    private func place(videoArea: CGSize, animate: Bool) {
        guard let window else { return }
        let strip = MirrorContainerView.stripHeight
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var w = videoArea.width, h = videoArea.height
        let fit = min(1, visible.width * 0.95 / w, (visible.height * 0.95 - strip) / h)
        w = (w * fit).rounded()
        h = (h * fit).rounded()
        var frame = window.frame
        let center = NSPoint(x: frame.midX, y: frame.midY)
        frame.size = NSSize(width: w, height: h + strip)
        frame.origin = NSPoint(x: center.x - frame.width / 2, y: center.y - frame.height / 2)
        frame.origin.x = min(max(frame.origin.x, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - frame.height)
        window.setFrame(frame, display: true, animate: animate)
    }

    private func sizeWindow(videoSize: CGSize, animate: Bool) {
        guard let window else { return }
        let strip = MirrorContainerView.stripHeight
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let a = videoSize.width / videoSize.height
        var w: CGFloat, h: CGFloat

        if let g = session.desktopGeometry, session.isDesktop {
            // A desktop opens at 1:1 (crisp), or as large as it was left last time.
            if let saved = UserDefaults.standard.string(forKey: frameKey).map(NSRectFromString), saved.width > 0, !hasSized {
                w = saved.width; h = w / a
            } else if hasSized {
                w = window.frame.width; h = w / a
            } else {
                w = g.points.width; h = g.points.height
            }
        } else if hasSized {
            // Keep the longest edge when rotating so the device feels like it turned in place.
            let current = window.frame.size
            let longest = max(current.width, current.height - strip)
            if a < 1 { h = longest; w = h * a } else { w = longest; h = w / a }
        } else if let saved = UserDefaults.standard.string(forKey: frameKey).map(NSRectFromString), saved.width > 0 {
            let longest = max(saved.width, saved.height - strip)
            if a < 1 { h = longest; w = h * a } else { w = longest; h = w / a }
        } else if a < 1 {
            h = visible.height * 0.78 - strip
            w = h * a
        } else {
            w = min(visible.width * 0.62, (visible.height * 0.78 - strip) * a)
            h = w / a
        }
        let maxW = visible.width * 0.95, maxH = visible.height * 0.95 - strip
        let scale = min(1, maxW / w, maxH / h)
        w = (w * scale).rounded()
        h = (h * scale).rounded()

        var frame = window.frame
        let center = NSPoint(x: frame.midX, y: frame.midY)
        frame.size = NSSize(width: w, height: h + strip)
        frame.origin = NSPoint(x: center.x - frame.width / 2, y: center.y - frame.height / 2)
        frame.origin.x = min(max(frame.origin.x, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - frame.height)
        window.setFrame(frame, display: true, animate: animate)
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let strip = MirrorContainerView.stripHeight
        let old = sender.frame.size
        if abs(frameSize.width - old.width) >= abs(frameSize.height - old.height) {
            return NSSize(width: frameSize.width, height: (frameSize.width / aspect + strip).rounded())
        } else {
            return NSSize(width: ((frameSize.height - strip) * aspect).rounded(), height: frameSize.height)
        }
    }

    /// The green button / title-bar double-click zooms to the largest size that keeps the device's shape.
    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
        let strip = MirrorContainerView.stripHeight
        var h = newFrame.height - strip
        var w = h * aspect
        if w > newFrame.width { w = newFrame.width; h = w / aspect }
        let size = NSSize(width: w.rounded(), height: (h + strip).rounded())
        return NSRect(x: window.frame.midX - size.width / 2, y: newFrame.maxY - size.height,
                      width: size.width, height: size.height)
            .clamped(to: newFrame)
    }

    // MARK: - Window events

    func windowDidBecomeKey(_ notification: Notification) {
        MirrorManager.shared.keyController = self
        // Keys go to the phone — unless the unlock panel is up, whose PIN field keeps the keyboard.
        if !session.showsUnlockPanel { window?.makeFirstResponder(videoView) }
        session.syncClipboardToDevice()
    }

    func windowDidResignKey(_ notification: Notification) {
        videoView.releaseAllInput()
        if MirrorManager.shared.keyController === self { MirrorManager.shared.keyController = nil }
    }

    func saveFrame() {
        if let window, hasSized { UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: frameKey) }
    }

    /// Ends mirroring and goes back to the device list. Closing the window stops the session, which
    /// also hands the phone back its own screen, timeout and fold settings.
    func disconnect() {
        videoView.releaseAllInput()
        if session.isDesktop { window?.close(); return } // ending a desktop leaves you where you were
        window?.close()
        AppActions.openDevices?()
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) {
        videoView.releaseAllInput()
        videoView.stopRefreshUpdates()
        saveFrame()
        MirrorManager.shared.willClose(self) // a desktop handing back to the phone window opens it first
        session.stop()
        MirrorManager.shared.closed(self)
    }

    func chooseFilesToSend() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Send"
        panel.message = "APKs are installed; other files are saved to the device's Downloads folder."
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self else { return }
            let urls = panel.urls
            Task { await self.session.transfer(urls) }
        }
    }
}

private extension NSRect {
    func clamped(to bounds: NSRect) -> NSRect {
        var r = self
        r.origin.x = Swift.min(Swift.max(r.minX, bounds.minX), bounds.maxX - r.width)
        r.origin.y = Swift.min(Swift.max(r.minY, bounds.minY), bounds.maxY - r.height)
        return r
    }
}

/// Tracks open mirror windows (one per physical device) and which one is frontmost.
@Observable
final class MirrorManager {
    static let shared = MirrorManager()

    /// Keyed by device id (the phone, not the cable/Wi‑Fi link).
    private(set) var controllers: [String: MirrorWindowController] = [:]
    var keyController: MirrorWindowController?
    private(set) var pinRevision = 0

    var keySession: MirrorSession? { keyController?.session }

    func objectWillChangeKeyState() { pinRevision += 1 }

    private static func desktopKey(_ deviceID: String) -> String { deviceID + "#desktop" }

    /// Phones whose window A2M closed to make way for their desktop: it comes back when the desktop closes.
    private var phoneClosedForDesktop: Set<String> = []
    /// Set while the app quits, so closing windows doesn't open others.
    private var terminating = false

    /// The phone window for a device, matched by identity or by any of its adb links.
    func controller(for device: AndroidDevice) -> MirrorWindowController? {
        if let c = controllers[device.id] { return c }
        guard let (key, c) = controllers.first(where: { _, c in
            !c.session.isDesktop
                && (device.links.contains { $0.serial == c.session.serial } || c.session.deviceID == device.id)
        }) else { return nil }
        // The device's identity became known after the window opened (e.g. `-mirror <serial>`).
        controllers[key] = nil
        controllers[device.id] = c
        if Foldable.isMarkedForced(c.session.deviceID) {
            Foldable.markForced(c.session.deviceID, false)
            Foldable.markForced(device.id, true)
        }
        Foldable.moveSavedFoldLock(from: c.session.deviceID, to: device.id)
        RotationLock.moveSaved(from: c.session.deviceID, to: device.id)
        DeviceSettings.moveSaved(from: c.session.deviceID, to: device.id)
        c.session.deviceID = device.id
        return c
    }

    /// The desktop (Samsung DeX / Desktop Mode) window for a device, if open.
    func desktopController(for device: AndroidDevice) -> MirrorWindowController? {
        controllers[Self.desktopKey(device.id)]
    }

    /// A phone or desktop window is open for the device.
    func isMirroring(_ device: AndroidDevice) -> Bool { controller(for: device) != nil || desktopController(for: device) != nil }

    /// Any window connecting or mirroring right now (restarting adb would cut it off).
    var hasLiveSession: Bool { controllers.values.contains { $0.session.phase.isLive } }

    /// Other live sessions of the same phone (its phone or desktop window), which share its settings and audio.
    func otherSessions(of deviceID: String, besides session: MirrorSession) -> [MirrorSession] {
        controllers.values.map(\.session).filter { other in
            other !== session && other.deviceID == deviceID && other.phase.isLive
        }
    }

    /// The link a desktop window uses: the phone window's, if it's mirroring (so both stay on one link and
    /// can't be split by only one of them dropping), else the device's preferred one.
    private func linkForDesktop(_ device: AndroidDevice) -> String {
        if let phone = controller(for: device)?.session, phone.phase.isLive,
           device.readyLinks.contains(where: { $0.serial == phone.serial }) { return phone.serial }
        return device.serial
    }

    /// Opens (or brings forward) the device's desktop window: Samsung DeX, or the experimental Desktop Mode
    /// (after asking once, as it switches on a developer setting).
    @MainActor
    func openDesktop(_ device: AndroidDevice) {
        guard let kind = device.desktopKind else { return }
        if let existing = desktopController(for: device) {
            existing.window?.makeKeyAndOrderFront(nil)
            switch existing.session.phase {
            case .failed, .stopped: existing.session.serial = linkForDesktop(device); existing.session.start()
            default: break
            }
            return
        }
        if kind == .experimental, !DesktopMode.askConsent(for: device) { return }
        SavedDevices.shared.unforget(device.id)
        let controller = MirrorWindowController(device: device, serial: linkForDesktop(device), desktop: kind)
        controllers[Self.desktopKey(device.id)] = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.session.start()
        // The desktop takes the phone window's place unless the user keeps both (Settings › General).
        // Closed after the desktop has started, so the phone settings both use stay in place throughout.
        if !UserDefaults.standard.bool(forKey: Pref.keepPhoneWithDesktop), let phone = self.controller(for: device) {
            phoneClosedForDesktop.insert(device.id)
            phone.window?.close()
        }
    }

    /// Opens (or brings forward) the mirror window. `serial` forces a specific link (USB or Wi‑Fi).
    @MainActor
    func open(_ device: AndroidDevice, serial: String? = nil) {
        SavedDevices.shared.unforget(device.id)
        phoneClosedForDesktop.remove(device.id) // opened now: closing the desktop needn't bring it back
        if let existing = controller(for: device) {
            existing.window?.makeKeyAndOrderFront(nil)
            let wanted = serial ?? device.serial
            switch existing.session.phase {
            case .failed, .stopped:
                existing.session.serial = wanted
                existing.session.start()
            default:
                if serial != nil, wanted != existing.session.serial {
                    existing.session.serial = wanted // user picked the other link
                    existing.session.start()
                }
            }
            return
        }
        let controller = MirrorWindowController(device: device, serial: serial)
        controllers[device.id] = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.session.start()
    }

    /// Reconnects windows whose link dropped, over whichever link is available now
    /// (e.g. Wi‑Fi went away but the cable is plugged in, or the phone came back).
    func devicesChanged(_ devices: [AndroidDevice]) {
        for device in devices {
            for controller in [controller(for: device), desktopController(for: device)].compactMap({ $0 }) {
                let session = controller.session
                if session.isTablet != device.isTablet { session.isTablet = device.isTablet } // learned after it opened
                guard case .failed = session.phase, session.lostConnection, !device.readyLinks.isEmpty,
                      Date() >= session.nextAutoRetry else { continue }
                // Prefer a different link than the one that just failed, if there is one.
                let alternatives = device.readyLinks.filter { $0.serial != session.serial }
                let preferred = device.serial
                let next = alternatives.contains { $0.serial == preferred } ? preferred
                    : (alternatives.first?.serial ?? preferred)
                let switched = (AndroidDevice.Kind.of(next) == .wifi) != session.isWireless
                session.serial = next
                session.autoRetryCount += 1
                session.nextAutoRetry = Date().addingTimeInterval(min(pow(2, Double(session.autoRetryCount)), 30))
                session.start()
                if switched {
                    session.showToast(session.isWireless ? "wifi" : "cable.connector",
                                      session.isWireless ? "Reconnected over Wi‑Fi" : "Wi‑Fi dropped — continuing over USB")
                }
            }
        }
    }

    /// A window is about to close (before its session stops). A desktop that took the phone window's place
    /// brings the phone window back first, so the phone is never left without a window in between — its
    /// settings would be put back (its own short screen timeout can then lock it at once).
    @MainActor
    func willClose(_ controller: MirrorWindowController) {
        let deviceID = controller.session.deviceID
        // Only a desktop closing hands back (the phone window closing to make way for it must keep the mark).
        guard controller.session.isDesktop, phoneClosedForDesktop.remove(deviceID) != nil, !terminating,
              let device = DeviceStore.shared.device(withID: deviceID), device.state == .device else { return }
        open(device)
    }

    func closed(_ controller: MirrorWindowController) {
        controllers = controllers.filter { $0.value !== controller }
        if keyController === controller { keyController = nil }
        // "Lock device when closing the window": only when the last window of the phone closes. Switching
        // between the phone window and its desktop is a hand-off, not leaving the phone.
        let session = controller.session
        if !terminating, UserDefaults.standard.bool(forKey: Pref.powerOffOnClose),
           !controllers.values.contains(where: { $0.session.deviceID == session.deviceID && $0.session.phase.isLive }) {
            Self.lockPhone(serial: session.serial)
        }
    }

    /// Locks the phone (see MirrorSession.lockScript).
    private static func lockPhone(serial: String) {
        ADB.detached(["shell", MirrorSession.lockScript], serial: serial)
    }

    func stopAll() {
        terminating = true
        if UserDefaults.standard.bool(forKey: Pref.powerOffOnClose) {
            // Quitting closes every window: lock each phone once.
            var locked: Set<String> = []
            for c in controllers.values where c.session.phase.isLive && locked.insert(c.session.deviceID).inserted {
                Self.lockPhone(serial: c.session.serial)
            }
        }
        for c in controllers.values {
            c.videoView.releaseAllInput()
            c.saveFrame()
            c.session.stop()
        }
    }

    func setAllPinned(_ pinned: Bool) {
        for c in controllers.values { c.isPinned = pinned }
    }
}
