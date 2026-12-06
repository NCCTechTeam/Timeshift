import Foundation
import AVFoundation

/// Plays the program audio on the Mac's current sound output for monitoring.
/// Only affects what you hear locally; the SDI output always carries all 8 channels.
public final class AudioMonitor {
    private let engine = AVAudioEngine()
    private var source: AVAudioSourceNode?
    private let lock = NSLock()
    private let channels = Timeshift.deckLinkAudioChannels
    private let capacity = 48_000                 // one second of stereo frames
    private var ring: [Float]
    private var readIndex = 0
    private var writeIndex = 0
    private var available = 0
    private var muted: [Bool]
    private var mono = false
    private var enabled = true
    private var peaks: [Float]
    private var configurationObserver: NSObjectProtocol?

    public init() {
        ring = [Float](repeating: 0, count: capacity * 2)
        muted = [Bool](repeating: false, count: channels)
        peaks = [Float](repeating: 0, count: channels)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else { return }
        let node = AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, bufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            guard buffers.count >= 2,
                  let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            guard let self else {
                for i in 0..<Int(frameCount) { left[i] = 0; right[i] = 0 }
                return noErr
            }
            self.lock.lock()
            for i in 0..<Int(frameCount) {
                if self.available > 0 {
                    left[i] = self.ring[self.readIndex * 2]
                    right[i] = self.ring[self.readIndex * 2 + 1]
                    self.readIndex = (self.readIndex + 1) % self.capacity
                    self.available -= 1
                } else {
                    left[i] = 0
                    right[i] = 0
                }
            }
            self.lock.unlock()
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        source = node
        // Follow the Mac's sound output if it changes (headphones plugged in, etc.).
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            self?.start()
        }
        start()
    }

    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        engine.stop()
    }

    public func start() {
        guard !engine.isRunning else { return }
        try? engine.start()
    }

    public var volume: Float {
        get { engine.mainMixerNode.outputVolume }
        set { engine.mainMixerNode.outputVolume = max(0, min(1, newValue)) }
    }

    public func setMuted(_ values: [Bool]) {
        lock.withLock { for i in 0..<min(values.count, channels) { muted[i] = values[i] } }
    }

    /// Mono sends every unmuted channel to both ears; otherwise odd channels go left, even right.
    public func setMono(_ value: Bool) { lock.withLock { mono = value } }

    public func setEnabled(_ value: Bool) {
        lock.withLock {
            enabled = value
            if !value { available = 0; readIndex = writeIndex }
        }
    }

    /// Adds one frame's audio (interleaved Int32, 8 channels). Called as each frame is shown.
    public func push(_ audio: [Int32]) {
        let frames = audio.count / channels
        guard frames > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        for i in 0..<frames {
            var left: Float = 0
            var right: Float = 0
            for c in 0..<channels {
                let value = Float(audio[i * channels + c]) / 2_147_483_648
                let magnitude = abs(value)
                if magnitude > peaks[c] { peaks[c] = magnitude }
                guard enabled, !muted[c] else { continue }
                if mono {
                    left += value
                    right += value
                } else if c % 2 == 0 {
                    left += value
                } else {
                    right += value
                }
            }
            guard enabled else { continue }
            ring[writeIndex * 2] = max(-1, min(1, left))
            ring[writeIndex * 2 + 1] = max(-1, min(1, right))
            writeIndex = (writeIndex + 1) % capacity
            if available < capacity {
                available += 1
            } else {
                readIndex = (readIndex + 1) % capacity
            }
        }
        // Keep the monitor close to the picture: never more than ~150 ms queued.
        let maxQueued = 7_200
        if available > maxQueued {
            let drop = available - maxQueued
            readIndex = (readIndex + drop) % capacity
            available = maxQueued
        }
    }

    /// Peak level per channel in dBFS since the last call.
    public func takeLevels() -> [Float] {
        lock.withLock {
            let levels = peaks.map { $0 <= 0 ? -90 : max(-90, 20 * log10($0)) }
            peaks = [Float](repeating: 0, count: channels)
            return levels
        }
    }
}
