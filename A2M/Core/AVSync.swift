import Foundation

/// Keeps sound and picture together.
///
/// The phone stamps every video frame and every audio packet with the moment it was captured, on one
/// clock. Each stream needs a different delay before it can be played smoothly here — video for the
/// link's jitter and the display, audio for the link's jitter and the Mac's audio output (much more for
/// Bluetooth headphones) — so playing each as soon as it can leaves them slightly apart. Instead both
/// play at one shared delay, at least as long as either needs: a sound is heard just when the frame
/// captured with it is shown.
///
/// The shared delay is kept steady. Each stream's own need wanders with the link's jitter, and the
/// picture re-timing itself to follow every wander shows as a hitch (worst while scrolling, when every
/// frame moves). So it only rises in clear steps, and comes down slowly once the need has stayed lower
/// for a while; in between, the sound absorbs small differences (AudioPlayer) without anything visible.
///
/// Delays are "Mac host time − capture time" in seconds (they include the two clocks' offset, which is
/// the same for both streams). Thread-safe.
final class AVSync: @unchecked Sendable {
    private let lock = NSLock()
    private var videoNeed: Double?
    private var audioNeed: Double?
    private var lastAudio: Double = 0
    /// The delay both streams play at.
    private var shared: Double?
    private var lowerSince: Double?
    private var lastLowered: Double = 0
    /// Whether the picture may wait for the sound. Only over Wi‑Fi with smooth playback on, where the
    /// picture is buffered anyway; on a cable (or with smoothing off) it's shown the moment it arrives —
    /// real time matters more there, and the sound then follows a few tens of ms behind (the direction
    /// nobody notices; scrcpy does the same).
    private var pictureWaits = false
    func setPictureWaits(_ waits: Bool) { lock.withLock { pictureWaits = waits } }

    /// Rises only when the need is this much above it (and then with this much to spare)…
    static let riseStep = 0.010
    static let riseHeadroom = 0.010
    /// …and comes down only after the need has stayed this much below it for a while, a little at a time.
    static let lowerGap = 0.020
    static let lowerAfter = 5.0
    static let lowerStep = 0.005
    static let lowerEvery = 1.0

    /// The picture's own delay, including the display's (frame time → visible).
    func setVideoNeed(_ need: Double, now: Double) {
        lock.withLock {
            videoNeed = need
            update(now)
        }
    }

    /// The sound's own delay, including the Mac's audio output; `now` is the host time.
    func setAudioNeed(_ need: Double, now: Double) {
        lock.withLock {
            audioNeed = need
            lastAudio = now
            update(now)
        }
    }

    func reset() {
        lock.withLock {
            videoNeed = nil
            audioNeed = nil
            lastAudio = 0
            shared = nil
            lowerSince = nil
            lastLowered = 0
        }
    }

    /// Audio counts while packets keep coming (it stops when audio is off or the stream ends).
    private func audioActive(_ now: Double) -> Bool { audioNeed != nil && now - lastAudio < 1.0 }

    /// Moves the shared delay towards what the streams need, steadily (see above). Under the lock.
    private func update(_ now: Double) {
        let target = [videoNeed, audioActive(now) ? audioNeed : nil].compactMap { $0 }.max()
        guard let target else { return }
        guard let current = shared else { shared = target + Self.riseHeadroom; return }
        if target > current + Self.riseStep {
            shared = target + Self.riseHeadroom // one clear step, with room so the next wobble fits
            lowerSince = nil
        } else if target < current - Self.lowerGap {
            if lowerSince == nil { lowerSince = now }
            if let since = lowerSince, now - since > Self.lowerAfter, now - lastLowered > Self.lowerEvery {
                shared = max(target + Self.riseHeadroom, current - Self.lowerStep)
                lastLowered = now
            }
        } else {
            lowerSince = nil
        }
    }

    /// The least delay the picture must use so it stays with the sound (nil without sound).
    func videoFloor(now: Double, displayLatency: Double) -> Double? {
        lock.withLock { pictureWaits && audioActive(now) ? shared.map { $0 - displayLatency } : nil }
    }

    /// The delay the sound plays at.
    func audioDelay(ownNeed: Double) -> Double {
        lock.withLock { max(ownNeed, shared ?? ownNeed) }
    }
}
