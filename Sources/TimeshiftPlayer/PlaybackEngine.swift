import Foundation
import CoreVideo
import DeckLinkBridge
import TimeshiftCore

/// Drives output: pulls decoded frames from the FrameReader and sends them to a DeckLink
/// output (or, with no output selected, to the preview only, timed by a timer).
/// The output always runs; "paused" means the current frame is repeated with silence.
final class PlaybackEngine: NSObject, DLPlayoutDelegate {
    let session: SessionInfo
    let preview: PreviewSink
    private let reader: FrameReader
    private let lock = NSLock()
    private var playing = false
    private var showNextFrame = true          // show one new frame while paused (after a seek/step)
    private var held: PlaybackFrame?
    private var displayed: Int = 0
    private var outputSlot = 0
    private var inFlight: [PlaybackFrame] = []
    private var blackFrame: CVPixelBuffer?
    private var playout: DLPlayout?
    private var timer: DispatchSourceTimer?
    private let targetBuffered: UInt32 = 5
    private(set) var lateFrames = 0
    private(set) var outputName = "Preview only"
    private(set) var outputError: String?

    // Captions
    private var captions: [Caption] = []
    private var captionStyle = CaptionStyle()
    private var styleVersion = 0
    private var burnIn = false
    private let compositor = V210CaptionCompositor()
    private var keyOutput: DLPlayout?
    private var keyCacheKey = ""
    private var keyCacheBuffer: CVPixelBuffer?
    private var keyTransparent: CVPixelBuffer?
    private(set) var keyOutputDescription = ""

    /// Called with each frame's audio as it is shown (for local monitoring).
    var onAudio: (([Int32]) -> Void)?

    init(session: SessionInfo, mirror: SegmentSource, preview: PreviewSink) {
        self.session = session
        self.preview = preview
        self.reader = FrameReader(mirror: mirror, frameDuration: session.frameDuration, timeScale: session.timeScale)
        super.init()
        blackFrame = PixelBufferFactory.blackV210(width: session.width, height: session.height)
    }

    // MARK: Transport (any thread)

    var isPlaying: Bool { lock.withLock { playing } }
    var displayedFrame: Int { lock.withLock { displayed } }
    var isWaitingForMedia: Bool { reader.isWaitingForMedia }
    var readerError: String? { reader.errorMessage }

    func start(at frame: Int) {
        lock.withLock {
            displayed = frame
            showNextFrame = true
        }
        reader.start(at: frame)
        startPreviewTimer()
    }

    func shutdown() {
        stopOutput()
        stopPreviewTimer()
        reader.stop()
    }

    func setPlaying(_ value: Bool) {
        lock.withLock { playing = value }
    }

    func seek(to frame: Int) {
        let target = max(0, frame)
        lock.withLock {
            showNextFrame = true
            displayed = target
        }
        reader.seek(to: target)
    }

    func step(by frames: Int) {
        let target = max(0, displayedFrame + frames)
        lock.withLock { playing = false }
        seek(to: target)
    }

    // MARK: Captions (any thread)

    func setCaptions(_ list: [Caption]) {
        lock.withLock { captions = list }
    }

    func setCaptionStyle(_ style: CaptionStyle) {
        lock.withLock {
            if style != captionStyle {
                captionStyle = style
                styleVersion += 1
            }
        }
    }

    func setBurnIn(_ value: Bool) {
        lock.withLock { burnIn = value }
    }

    private func activeCaption(at frame: Int) -> (caption: Caption, key: String, style: CaptionStyle)? {
        lock.withLock {
            guard let caption = CaptionTrack.active(in: captions, at: frame) else { return nil }
            return (caption, "\(caption.id)|\(caption.text)|\(styleVersion)", captionStyle)
        }
    }

    // MARK: Output selection

    /// Starts SDI program output, plus (optionally) caption key + fill on a second device.
    func startOutput(deviceID: String, keyDeviceID: String? = nil) throws {
        stopOutput()
        guard let output = DLPlayout(deviceIdentifier: deviceID) else {
            throw NSError(domain: "Player", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "That output device isn't available."])
        }
        try output.enable(withDisplayMode: session.displayMode, audioChannels: Timeshift.deckLinkAudioChannels)

        var key: DLPlayout?
        if let keyDeviceID {
            guard keyDeviceID != deviceID, let keyDevice = DLPlayout(deviceIdentifier: keyDeviceID) else {
                output.stop()
                throw NSError(domain: "Player", code: 2, userInfo: [NSLocalizedDescriptionKey:
                    "Choose a different device for the caption key + fill than for the program output."])
            }
            do {
                try keyDevice.enableExternalKey(withDisplayModes: VideoModes.keyCandidates(for: session.displayMode))
            } catch {
                output.stop()
                throw error
            }
            key = keyDevice
            keyTransparent = CaptionRenderer.keyFrame(nil, width: keyDevice.frameWidth, height: keyDevice.frameHeight)
            keyCacheKey = ""
            keyCacheBuffer = nil
            keyOutputDescription = "Caption key + fill on \(keyDevice.deviceName) at \(keyDevice.frameWidth)×\(keyDevice.frameHeight)"
        } else {
            keyOutputDescription = ""
        }

        output.delegate = self
        stopPreviewTimer()
        lock.withLock {
            inFlight.removeAll()
            outputSlot = 0
        }
        keyOutput = key
        for _ in 0..<targetBuffered { scheduleOne(on: output) }
        do {
            try key?.startPlayback()
            try output.startPlayback()
        } catch {
            key?.stop()
            output.stop()
            keyOutput = nil
            startPreviewTimer()
            throw error
        }
        playout = output
        outputName = output.deviceName
        outputError = nil
        lateFrames = 0
    }

    func stopOutput() {
        if let key = keyOutput {
            keyOutput = nil
            key.stop()
        }
        keyOutputDescription = ""
        guard let output = playout else { return }
        playout = nil
        output.delegate = nil
        output.stop()
        outputName = "Preview only"
        lock.withLock { inFlight.removeAll() }
        startPreviewTimer()
    }

    // MARK: DLPlayoutDelegate (DeckLink thread)

    func playoutFrameCompleted(_ playout: DLPlayout, late: Bool, dropped: Bool) {
        if late || dropped { lateFrames += 1 }
        let shown: PlaybackFrame? = lock.withLock { inFlight.isEmpty ? nil : inFlight.removeFirst() }
        if let shown {
            lock.withLock { displayed = shown.index }
            preview.submit(shown.pixelBuffer)
            onAudio?(shown.audio)
        }
        var guardCount = 0
        while playout.bufferedFrameCount < targetBuffered && guardCount < Int(targetBuffered) {
            scheduleOne(on: playout)
            guardCount += 1
        }
    }

    private func scheduleOne(on output: DLPlayout) {
        guard let frame = nextOutputFrame() else { return }
        let caption = activeCaption(at: frame.index)
        var video = frame.pixelBuffer
        if lock.withLock({ burnIn }), let caption,
           let burned = compositor.composite(frame.pixelBuffer, caption: caption.caption.text,
                                             key: caption.key, style: caption.style) {
            video = burned
        }
        let ok = frame.audio.withUnsafeBufferPointer { audio in
            output.scheduleFrame(video, audio: audio.baseAddress,
                                 audioSampleFrames: frame.audio.count / Timeshift.deckLinkAudioChannels)
        }
        // The preview shows the clean frame; the Player draws captions over it on screen.
        if ok { lock.withLock { inFlight.append(frame) } }

        if let keyOutput, let keyFrame = keyBuffer(for: caption, output: keyOutput) {
            _ = keyOutput.scheduleFrame(keyFrame, audio: nil, audioSampleFrames: 0)
        }
    }

    /// Full-frame BGRA fill + key for the caption (or transparent), cached until the caption changes.
    private func keyBuffer(for caption: (caption: Caption, key: String, style: CaptionStyle)?, output: DLPlayout) -> CVPixelBuffer? {
        guard let caption else { return keyTransparent }
        if caption.key == keyCacheKey, let keyCacheBuffer { return keyCacheBuffer }
        let graphic = CaptionRenderer.render(caption.caption.text, frameWidth: output.frameWidth,
                                             frameHeight: output.frameHeight, style: caption.style)
        keyCacheBuffer = CaptionRenderer.keyFrame(graphic, width: output.frameWidth, height: output.frameHeight)
        keyCacheKey = caption.key
        return keyCacheBuffer ?? keyTransparent
    }

    // MARK: Frame selection

    /// The frame for the next output slot: a new decoded frame when playing (or when a seek/step
    /// needs to show one), otherwise the held frame again with silence.
    private func nextOutputFrame() -> PlaybackFrame? {
        lock.lock()
        let wantNew = playing || showNextFrame
        let slot = outputSlot
        outputSlot += 1
        lock.unlock()

        if wantNew, let frame = reader.pop() {
            lock.withLock {
                held = frame
                showNextFrame = false
            }
            return frame
        }

        let silenceCount = Timeshift.audioSampleOffset(forFrame: slot + 1, frameDuration: session.frameDuration,
                                                       timeScale: session.timeScale)
            - Timeshift.audioSampleOffset(forFrame: slot, frameDuration: session.frameDuration,
                                          timeScale: session.timeScale)
        let silence = [Int32](repeating: 0, count: silenceCount * Timeshift.deckLinkAudioChannels)
        let heldFrame = lock.withLock { held }
        if let heldFrame {
            return PlaybackFrame(index: heldFrame.index, pixelBuffer: heldFrame.pixelBuffer, audio: silence)
        }
        guard let blackFrame else { return nil }
        return PlaybackFrame(index: displayedFrame, pixelBuffer: blackFrame, audio: silence)
    }

    // MARK: Preview-only clock

    private func startPreviewTimer() {
        guard timer == nil, playout == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "timeshift.preview.clock", qos: .userInteractive))
        let interval = Double(session.frameDuration) / Double(session.timeScale)
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            guard let self, let frame = self.nextOutputFrame() else { return }
            self.lock.withLock { self.displayed = frame.index }
            self.preview.submit(frame.pixelBuffer)
            self.onAudio?(frame.audio)
        }
        timer.resume()
        self.timer = timer
    }

    private func stopPreviewTimer() {
        timer?.cancel()
        timer = nil
    }
}

/// DeckLink display-mode codes used to pick a key + fill format.
enum VideoModes {
    private static func code(_ text: String) -> UInt32 {
        text.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func text(_ code: UInt32) -> String {
        String(bytes: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }, encoding: .ascii) ?? ""
    }

    /// The 1080 mode at the same frame rate as a 4K mode: Ultra HD → 1080p, DCI 4K → DCI 2K.
    /// nil if `mode` isn't a 4K mode.
    static func hdMode(for mode: UInt32) -> UInt32? {
        let name = text(mode)
        guard name.count == 4 else { return nil }
        let rate = String(name.suffix(2))
        if name.hasPrefix("4k") {
            switch rate {
            case "23": return code("23ps")
            case "24": return code("24ps")
            default: return code("Hp" + rate)
            }
        }
        if name.hasPrefix("4d") { return code("2d" + rate) }
        return nil
    }

    /// The recording's own mode first, then the 1080p mode at the same frame rate
    /// (the ATEM Constellation's inputs convert HD up to Ultra HD).
    static func keyCandidates(for mode: UInt32) -> [NSNumber] {
        var candidates = [NSNumber(value: mode)]
        if let hd = hdMode(for: mode) { candidates.append(NSNumber(value: hd)) }
        return candidates
    }
}

extension SessionInfo {
    /// How to output this recording's 1080 copy: same frame rate, 1080 lines, the matching 1080 mode
    /// (3840×2160 → 1920×1080, 4096×2160 → 2048×1080). nil if there's no such mode.
    func as1080Output() -> SessionInfo? {
        guard height > 1080, let mode = VideoModes.hdMode(for: displayMode) else { return nil }
        var copy = self
        copy.width = (width * 1080 / height) & ~1
        copy.height = 1080
        copy.displayMode = mode
        return copy
    }
}
