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

    init(session: SessionInfo, mirror: SegmentMirror, preview: PreviewSink) {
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

    // MARK: Output selection

    func startOutput(deviceID: String) throws {
        stopOutput()
        guard let output = DLPlayout(deviceIdentifier: deviceID) else {
            throw NSError(domain: "Player", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "That output device isn't available."])
        }
        try output.enable(withDisplayMode: session.displayMode, audioChannels: Timeshift.deckLinkAudioChannels)
        output.delegate = self
        stopPreviewTimer()
        lock.withLock {
            inFlight.removeAll()
            outputSlot = 0
        }
        for _ in 0..<targetBuffered { scheduleOne(on: output) }
        do {
            try output.startPlayback()
        } catch {
            output.stop()
            startPreviewTimer()
            throw error
        }
        playout = output
        outputName = output.deviceName
        outputError = nil
        lateFrames = 0
    }

    func stopOutput() {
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
        }
        var guardCount = 0
        while playout.bufferedFrameCount < targetBuffered && guardCount < Int(targetBuffered) {
            scheduleOne(on: playout)
            guardCount += 1
        }
    }

    private func scheduleOne(on output: DLPlayout) {
        guard let frame = nextOutputFrame() else { return }
        let ok = frame.audio.withUnsafeBufferPointer { audio in
            output.scheduleFrame(frame.pixelBuffer, audio: audio.baseAddress,
                                 audioSampleFrames: frame.audio.count / Timeshift.deckLinkAudioChannels)
        }
        if ok { lock.withLock { inFlight.append(frame) } }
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
        }
        timer.resume()
        self.timer = timer
    }

    private func stopPreviewTimer() {
        timer?.cancel()
        timer = nil
    }
}
