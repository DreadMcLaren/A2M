import AVFoundation

/// Plays scrcpy "raw" audio (s16le, 48 kHz, stereo) with a small jitter buffer and bounded latency.
final class AudioPlayer {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
    private let lock = NSLock()
    private var queuedFrames = 0
    private var stopped = false
    private var playing = false
    private var configObserver: NSObjectProtocol?
    /// play()/pause() are never called from the render callback directly; they run here, in order.
    private let transport = DispatchQueue(label: "a2m.audio.transport")

    /// Buffer this much before starting (and after an underrun) to absorb network jitter. It adapts:
    /// each underrun (audio ran dry: the network held packets back) adds a little, up to 200 ms, so a
    /// link with regular pauses — e.g. a Mac whose Wi‑Fi briefly leaves the network twice a second —
    /// settles at a size that rides through them. After a quiet spell it eases back down.
    private static let ms = 48_000 / 1000
    private let minPrebuffer = 40 * AudioPlayer.ms
    private let maxPrebuffer = 200 * AudioPlayer.ms
    private var prebufferFrames = 40 * AudioPlayer.ms
    /// Drop audio rather than let latency build up past this.
    private var maxQueuedFrames: Int { prebufferFrames + 120 * AudioPlayer.ms }
    private var lastUnderrun = Date.distantPast
    private var lastEase = Date()

    var muted = false {
        didSet { node.volume = muted ? 0 : 1 }
    }

    func start() throws {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.prepare()
        try engine.start()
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
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try? engine.start()
        queuedFrames = 0
        playing = false
    }

    private var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        transport.sync {
            node.stop()
            engine.stop()
        }
    }

    func enqueue(_ data: Data) {
        let frames = data.count / 4
        guard frames > 0 else { return }

        lock.lock()
        // Twenty seconds without running dry: the network is calmer, so ease the buffer back down.
        let now = Date()
        if prebufferFrames > minPrebuffer, now.timeIntervalSince(lastUnderrun) > 20, now.timeIntervalSince(lastEase) > 20 {
            prebufferFrames = max(minPrebuffer, prebufferFrames - 10 * Self.ms)
            lastEase = now
        }
        if stopped || queuedFrames > maxQueuedFrames {
            lock.unlock()
            return
        }
        lock.unlock()

        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let channels = buffer.floatChannelData else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        let left = channels[0], right = channels[1]
        data.withUnsafeBytes { raw in
            for i in 0..<frames {
                let l = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4, as: Int16.self))
                let r = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4 + 2, as: Int16.self))
                left[i] = Float(l) / 32768
                right[i] = Float(r) / 32768
            }
        }

        lock.lock()
        guard !stopped, engine.isRunning else { lock.unlock(); return }
        queuedFrames += frames
        node.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.queuedFrames -= frames
            if self.queuedFrames <= 0 {
                // Underrun: pause so the next packets refill the jitter buffer instead of playing choppily,
                // and keep a little more in hand from now on.
                self.queuedFrames = 0
                if self.playing {
                    self.prebufferFrames = min(self.maxPrebuffer, self.prebufferFrames + 30 * Self.ms)
                    self.lastUnderrun = Date()
                    self.lastEase = Date()
                }
                self.playing = false
                if !self.stopped { self.transport.async { self.node.pause() } }
            }
            self.lock.unlock()
        }
        if !playing && queuedFrames >= prebufferFrames {
            playing = true
            transport.async { [weak self] in
                guard let self, !self.isStopped else { return }
                self.node.play()
            }
        }
        lock.unlock()
    }
}
