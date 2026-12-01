import os

/// Timing diagnostics for smooth playback, in the Mac's system log (numbers only — nothing about what's
/// on screen). A short summary every couple of seconds while video plays: enough to tell what made a
/// scroll hitch (frames arriving late, the picture re-timing itself, the sound being corrected).
/// Read with: log show --last 5m --predicate 'subsystem == "com.a2m.mirror" AND category == "playback"'
enum PlaybackLog {
    static let logger = Logger(subsystem: "com.a2m.mirror", category: "playback")
    static let interval = 2.0

    /// Video thread only.
    struct Video {
        var since = 0.0
        var frames = 0, late = 0, retimes = 0
        var lastArrival = 0.0, biggestGap = 0.0
        var delay = 0.0, own = 0.0, floor = -1.0, jitter = 0.0

        mutating func frame(arrival: Double, late isLate: Bool, retimed: Bool, delay: Double?, own: Double?,
                            floor: Double?, jitter: Double) {
            if since == 0 { since = arrival }
            frames += 1
            if isLate { late += 1 }
            if retimed { retimes += 1 }
            if lastArrival > 0 { biggestGap = max(biggestGap, arrival - lastArrival) }
            lastArrival = arrival
            if let delay { self.delay = delay }
            if let own { self.own = own }
            self.floor = floor ?? -1
            self.jitter = jitter
            guard arrival - since >= PlaybackLog.interval else { return }
            let frames = self.frames, late = self.late, retimes = self.retimes
            let overOwn = Int((self.delay - self.own) * 1000) // how much the sound holds the picture back
            // Holding the picture back for the sound: its floor is above the picture's own need.
            let waiting = self.floor > self.own + 0.001 ? "yes" : "no"
            let jitterMs = Int(self.jitter * 1000), gapMs = Int(self.biggestGap * 1000)
            PlaybackLog.logger.notice("""
                video: \(frames) frames, \(late) late, \(retimes) retimes, delay +\(overOwn) ms over its own, \
                waiting for sound: \(waiting, privacy: .public), jitter \(jitterMs) ms, biggest gap \(gapMs) ms
                """)
            self = Video(since: arrival, lastArrival: arrival)
        }
    }

    /// Audio thread only.
    struct Audio {
        var since = 0.0
        var packets = 0, pads = 0, skips = 0, dropped = 0

        mutating func packet(now: Double, pad: Bool, skip: Bool, dropped isDropped: Bool, delay: Double, own: Double) {
            if since == 0 { since = now }
            packets += 1
            if pad { pads += 1 }
            if skip { skips += 1 }
            if isDropped { dropped += 1 }
            guard now - since >= PlaybackLog.interval else { return }
            let packets = self.packets, pads = self.pads, skips = self.skips, dropped = self.dropped
            let overOwn = Int((delay - own) * 1000)
            PlaybackLog.logger.notice("""
                audio: \(packets) packets, corrections: \(pads) waits, \(skips) skips, \(dropped) dropped; \
                shared delay +\(overOwn) ms over its own
                """)
            self = Audio(since: now)
        }
    }
}
