import AppKit
import AVFoundation
import CoreImage

/// Hosts the hardware-decoded video layer and translates Mac input into Android input.
final class MirrorVideoView: NSView {
    let displayLayer = AVSampleBufferDisplayLayer()
    weak var session: MirrorSession? {
        didSet { updateTrackingAreas() } // a desktop window tracks the pointer (hover)
    }

    private var touchActive = false
    private var pinch: (center: CGPoint, distance: CGFloat, scale: CGFloat, size: CGSize)?
    private var heldKeys: [UInt16: UInt32] = [:] // mac keyCode -> android keycode currently down

    // Frame pacing (video thread only): the layer shows each frame at its timestamp on this clock,
    // which runs `pacer.delay` behind the Mac's own clock.
    private let timebase: CMTimebase?
    private var pacer = FramePacer(maxBuffer: 0)
    private let pacerLock = NSLock()
    private var pacerNeedsReset = true
    private var linkJitter: Double = 0 // guarded by pacerLock
    private var timebaseDelay: Double? // the delay the timebase was last set to; guarded by pacerLock
    private var playbackLog = PlaybackLog.Video() // guarded by pacerLock

    /// The link is holding traffic back in bursts (e.g. a Mac whose Wi‑Fi pauses twice a second). Touches
    /// sent to the phone then arrive in clumps too, which throws off Android's fling-speed estimate.
    var linkIsBursty: Bool {
        #if DEBUG
        if let forceBurstyLink { return forceBurstyLink }
        #endif
        return pacerLock.withLock { linkJitter } > 0.03
    }
    #if DEBUG
    /// Development only: pretend the link is (or isn't) bursty.
    var forceBurstyLink: Bool?
    #endif

    override init(frame: NSRect) {
        var tb: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(),
                                        timebaseOut: &tb)
        timebase = tb
        super.init(frame: frame)
        if let tb {
            CMTimebaseSetRate(tb, rate: 1)
            displayLayer.controlTimebase = tb
        }
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(displayLayer)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        CATransaction.commit()
    }

    // Called from the video thread. `smoothing` is the most delay that may be added to even out
    // network jitter (0 shows every frame the moment it arrives).
    func enqueue(_ sample: CMSampleBuffer, smoothing: Double) {
        noteFrameArrived()
        let renderer = displayLayer.sampleBufferRenderer
        if renderer.status == .failed {
            renderer.flush()
            session?.requestKeyframe()
        }
        pacerLock.lock()
        if pacerNeedsReset || pacer.maxBuffer != smoothing {
            pacer = FramePacer(maxBuffer: smoothing)
            pacerNeedsReset = false
            timebaseDelay = nil
        }
        let arrival = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        // With sound playing, the picture waits for it if the sound needs longer (see AVSync).
        let shownAfter = refreshLock.withLock { displayLatency }
        let sync = session?.avSync
        let floor = sync?.videoFloor(now: arrival, displayLatency: shownAfter)
        let decision = pacer.frame(arrival: arrival, timestamp: timestamp, floor: floor) // also measures the link
        linkJitter = pacer.jitter
        let ownNeed = pacer.ownTarget
        let timed = (smoothing > 0 || floor != nil) && timebase != nil
        // The clock frames are shown by: set whenever the delay changes, and whenever timed showing
        // starts (it isn't kept up while frames are shown the moment they arrive).
        var anchor: Double?
        if timed {
            anchor = decision.newDelay ?? (timebaseDelay == nil ? pacer.delay : nil)
            if let anchor { timebaseDelay = anchor }
        } else {
            timebaseDelay = nil
        }
        playbackLog.frame(arrival: arrival, late: timed && decision.showNow, retimed: anchor != nil,
                          delay: pacer.delay, own: ownNeed, floor: floor, jitter: pacer.jitter)
        pacerLock.unlock()
        if let ownNeed { sync?.setVideoNeed(ownNeed + shownAfter, now: arrival) }

        guard timed, let timebase else {
            // Smoothing off and no sound to wait for: every frame the moment it arrives (lowest latency).
            Self.markDisplayImmediately(sample)
            renderer.enqueue(sample)
            return
        }

        if let anchor {
            // Frame time = Mac time − delay, so each frame appears `delay` after it was captured.
            CMTimebaseSetTime(timebase, time: CMTime(seconds: arrival - anchor, preferredTimescale: 1_000_000))
        }
        if decision.showNow { Self.markDisplayImmediately(sample) }
        renderer.enqueue(sample)
    }

    private static func markDisplayImmediately(_ sample: CMSampleBuffer) {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
              CFArrayGetCount(attachments) > 0 else { return }
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }

    func reset() {
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        pacerLock.lock()
        pacerNeedsReset = true // a new stream starts its own timing (and its own clock anchor)
        pacerLock.unlock()
    }

    // MARK: - Display refresh rate

    // ProMotion displays (and some external monitors) slow their refresh down unless an app says it
    // needs more. While video is coming in, ask the screen the window is on for its full rate (120 Hz
    // ProMotion, 144/165 Hz monitors…) so every frame of a 90/120 fps phone gets shown; when the phone's
    // screen is still (no frames), stop asking so the display can idle and save power. The display link
    // belongs to the view, so macOS moves it with the window to whichever screen it's on.
    private var refreshLink: CADisplayLink?
    private var screenObserver: NSObjectProtocol?
    private let refreshLock = NSLock()
    private var lastFrameTime: CFTimeInterval = 0   // guarded by refreshLock
    private var refreshRunning = false              // guarded by refreshLock
    /// From a frame's due time to it being on screen: the wait for the next refresh plus the compositor's
    /// frame, about 1.5 refreshes (12 ms at 120 Hz, 25 ms at 60). Guarded by refreshLock.
    private var displayLatency: Double = 0.025
    private static let idleAfter: CFTimeInterval = 1.0

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshLink?.invalidate()
        refreshLink = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        refreshLock.withLock { refreshRunning = false }
        guard let window else { return }
        let link = displayLink(target: self, selector: #selector(refreshTick(_:)))
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        refreshLink = link
        updatePreferredRefreshRate()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeScreenNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updatePreferredRefreshRate() }
        }
    }

    /// Releases the display link (it holds on to this view); call when the window closes.
    func stopRefreshUpdates() {
        refreshLink?.invalidate()
        refreshLink = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        refreshLock.withLock { refreshRunning = true } // stops frames that are still arriving from re-arming it
    }

    /// The rate to ask for: the full rate of the screen the window is on.
    private func updatePreferredRefreshRate() {
        guard let refreshLink else { return }
        let maxRate = Float(max(window?.screen?.maximumFramesPerSecond ?? 60, 30))
        refreshLock.withLock { displayLatency = 1.5 / Double(maxRate) }
        refreshLink.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, maxRate), maximum: maxRate, preferred: maxRate)
    }

    /// Video thread: a frame arrived. Starts asking for the full refresh rate if it wasn't already.
    private func noteFrameArrived() {
        let now = CACurrentMediaTime()
        let wake: Bool = refreshLock.withLock {
            lastFrameTime = now
            if refreshRunning { return false }
            refreshRunning = true
            return true
        }
        if wake {
            DispatchQueue.main.async { [weak self] in self?.refreshLink?.isPaused = false }
        }
    }

    @objc private func refreshTick(_ link: CADisplayLink) {
        let idle: Bool = refreshLock.withLock {
            guard CACurrentMediaTime() - lastFrameTime > Self.idleAfter else { return false }
            refreshRunning = false
            return true
        }
        if idle { link.isPaused = true }
    }

    // MARK: - Coordinates

    private struct DevicePoint {
        var x: Int32, y: Int32, w: UInt16, h: UInt16
        var inside: Bool
    }

    private func devicePoint(_ event: NSEvent) -> DevicePoint? {
        guard let session, session.phase == .running, session.videoSize.width > 0 else { return nil }
        let vs = session.videoSize
        let rect = AVMakeRect(aspectRatio: vs, insideRect: bounds)
        guard rect.width > 0, rect.height > 0 else { return nil }
        let p = convert(event.locationInWindow, from: nil)
        let nx = (p.x - rect.minX) / rect.width
        let ny = (p.y - rect.minY) / rect.height
        let inside = (0...1).contains(nx) && (0...1).contains(ny)
        let cx = min(max(nx, 0), 1), cy = min(max(ny, 0), 1)
        return DevicePoint(x: Int32(cx * (vs.width - 1)), y: Int32(cy * (vs.height - 1)),
                           w: UInt16(vs.width), h: UInt16(vs.height), inside: inside)
    }

    private func sendTouch(_ action: AndroidMotionAction, _ p: DevicePoint, at time: TimeInterval) {
        session?.sendTouch(action, pointer: Scrcpy.pointerFinger, x: p.x, y: p.y, width: p.w, height: p.h,
                           time: time, paced: false) // a click lands as soon as it can
    }

    /// Lifts any finger or key still held on the device (e.g. when the window loses focus mid-gesture).
    func releaseAllInput() {
        if touchActive, let session, session.videoSize.width > 0, !session.interruptTouches() {
            let vs = session.videoSize
            session.send(.touch(action: .cancel, pointer: Scrcpy.pointerFinger, x: 0, y: 0,
                                width: UInt16(vs.width), height: UInt16(vs.height),
                                pressure: 0, actionButton: 0, buttons: 0))
        }
        touchActive = false
        releaseMouseButtons()
        endPinch()
        endScrollDrag(fling: false)
        for code in heldKeys.values {
            session?.send(.keycode(action: .up, keycode: code, repeatCount: 0, meta: 0))
        }
        heldKeys.removeAll()
    }

    // MARK: - Pinch (trackpad magnify → two virtual fingers)

    private func pinchFingers(_ p: (center: CGPoint, distance: CGFloat, scale: CGFloat, size: CGSize)) -> (CGPoint, CGPoint) {
        let half = min(max(p.distance * p.scale, 24), max(p.size.width, p.size.height)) / 2
        let a = CGPoint(x: min(max(p.center.x - half, 0), p.size.width - 1), y: p.center.y)
        let b = CGPoint(x: min(max(p.center.x + half, 0), p.size.width - 1), y: p.center.y)
        return (a, b)
    }

    private func sendPinch(_ action: AndroidMotionAction, finger: UInt64, at point: CGPoint, size: CGSize,
                           time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        session?.sendTouch(action, pointer: finger, x: Int32(point.x), y: Int32(point.y),
                           width: UInt16(size.width), height: UInt16(size.height), time: time, paced: true)
    }

    override func magnify(with event: NSEvent) {
        guard !isDesktop else { return } // a desktop has no two-finger zoom; apps zoom with ⌘+/⌘−
        switch event.phase {
        case .began:
            endScrollDrag(fling: false)
            guard !touchActive, let p = devicePoint(event), p.inside, let session else { return }
            session.wakeForInput()
            let size = session.videoSize
            pinch = (CGPoint(x: CGFloat(p.x), y: CGFloat(p.y)), min(size.width, size.height) * 0.25, 1, size)
            let (a, b) = pinchFingers(pinch!)
            sendPinch(.down, finger: Scrcpy.pointerFinger, at: a, size: size, time: event.timestamp)
            sendPinch(.down, finger: Scrcpy.pointerVirtualFinger, at: b, size: size, time: event.timestamp)
        case .changed:
            guard var current = pinch else { return }
            current.scale = max(0.1, current.scale * (1 + event.magnification))
            pinch = current
            let (a, b) = pinchFingers(current)
            sendPinch(.move, finger: Scrcpy.pointerFinger, at: a, size: current.size, time: event.timestamp)
            sendPinch(.move, finger: Scrcpy.pointerVirtualFinger, at: b, size: current.size, time: event.timestamp)
        default:
            endPinch(at: event.timestamp)
        }
    }

    private func endPinch(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let current = pinch else { return }
        pinch = nil
        let (a, b) = pinchFingers(current)
        sendPinch(.up, finger: Scrcpy.pointerVirtualFinger, at: b, size: current.size, time: time)
        sendPinch(.up, finger: Scrcpy.pointerFinger, at: a, size: current.size, time: time)
    }

    // MARK: - Mouse

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if isDesktop { mouseButton(event, AndroidButton.primary, down: true); return }
        endScrollDrag(fling: false)
        guard pinch == nil, let p = devicePoint(event), p.inside else { return }
        session?.wakeForInput()
        touchActive = true
        sendTouch(.down, p, at: event.timestamp)
    }

    override func mouseDragged(with event: NSEvent) {
        if isDesktop { mouseMove(event); return }
        guard touchActive, let p = devicePoint(event) else { return }
        sendTouch(.move, p, at: event.timestamp)
    }

    override func mouseUp(with event: NSEvent) {
        if isDesktop { mouseButton(event, AndroidButton.primary, down: false); return }
        guard touchActive else { return }
        touchActive = false
        if let p = devicePoint(event) { sendTouch(.up, p, at: event.timestamp) }
    }

    override func rightMouseDown(with event: NSEvent) {
        // A desktop's right-click opens context menus, as on a computer; on the phone it's Back.
        if isDesktop { mouseButton(event, AndroidButton.secondary, down: true); return }
        session?.back()
    }

    override func rightMouseUp(with event: NSEvent) {
        if isDesktop { mouseButton(event, AndroidButton.secondary, down: false) }
    }

    override func rightMouseDragged(with event: NSEvent) {
        if isDesktop { mouseMove(event) }
    }

    override func otherMouseUp(with event: NSEvent) {
        if isDesktop, let button = Self.desktopButton(event.buttonNumber) { mouseButton(event, button, down: false) }
    }

    override func otherMouseDragged(with event: NSEvent) {
        if isDesktop { mouseMove(event) }
    }

    override func mouseMoved(with event: NSEvent) {
        if isDesktop { mouseMove(event) }
    }

    override func otherMouseDown(with event: NSEvent) {
        if isDesktop {
            if let button = Self.desktopButton(event.buttonNumber) { mouseButton(event, button, down: true) }
            return
        }
        session?.wakeForInput()
        switch event.buttonNumber {
        case 2: session?.home()
        case 3: session?.back()
        case 4: session?.recents()
        default: break
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if isDesktop {
            // A desktop scrolls like a computer: wheel and trackpad (with its momentum) send scroll events
            // where the pointer is. Trackpad deltas are in points; ten of them make about one wheel notch.
            guard let p = devicePoint(event), p.inside else { return }
            let scale: CGFloat = event.hasPreciseScrollingDeltas ? 0.1 : 1
            let dx = -event.scrollingDeltaX * scale, dy = event.scrollingDeltaY * scale
            guard dx != 0 || dy != 0 else { return }
            session?.send(.scroll(x: p.x, y: p.y, width: p.w, height: p.h,
                                  h: Float(max(-16, min(16, dx))), v: Float(max(-16, min(16, dy))), buttons: mouseButtons))
            return
        }
        // Trackpad / Magic Mouse: drive a virtual finger, so content follows your fingers pixel for pixel
        // and the phone's own fling carries it on when you let go — just like scrolling on the phone.
        if event.hasPreciseScrollingDeltas && (event.phase != [] || event.momentumPhase != []) {
            trackpadScroll(event)
            return
        }
        // Mouse wheel: a wheel notch per click, which Android apps handle natively. Mice with smooth
        // scrolling send fine-grained deltas without gesture phases; those are scaled to notches.
        guard let p = devicePoint(event), p.inside else { return }
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 0.1 : 1
        let dx = -event.scrollingDeltaX * scale
        let dy = event.scrollingDeltaY * scale
        guard dx != 0 || dy != 0 else { return }
        session?.wakeForInput()
        session?.sendWheel(x: p.x, y: p.y, width: p.w, height: p.h, h: Float(dx), v: Float(dy),
                           time: event.timestamp, discrete: !event.hasPreciseScrollingDeltas)
    }

    // MARK: - Trackpad scrolling → finger drag
    //
    // A trackpad or Magic Mouse scroll drives a virtual finger: it goes down under the pointer, follows the
    // fingers pixel for pixel, and lifts when they lift, so the phone's own fling carries the content on.
    //
    // Normally the touches go through A2M's helper on the phone (see TouchHelper), which replays them at
    // the spacing they were made, so the drag is smooth and the fling matches the gesture on any link.
    //
    // Without the helper, Android works out the fling speed from when the touch moves arrive. On a link
    // that holds traffic back in bursts (a Mac whose Wi‑Fi pauses), moves arrive in clumps and the fling
    // comes out random (none at all, or far too much). There, the finger instead stays down through the
    // Mac's own momentum after the fingers lift, then rests still for a moment before lifting — Android
    // sees a finger that stopped, so nothing flings, yet it's a normal lift: swipe-to-dismiss,
    // pull-to-refresh and page swipes still complete. Touching the trackpad again stops it.

    private struct ScrollDrag {
        var start: CGPoint      // where the finger goes down (device pixels)
        var finger: CGPoint     // where it is now
        var pending: CGSize     // movement before the finger goes down
        var isDown = false
        var gliding = false     // fingers lifted; following the Mac's momentum (bursty links only)
        let size: CGSize        // device screen size
        let scale: CGFloat      // device pixels per point of trackpad movement (1:1 with the picture)
        var pointer = Scrcpy.pointerFinger // the virtual finger in use (two take turns on long scrolls)
        var downAt: CGPoint = .zero         // where that finger went down
        /// Moved far enough from where it went down that the phone surely sees a scroll, not a tap
        /// (see `liftFingers`). Once a scroll, the whole gesture stays one, hand-overs included.
        var isScroll = false
        /// Down only to stop the phone's fling (fingers touched the trackpad); never moves.
        var isStopper = false
        /// Recent positions of the current finger, for telling a quick flick from a slow nudge.
        var trail: [(time: TimeInterval, point: CGPoint)] = []

        mutating func noteTravel(at time: TimeInterval) {
            if hypot(finger.x - downAt.x, finger.y - downAt.y) >= MirrorVideoView.tapGuard { isScroll = true }
            trail.append((time, finger))
            if trail.count > 12 { trail.removeFirst(trail.count - 12) }
        }

        /// A short but quick flick, clearly past the point where the phone could take it for a tap
        /// (measured on a home screen: quick flicks from 48 px never open the icon under them).
        func isQuickFlick(liftedAt time: TimeInterval) -> Bool {
            guard let last = trail.last, time - last.time < 0.05, // still moving when the fingers lifted
                  hypot(finger.x - downAt.x, finger.y - downAt.y) >= MirrorVideoView.flickGuard,
                  let first = trail.first(where: { last.time - $0.time <= 0.06 }) else { return false }
            let dt = max(last.time - first.time, 0.008)
            return hypot(last.point.x - first.point.x, last.point.y - first.point.y) / dt >= 1000 // px/s
        }
    }
    /// Shortest quick flick that's let go as a fling (see `isQuickFlick`).
    private static let flickGuard: CGFloat = 56
    /// The phone decides tap-or-scroll for itself, and some screens (a home screen's app icons) only
    /// take a gesture as a scroll after it has moved well past Android's usual threshold. Lifting a
    /// finger that moved less than this would open whatever is under it, so it's cancelled instead.
    private static let tapGuard: CGFloat = 96

    private var scrollDrag: ScrollDrag?
    private var glideTimeout: DispatchWorkItem?
    /// When the phone was last left flinging, so touching the trackpad soon after can stop it.
    private var lastFlingAt: TimeInterval = 0
    private var stopperTimeout: DispatchWorkItem?
    /// A finger resting still before it lifts (see `settleAndLift`).
    private var settling: (point: CGPoint, size: CGSize, pointer: UInt64, timer: Timer)?

    private func trackpadScroll(_ event: NSEvent) {
        if event.momentumPhase != [] {
            // The Mac's momentum after the fingers lift: followed only when gliding (bursty links);
            // otherwise the phone's own fling is already doing this.
            guard scrollDrag?.gliding == true else { return }
            switch event.momentumPhase {
            case .began, .changed:
                glideTimeout?.cancel()
                moveScrollDrag(event)
            case .ended, .cancelled:
                settleAndLift()
            default:
                break
            }
            return
        }
        switch event.phase {
        case .began:
            finishStopper(at: event.timestamp)
            beginScrollDrag(event)
            moveScrollDrag(event)
        case .changed:
            finishStopper(at: event.timestamp)
            if scrollDrag == nil { beginScrollDrag(event) } // e.g. the gesture started outside the picture
            moveScrollDrag(event)
        case .ended:
            liftFingers(at: event.timestamp)
        case .cancelled:
            finishStopper(at: event.timestamp)
            endScrollDrag(fling: false)
        case .mayBegin:
            // Fingers back on the trackpad: stop a glide or fling where it is, as touching a phone does.
            if scrollDrag?.gliding == true {
                settleAndLift()
            } else if scrollDrag == nil, event.timestamp - lastFlingAt < 3 {
                touchToStop(event)
            }
        default:
            break
        }
    }

    /// The fingers touched the trackpad while the phone may still be flinging: a finger goes down under
    /// the pointer, which stops it, as on the phone. It's let go (with a cancel, so it can never tap) after
    /// 80 ms — before Android would show the spot as pressed — or as soon as the fingers scroll or lift.
    /// A scroll then starts afresh the usual way, so a slow start can't be taken for a long press.
    private func touchToStop(_ event: NSEvent) {
        beginScrollDrag(event)
        guard var drag = scrollDrag else { return }
        sendFinger(.down, drag.start, drag.size, pointer: drag.pointer, at: event.timestamp)
        drag.isDown = true
        drag.isStopper = true
        drag.downAt = drag.start
        drag.noteTravel(at: event.timestamp)
        scrollDrag = drag
        let timeout = DispatchWorkItem { [weak self] in self?.finishStopper(at: ProcessInfo.processInfo.systemUptime) }
        stopperTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: timeout)
    }

    /// Lets go of a fling-stopping finger, in order after its touch-down (which must reach the phone).
    private func finishStopper(at time: TimeInterval) {
        guard let drag = scrollDrag, drag.isStopper else { return }
        stopperTimeout?.cancel()
        stopperTimeout = nil
        scrollDrag = nil
        lastFlingAt = 0 // stopped: touching again shouldn't press anything until there's a new fling
        sendFinger(.cancel, drag.finger, drag.size, pointer: drag.pointer, at: max(time, drag.trail.last?.time ?? time))
    }

    /// The fingers left the trackpad.
    private func liftFingers(at time: TimeInterval) {
        guard var drag = scrollDrag, drag.isDown else { endScrollDrag(fling: false); return }
        if !drag.isScroll && !drag.isQuickFlick(liftedAt: time) {
            // Barely moved: let go without it counting as a tap (a paced cancel, after the moves).
            scrollDrag = nil
            sendFinger(.cancel, drag.finger, drag.size, pointer: drag.pointer, at: time)
            return
        }
        if session?.pacesTouches == true || !linkIsBursty {
            endScrollDrag(fling: true, at: time) // the phone's own fling takes over
            lastFlingAt = time
            return
        }
        // Follow the Mac's momentum instead; if none comes (the fingers stopped before lifting), finish.
        drag.gliding = true
        scrollDrag = drag
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.scrollDrag?.gliding == true else { return }
            self.settleAndLift()
        }
        glideTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: timeout)
    }

    private func beginScrollDrag(_ event: NSEvent) {
        endScrollDrag(fling: false)
        guard !touchActive, pinch == nil, let session, session.phase == .running,
              let p = devicePoint(event), p.inside else { return }
        let vs = session.videoSize
        let rect = AVMakeRect(aspectRatio: vs, insideRect: bounds)
        guard rect.width > 0 else { return }
        session.wakeForInput()
        // Not right at an edge: swipes from the edges are Back / Home / notification gestures.
        let start = CGPoint(x: min(max(CGFloat(p.x), vs.width * 0.08), vs.width * 0.92),
                            y: min(max(CGFloat(p.y), vs.height * 0.06), vs.height * 0.94))
        scrollDrag = ScrollDrag(start: start, finger: start, pending: .zero, size: vs, scale: vs.width / rect.width)
    }

    private func moveScrollDrag(_ event: NSEvent) {
        guard var drag = scrollDrag else { return }
        // Positive deltas move content down/right, as a finger dragging down/right does.
        let dx = event.scrollingDeltaX * drag.scale, dy = event.scrollingDeltaY * drag.scale
        guard dx != 0 || dy != 0 else { return }
        if !drag.isDown {
            // Touch down only once the fingers really move (more than Android's touch slop), so resting
            // fingers never tap or long-press, and the drag starts scrolling straight away.
            drag.pending.width += dx
            drag.pending.height += dy
            guard hypot(drag.pending.width, drag.pending.height) >= 24 else { scrollDrag = drag; return }
            drag.start = roomyStart(drag.start, towards: drag.pending, in: drag.size)
            sendFinger(.down, drag.start, drag.size, pointer: drag.pointer, at: event.timestamp)
            drag.isDown = true
            drag.downAt = drag.start
            drag.finger = clamped(CGPoint(x: drag.start.x + drag.pending.width, y: drag.start.y + drag.pending.height), drag.size)
            sendFinger(.move, drag.finger, drag.size, pointer: drag.pointer, at: event.timestamp)
            drag.noteTravel(at: event.timestamp)
            scrollDrag = drag
            return
        }
        let target = CGPoint(x: drag.finger.x + dx, y: drag.finger.y + dy)
        let inside = clamped(target, drag.size)
        if inside != target {
            // Reached the edge of the screen on a long scroll: grip again on the far side, so there's a
            // whole screen of travel before the next re-grip. Done as a hand-over, the way you'd swap
            // fingers on a phone: a second finger goes down there, then the first lifts. Scrolling carries
            // straight on from the new finger — no stop, and nothing that could count as a tap.
            sendFinger(.move, inside, drag.size, pointer: drag.pointer, at: event.timestamp)
            drag.finger = inside
            drag.noteTravel(at: event.timestamp)
            var regrip = drag.finger
            if target.y != inside.y { regrip.y = dy > 0 ? drag.size.height * 0.15 : drag.size.height * 0.85 }
            if target.x != inside.x { regrip.x = dx > 0 ? drag.size.width * 0.15 : drag.size.width * 0.85 }
            let next = drag.pointer == Scrcpy.pointerFinger ? Scrcpy.pointerVirtualFinger : Scrcpy.pointerFinger
            sendFinger(.down, regrip, drag.size, pointer: next, at: event.timestamp)
            sendFinger(.up, inside, drag.size, pointer: drag.pointer, at: event.timestamp)
            drag.pointer = next
            drag.finger = regrip
            drag.downAt = regrip
            drag.trail = [(event.timestamp, regrip)]
        } else {
            drag.finger = target
            sendFinger(.move, target, drag.size, pointer: drag.pointer, at: event.timestamp)
            drag.noteTravel(at: event.timestamp)
        }
        scrollDrag = drag
    }

    /// Lifts the virtual finger: with `fling`, a normal lift (the phone flings at the speed it saw);
    /// otherwise a cancel, which never flings or taps (used when something else interrupts).
    private func endScrollDrag(fling: Bool, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        glideTimeout?.cancel()
        glideTimeout = nil
        stopperTimeout?.cancel()
        stopperTimeout = nil
        cancelSettling()
        guard let drag = scrollDrag else { return }
        scrollDrag = nil
        guard drag.isDown else { return }
        if fling {
            sendFinger(.up, drag.finger, drag.size, pointer: drag.pointer, at: time)
        } else if session?.interruptTouches() != true { // the helper lifts it at once, skipping the queue
            sendFinger(.cancel, drag.finger, drag.size, pointer: drag.pointer)
        }
    }

    /// Ends a glide on a bursty link: the finger rests still for 250 ms (a move every 16 ms at the same
    /// spot), then lifts normally. Android only counts the last ~100 ms of movement towards a fling, and
    /// even a Wi‑Fi pause that bunches up ~100 ms of these can't bring any real movement into that
    /// window — so it sees a finger that stopped (no fling), while the lift still completes swipes.
    private func settleAndLift() {
        glideTimeout?.cancel()
        glideTimeout = nil
        guard let drag = scrollDrag else { return }
        scrollDrag = nil
        guard drag.isDown else { return }
        cancelSettling()
        var remaining = 16
        let timer = Timer(timeInterval: 0.016, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, let settling = self.settling, settling.timer === timer else { timer.invalidate(); return }
                remaining -= 1
                if remaining > 0 {
                    self.sendFinger(.move, settling.point, settling.size, pointer: settling.pointer)
                } else {
                    timer.invalidate()
                    self.settling = nil
                    self.sendFinger(.up, settling.point, settling.size, pointer: settling.pointer)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        settling = (drag.finger, drag.size, drag.pointer, timer)
        sendFinger(.move, drag.finger, drag.size, pointer: drag.pointer)
    }

    /// A new gesture, click or pinch arrived while a finger was resting: let it go at once (cancel).
    private func cancelSettling() {
        guard let settling else { return }
        settling.timer.invalidate()
        self.settling = nil
        if session?.interruptTouches() != true { sendFinger(.cancel, settling.point, settling.size, pointer: settling.pointer) }
    }

    /// Where the finger goes down: under the pointer, but nudged back (by up to 8% of the screen, staying
    /// within the middle 60%) when that leaves more room in the direction it's about to travel, so a long
    /// scroll goes further before it has to re-grip. Kept small so it stays on what's under the pointer.
    private func roomyStart(_ p: CGPoint, towards move: CGSize, in size: CGSize) -> CGPoint {
        func nudge(_ v: CGFloat, _ d: CGFloat, _ length: CGFloat) -> CGFloat {
            let lo = length * 0.2, hi = length * 0.8, step = length * 0.08
            if d > 0 { return v <= lo ? v : max(v - step, lo) } // heading to the far end: start further back
            return v >= hi ? v : min(v + step, hi)
        }
        var q = p
        if abs(move.height) >= abs(move.width) { q.y = nudge(p.y, move.height, size.height) }
        else { q.x = nudge(p.x, move.width, size.width) }
        return q
    }

    private func clamped(_ p: CGPoint, _ size: CGSize) -> CGPoint {
        CGPoint(x: min(max(p.x, 1), size.width - 2), y: min(max(p.y, 1), size.height - 2))
    }

    private func sendFinger(_ action: AndroidMotionAction, _ p: CGPoint, _ size: CGSize, pointer: UInt64,
                            at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        session?.sendTouch(action, pointer: pointer, x: Int32(p.x.rounded()), y: Int32(p.y.rounded()),
                           width: UInt16(size.width), height: UInt16(size.height), time: time, paced: true)
    }

    // MARK: - Desktop mouse (Samsung DeX / Desktop Mode)
    //
    // A desktop window drives a real mouse pointer on the phone's virtual screen: hover, left/right/middle
    // and back/forward buttons, dragging with any of them held, and scrolling — as a mouse on a computer
    // plugged into the phone would.

    private var isDesktop: Bool { session?.isDesktop == true }
    /// Mouse buttons held down on the desktop (AndroidButton bits).
    private var mouseButtons: UInt32 = 0
    private var hoverArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        hoverArea = nil
        guard isDesktop else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    /// Mac mouse button numbers 2, 3, 4 are the middle, back and forward buttons.
    private static func desktopButton(_ number: Int) -> UInt32? {
        switch number {
        case 2: return AndroidButton.tertiary
        case 3: return AndroidButton.back
        case 4: return AndroidButton.forward
        default: return nil
        }
    }

    private func mouseButton(_ event: NSEvent, _ button: UInt32, down: Bool) {
        guard let session, let p = devicePoint(event) else { return }
        if down {
            guard p.inside, mouseButtons & button == 0 else { return }
            if mouseButtons == 0 { session.wakeForInput() }
            mouseButtons |= button
            session.sendMouse(.down, x: p.x, y: p.y, width: p.w, height: p.h, actionButton: button, buttons: mouseButtons)
        } else {
            guard mouseButtons & button != 0 else { return } // pressed outside the picture: nothing to release
            mouseButtons &= ~button
            session.sendMouse(.up, x: p.x, y: p.y, width: p.w, height: p.h, actionButton: button, buttons: mouseButtons)
        }
    }

    // The pointer you see is the Mac's own cursor. Android draws a pointer only for a mouse plugged into the
    // phone, not for one driven from a computer like this, so the Mac's cursor stays visible over the desktop
    // (DeX shows hover effects under it all the same).

    /// Hover with no button held; a drag with any held (clamped to the picture's edge).
    private func mouseMove(_ event: NSEvent) {
        guard let session, let p = devicePoint(event), mouseButtons != 0 || p.inside else { return }
        session.sendMouse(mouseButtons == 0 ? .hoverMove : .move, x: p.x, y: p.y, width: p.w, height: p.h,
                          actionButton: 0, buttons: mouseButtons)
    }

    /// Lets go of every held mouse button (the window lost focus mid-drag, or closed).
    private func releaseMouseButtons() {
        guard mouseButtons != 0, let session, session.videoSize.width > 0 else { mouseButtons = 0; return }
        let w = UInt16(session.videoSize.width), h = UInt16(session.videoSize.height)
        for button in [AndroidButton.primary, AndroidButton.secondary, AndroidButton.tertiary,
                       AndroidButton.back, AndroidButton.forward] where mouseButtons & button != 0 {
            mouseButtons &= ~button
            session.sendMouse(.up, x: Int32(w / 2), y: Int32(h / 2), width: w, height: h,
                              actionButton: button, buttons: mouseButtons)
        }
    }

    /// The picture on screen right now (for a desktop window's screenshots).
    func currentFrameImage() -> CGImage? {
        guard let buffer = displayLayer.sampleBufferRenderer.displayedPixelBuffer() else { return nil }
        let image = CIImage(cvPixelBuffer: buffer)
        return CIContext().createCGImage(image, from: image.extent)
    }

    // MARK: - Keyboard

    private static let specialKeys: [UInt16: UInt32] = [
        36: AndroidKey.enter, 76: AndroidKey.enter, 48: AndroidKey.tab, 51: AndroidKey.del,
        117: AndroidKey.forwardDel, 53: AndroidKey.escape,
        123: AndroidKey.dpadLeft, 124: AndroidKey.dpadRight, 125: AndroidKey.dpadDown, 126: AndroidKey.dpadUp,
        115: AndroidKey.moveHome, 119: AndroidKey.moveEnd, 116: AndroidKey.pageUp, 121: AndroidKey.pageDown,
    ]

    private func meta(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var m: UInt32 = 0
        if flags.contains(.shift) { m |= AndroidMeta.shift }
        if flags.contains(.control) { m |= AndroidMeta.ctrl }
        if flags.contains(.option) { m |= AndroidMeta.alt }
        return m
    }

    override func keyDown(with event: NSEvent) {
        guard let session, session.phase == .running else { return }
        session.wakeForInput()
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) {
            // ⌘-shortcuts that aren't menu items map to their Ctrl equivalents on Android.
            if let ch = event.charactersIgnoringModifiers?.lowercased().first,
               let code = AndroidKey.forCharacter(ch), "azy".contains(ch) {
                session.press(code, meta: AndroidMeta.ctrl | (flags.contains(.shift) ? AndroidMeta.shift : 0))
            }
            return
        }
        if let code = Self.specialKeys[event.keyCode] {
            heldKeys[event.keyCode] = code
            session.send(.keycode(action: .down, keycode: code, repeatCount: event.isARepeat ? 1 : 0, meta: meta(flags)))
            return
        }
        if flags.contains(.control), let ch = event.charactersIgnoringModifiers?.first,
           let code = AndroidKey.forCharacter(ch) {
            session.press(code, meta: meta(flags))
            return
        }
        if let text = event.characters, !text.isEmpty,
           text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && $0.value < 0xF700 }) {
            session.typeText(text)
        }
    }

    override func keyUp(with event: NSEvent) {
        if let code = heldKeys.removeValue(forKey: event.keyCode) {
            session?.send(.keycode(action: .up, keycode: code, repeatCount: 0,
                                   meta: meta(event.modifierFlags.intersection(.deviceIndependentFlagsMask))))
        }
    }

    // Edit menu actions route through the responder chain.
    @objc func copy(_ sender: Any?) { session?.copyToMac(cut: false) }
    @objc func cut(_ sender: Any?) { session?.copyToMac(cut: true) }
    @objc func paste(_ sender: Any?) { session?.pasteFromMac() }
    override func selectAll(_ sender: Any?) { session?.press(AndroidKey.a, meta: AndroidMeta.ctrl) }
    @objc func undo(_ sender: Any?) { session?.press(AndroidKey.a + 25, meta: AndroidMeta.ctrl) }
    @objc func redo(_ sender: Any?) { session?.press(AndroidKey.a + 25, meta: AndroidMeta.ctrl | AndroidMeta.shift) }

    // MARK: - Drag & drop

    private func fileURLs(_ info: NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard session?.phase == .running, !fileURLs(sender).isEmpty else { return [] }
        session?.isDropTargeted = true
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        session?.isDropTargeted = false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        session?.isDropTargeted = false
        let urls = fileURLs(sender)
        guard let session, !urls.isEmpty else { return false }
        Task { await session.transfer(urls) }
        return true
    }
}
