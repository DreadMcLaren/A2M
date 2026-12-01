import Foundation

/// Smooths out network jitter. Over Wi‑Fi, frames arrive in clumps even though the phone produced them
/// evenly, and showing each one the instant it lands makes motion stutter. The pacer works out how
/// unevenly frames are arriving and picks the smallest delay that lets them be shown at the phone's own
/// spacing (from their timestamps), so motion is as smooth as on the phone with as little added lag as
/// possible. On a clean connection the delay shrinks to (almost) nothing.
///
/// All times are in seconds. Not thread-safe: use from the video thread only.
struct FramePacer {
    /// What to do with one frame.
    struct Decision: Equatable {
        /// The playback delay changed: re-anchor the clock to `hostTime - delay` (frame time).
        var newDelay: Double?
        /// The frame is already late for its slot: show it right away rather than risk it being skipped.
        var showNow: Bool
    }

    /// The most delay that may be added (0.15 on Wi‑Fi, 0.02 on USB, 0 to turn smoothing off);
    /// only as much as the link actually needs is used.
    var maxBuffer: Double

    private var transits: [Double] = []     // arrival − timestamp for recent frames (includes clock offset)
    private var next = 0                    // ring-buffer write position
    private let window = 360                // ≈ 3 s at 120 fps, 6 s at 60: steady, not twitchy
    private(set) var delay: Double?         // current playback delay (offset + buffer), once anchored
    /// How unevenly frames have been arriving lately (99th percentile, seconds), whether or not smoothing
    /// is on. A link that holds traffic back in bursts (e.g. a Mac whose Wi‑Fi pauses) shows up here.
    private(set) var jitter: Double = 0
    /// The delay the picture itself needs (link latency + jitter buffer), before any wait for the sound.
    private(set) var ownTarget: Double?
    private var framesSinceAnchor = 0

    init(maxBuffer: Double) {
        self.maxBuffer = max(0, maxBuffer)
    }

    mutating func reset() {
        transits.removeAll(keepingCapacity: true)
        next = 0
        delay = nil
        jitter = 0
        ownTarget = nil
        framesSinceAnchor = 0
    }

    /// Call for every frame, in arrival order. `floor`: the least delay to use, so the picture waits
    /// for the sound (see AVSync); nil without sound.
    mutating func frame(arrival: Double, timestamp: Double, floor: Double? = nil) -> Decision {
        let transit = arrival - timestamp
        // A new encoder session (rotation, screen switch, restart) can restart the timestamps: start over.
        if let delay, abs(transit - delay) > 1.0 { reset() }

        if transits.count < window { transits.append(transit) } else { transits[next] = transit }
        next = (next + 1) % window
        framesSinceAnchor += 1

        // The fastest recent frame shows the true link latency; how much later the others come is jitter.
        let base = transits.min() ?? transit
        let buffer: Double
        if transits.count < 8 {
            jitter = 0
            buffer = 0 // not enough to judge yet: show frames as they come
        } else {
            let sorted = transits.map { $0 - base }.sorted()
            // Cover 99% of frames. Ordinary Wi‑Fi jitter is small, so this stays small too; but some
            // Macs' Wi‑Fi briefly leaves the network about twice a second (AirDrop/Handoff scanning),
            // holding back ~100 ms of frames each time, and anything less leaves those as hitches.
            // The cap bounds the added delay when the network is simply bad.
            jitter = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.99))]
            buffer = maxBuffer <= 0 ? 0 : min(maxBuffer, jitter + 0.002)
        }
        ownTarget = base + buffer
        let target = max(base + buffer, floor ?? -.infinity)

        var newDelay: Double?
        if let current = delay {
            // Re-anchor only on a real change; each re-anchor is a tiny jump in playback.
            // Raising is done at once (otherwise frames come late = hitches), but not on one slow frame.
            // Lowering is done gently, 4 ms at a time a few times a second, so it's never visible.
            if target > current + 0.004 && framesSinceAnchor >= 10 {
                newDelay = target
            } else if target < current - 0.004 && framesSinceAnchor >= 30 {
                newDelay = max(target, current - 0.004)
            }
        } else {
            newDelay = target
        }
        if let newDelay {
            delay = newDelay
            framesSinceAnchor = 0
        }
        let showNow = transit > (delay ?? target) + 0.001
        return Decision(newDelay: newDelay, showNow: showNow)
    }
}
