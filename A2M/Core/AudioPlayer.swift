import AVFoundation
import CoreMedia

/// Plays scrcpy "raw" audio (s16le, 48 kHz, stereo) in step with the picture.
///
/// Every packet carries the moment the phone captured it. Rather than playing packets whenever the queue
/// reaches them (which leaves the sound a varying amount ahead of or behind the picture), each is played
/// at capture time + the delay shared with the video (see AVSync): the sound of a moment is heard just
/// when its frame is shown. The delay covers the link's measured jitter, so packets that arrive in clumps
/// still play evenly, and the Mac's own audio output delay (large for Bluetooth headphones).
///
/// Packets are played back to back; only when the sound drifts more than `tolerance` from where it should
/// be (the link stalled, the delay changed) is it brought back into step, by a little silence or by
/// skipping a few milliseconds.
final class AudioPlayer {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
    private static let rate = 48_000.0
    private let sync: AVSync
    private let lock = NSLock()
    private var stopped = false
    private var configObserver: NSObjectProtocol?

    /// Frames placed on the player's timeline since it started playing (silence included).
    private var scheduledFrames: AVAudioFramePosition = 0
    /// Arrival − capture time of recent packets (about 8 s' worth): the link's latency and jitter.
    private var transits: [Double] = []
    private var nextTransit = 0
    private let window = 400
    /// The Mac's audio output delay (the device's own, e.g. Bluetooth), measured when output starts.
    private var outputLatency: Double = 0

    /// A packet must be scheduled at least this far ahead of what's playing (the engine renders in slices).
    private let scheduleAhead = 0.012
    /// Cushion above the link's measured jitter.
    private let margin = 0.020
    /// Further than this from where it should be, the sound is brought back into step. Below it, nobody
    /// can tell — and leaving it alone avoids needless corrections.
    private let tolerance = 0.020
    /// A smaller offset that persists this long (e.g. left over once the link's timing is known) is put
    /// right too, once: steady sync converges to the frame rather than sitting a few ms off.
    private let settle = 0.006
    private let settleAfter = 2.0
    private var offSince: Double?

    var muted = false {
        didSet { node.volume = muted ? 0 : 1 }
    }

    init(sync: AVSync) {
        self.sync = sync
    }

    func start() throws {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.prepare()
        try engine.start()
        outputLatency = engine.outputNode.presentationLatency
        node.play()
        // Output device changes (headphones, AirPods) stop the engine; bring it back.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            self?.restartAfterConfigChange()
        }
    }

    private func restartAfterConfigChange() {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return }
        node.stop()
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try? engine.start()
        outputLatency = engine.outputNode.presentationLatency // the new device's own delay
        scheduledFrames = 0 // the player's timeline starts over
        offSince = nil
        node.play()
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        node.stop()
        engine.stop()
    }

    /// One packet, captured at `pts` (microseconds, the phone's clock — the same one video frames use).
    /// Audio thread only.
    func enqueue(_ data: Data, pts: UInt64) {
        let frames = data.count / 4
        guard frames > 0 else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        let capture = Double(pts) / 1_000_000

        lock.lock()
        guard !stopped, engine.isRunning else { lock.unlock(); return }
        // How late packets arrive, and how unevenly: the fastest recent one is the link's latency.
        let transit = now - capture
        if let base = transits.min(), abs(transit - base) > 1.0 { // a new stream restarted the timestamps
            transits.removeAll(keepingCapacity: true)
            nextTransit = 0
        }
        if transits.count < window { transits.append(transit) } else { transits[nextTransit] = transit }
        nextTransit = (nextTransit + 1) % window
        let base = transits.min() ?? transit
        let jitter: Double
        if transits.count < 20 {
            jitter = 0.04 // too little to judge yet: a safe cushion
        } else {
            let sorted = transits.map { $0 - base }.sorted()
            // Capped like the picture's cushion: past this the link is simply bad, and waiting longer
            // would only delay everything (late packets are skipped instead).
            jitter = min(0.150, sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.99))])
        }
        let ownNeed = base + jitter + margin + scheduleAhead + outputLatency
        let latency = outputLatency
        lock.unlock()

        sync.setAudioNeed(ownNeed, now: now)
        // When this packet's first sound should be heard: the shared delay after it was captured.
        let due = capture + sync.audioDelay(ownNeed: ownNeed)

        lock.lock()
        defer { lock.unlock() }
        guard !stopped, engine.isRunning else { return }
        // Where the player is now: the last slice it rendered, on its own timeline and the Mac's clock.
        var renderHost = now
        var renderSample: AVAudioFramePosition = 0
        if let render = node.lastRenderTime, render.isHostTimeValid, render.isSampleTimeValid,
           let player = node.playerTime(forNodeTime: render), player.isSampleTimeValid {
            renderHost = AVAudioTime.seconds(forHostTime: render.hostTime)
            renderSample = player.sampleTime
        }
        // Played back to back after what's already scheduled — or, if the player has played all of that
        // (it ran dry: the link stalled), as soon as it can.
        let starved = scheduledFrames <= renderSample
        let cursor = starved ? renderSample + AVAudioFramePosition(scheduleAhead * Self.rate) : scheduledFrames
        let heard = renderHost + Double(cursor - renderSample) / Self.rate + latency
        let error = heard - due // > 0: it would be heard late
        var pad = 0, skip = 0
        if abs(error) > settle { offSince = offSince ?? now } else { offSince = nil }
        let lingering = offSince.map { now - $0 > settleAfter } ?? false
        if starved || abs(error) > tolerance || lingering {
            offSince = nil
            if error < 0 { pad = min(Int((-error * Self.rate).rounded()), Int(Self.rate)) } // early: wait (≤ 1 s)
            else { skip = Int((error * Self.rate).rounded()) }                             // late: catch up
        }
        stats.packets += 1
        stats.lastError = error
        log.packet(now: now, pad: pad > 0, skip: skip > 0 && skip < frames, dropped: skip >= frames,
                   delay: due - capture, own: ownNeed)
        guard skip < frames else { stats.dropped += 1; return } // all of it is past due: the next one starts in step
        if pad > 0 { stats.pads += 1 }
        if skip > 0 { stats.skips += 1 }
        // Where it will now be heard, relative to its due time.
        // (Silence pushes it later; skipping makes it start further into the sound, so it's due later.)
        stats.lastOffset = error + Double(pad) / Self.rate - Double(skip) / Self.rate

        if pad > 0, let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pad)),
           let channels = silence.floatChannelData {
            silence.frameLength = AVAudioFrameCount(pad)
            for channel in 0..<Int(format.channelCount) { channels[channel].update(repeating: 0, count: pad) } // not zeroed on its own
            node.scheduleBuffer(silence)
        } else {
            pad = 0
        }
        let count = frames - skip
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let channels = buffer.floatChannelData else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        let left = channels[0], right = channels[1]
        data.withUnsafeBytes { raw in
            for i in 0..<count {
                let offset = (skip + i) * 4
                left[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: Int16.self))) / 32768
                right[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: offset + 2, as: Int16.self))) / 32768
            }
        }
        if starved || pad > 0 || skip > 0 {
            // The sound resumes mid-wave after a correction or a gap: fade it in over 2 ms so it doesn't click.
            let ramp = min(count, 96)
            for i in 0..<ramp {
                let gain = Float(i + 1) / Float(ramp + 1)
                left[i] *= gain
                right[i] *= gain
            }
        }
        node.scheduleBuffer(buffer)
        scheduledFrames = cursor + AVAudioFramePosition(pad + count)
    }

    /// How playback is keeping in step (for diagnostics).
    struct Stats {
        var packets = 0, pads = 0, skips = 0, dropped = 0
        /// Last packet: when it will be heard minus when it should be (seconds; + is late).
        var lastOffset = 0.0
        /// Last packet: how far off it was before any correction.
        var lastError = 0.0
    }
    private var stats = Stats()
    private var log = PlaybackLog.Audio()
    var currentStats: Stats { lock.withLock { stats } }
}
