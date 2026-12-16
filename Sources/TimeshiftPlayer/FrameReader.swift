import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import TimeshiftCore

/// A decoded frame ready for output: 10-bit 4:2:2 picture plus its audio
/// (interleaved Int32, Timeshift.deckLinkAudioChannels wide).
struct PlaybackFrame {
    let index: Int
    let pixelBuffer: CVPixelBuffer
    let audio: [Int32]
}

/// Decodes one segment file from a given frame onward.
final class SegmentReader {
    let segment: SegmentInfo
    private let frameDuration: Int64
    private let timeScale: Int64
    private let startLocalFrame: Int
    private let videoReader: AVAssetReader
    private let videoOutput: AVAssetReaderTrackOutput
    private let audioReader: AVAssetReader?
    private let audioOutput: AVAssetReaderTrackOutput?
    private var sourceChannels = Timeshift.storedAudioChannels
    private var audioFIFO: [Int32] = []        // interleaved, sourceChannels wide
    private var audioFIFOStart = 0             // sample index (from segment start) of audioFIFO[0]
    private var audioFinished = false
    /// Last sample written for each output channel, to cover a short gap at the end of a segment.
    private var lastSamples: [Int32]?

    init?(url: URL, segment: SegmentInfo, startLocalFrame: Int, frameDuration: Int64, timeScale: Int64) {
        self.segment = segment
        self.frameDuration = frameDuration
        self.timeScale = timeScale
        self.startLocalFrame = max(0, startLocalFrame)

        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let videoTrack = asset.tracks(withMediaType: .video).first,
              let videoReader = try? AVAssetReader(asset: asset) else { return nil }
        let videoSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_422YpCbCr10,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: videoSettings)
        videoOutput.alwaysCopiesSampleData = false
        guard videoReader.canAdd(videoOutput) else { return nil }
        videoReader.add(videoOutput)
        if self.startLocalFrame > 0 {
            videoReader.timeRange = CMTimeRange(start: CMTime(value: Int64(self.startLocalFrame) * frameDuration,
                                                              timescale: CMTimeScale(timeScale)),
                                                duration: .positiveInfinity)
        }
        guard videoReader.startReading() else { return nil }
        self.videoReader = videoReader
        self.videoOutput = videoOutput

        // Audio is read from the start of the segment by its own reader so sample positions are exact.
        if let audioTrack = asset.tracks(withMediaType: .audio).first,
           let audioReader = try? AVAssetReader(asset: asset) {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            let audioOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: audioSettings)
            audioOutput.alwaysCopiesSampleData = false
            if audioReader.canAdd(audioOutput) {
                audioReader.add(audioOutput)
                if audioReader.startReading() {
                    self.audioReader = audioReader
                    self.audioOutput = audioOutput
                } else {
                    self.audioReader = nil
                    self.audioOutput = nil
                }
            } else {
                self.audioReader = nil
                self.audioOutput = nil
            }
        } else {
            self.audioReader = nil
            self.audioOutput = nil
        }
    }

    deinit {
        videoReader.cancelReading()
        audioReader?.cancelReading()
    }

    private func sampleOffset(_ localFrame: Int) -> Int {
        Timeshift.audioSampleOffset(forFrame: localFrame, frameDuration: frameDuration, timeScale: timeScale)
    }

    /// Next decoded frame, or nil at the end of the segment.
    func nextFrame() -> PlaybackFrame? {
        while let sampleBuffer = videoOutput.copyNextSampleBuffer() {
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard pts.isValid else { continue }
            let localFrame = Int((pts.seconds * Double(timeScale) / Double(frameDuration)).rounded())
            if localFrame < startLocalFrame { continue }
            let start = sampleOffset(localFrame)
            let count = sampleOffset(localFrame + 1) - start
            let audio = takeAudio(from: start, count: count)
            return PlaybackFrame(index: segment.startFrame + localFrame, pixelBuffer: pixelBuffer, audio: audio)
        }
        return nil
    }

    /// Returns `count` sample frames starting at `start`, expanded to the DeckLink channel count.
    private func takeAudio(from start: Int, count: Int) -> [Int32] {
        let outChannels = Timeshift.deckLinkAudioChannels
        var result = [Int32](repeating: 0, count: max(0, count) * outChannels)
        guard count > 0 else { return result }

        // Fill the FIFO until it covers the requested range.
        while !audioFinished, audioFIFOStart + audioFIFO.count / sourceChannels < start + count {
            guard let audioOutput, let buffer = audioOutput.copyNextSampleBuffer() else {
                audioFinished = true
                break
            }
            appendAudio(buffer)
        }

        // Drop samples before `start`.
        if audioFIFOStart < start {
            let drop = min(start - audioFIFOStart, audioFIFO.count / sourceChannels)
            audioFIFO.removeFirst(drop * sourceChannels)
            audioFIFOStart += drop
        }

        let available = min(count, max(0, audioFIFO.count / sourceChannels - max(0, start - audioFIFOStart)))
        let offset = max(0, audioFIFOStart - start)   // silence at the front if the FIFO starts late
        let copyChannels = min(sourceChannels, outChannels)
        if available > 0 && offset < count {
            let frames = min(available, count - offset)
            for i in 0..<frames {
                for c in 0..<copyChannels {
                    result[(offset + i) * outChannels + c] = audioFIFO[i * sourceChannels + c]
                }
            }
            audioFIFO.removeFirst(frames * sourceChannels)
            audioFIFOStart += frames
            let last = offset + frames - 1
            lastSamples = Array(result[(last * outChannels)..<((last + 1) * outChannels)])

            // Recordings made before v0.4.1 have each segment's last ~32 samples (under a
            // millisecond) cut off when read back. Filling that with silence clicks, so hold
            // the last sample instead.
            let missing = count - offset - frames
            if audioFinished, missing > 0, missing <= 256, let lastSamples {
                for i in (offset + frames)..<count {
                    for c in 0..<outChannels { result[i * outChannels + c] = lastSamples[c] }
                }
            }
        }
        return result
    }

    private func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        if let format = CMSampleBufferGetFormatDescription(sampleBuffer),
           let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
           description.mChannelsPerFrame > 0 {
            sourceChannels = Int(description.mChannelsPerFrame)
        }
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let length = CMBlockBufferGetDataLength(blockBuffer)
        let sampleCount = length / MemoryLayout<Int32>.size
        guard sampleCount > 0 else { return }
        var samples = [Int32](repeating: 0, count: sampleCount)
        samples.withUnsafeMutableBytes { raw in
            _ = CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
        }
        if audioFIFO.isEmpty {
            // Align the FIFO start with the buffer's timestamp the first time.
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if pts.isValid {
                let position = Int((pts.seconds * Double(Timeshift.audioSampleRate)).rounded())
                if position > audioFIFOStart { audioFIFOStart = position }
            }
        }
        audioFIFO.append(contentsOf: samples)
    }
}

/// Background decoder that keeps a small queue of upcoming frames, crossing segment boundaries.
final class FrameReader {
    private let mirror: SegmentSource
    private let frameDuration: Int64
    private let timeScale: Int64
    private let condition = NSCondition()
    private var queue: [PlaybackFrame] = []
    private let capacity = 10
    private var pendingSeek: Int?
    private var generation = 0
    private var stopped = false
    private var thread: Thread?
    private var waitingForMedia = false
    private var lastError: String?

    init(mirror: SegmentSource, frameDuration: Int64, timeScale: Int64) {
        self.mirror = mirror
        self.frameDuration = frameDuration
        self.timeScale = timeScale
    }

    /// True while the reader has caught up with what has been downloaded.
    var isWaitingForMedia: Bool {
        condition.lock(); defer { condition.unlock() }
        return waitingForMedia && queue.isEmpty
    }

    var errorMessage: String? {
        condition.lock(); defer { condition.unlock() }
        return lastError
    }

    func start(at frame: Int) {
        condition.lock()
        pendingSeek = max(0, frame)
        condition.unlock()
        let thread = Thread { [weak self] in self?.run() }
        thread.name = "Timeshift decoder"
        thread.qualityOfService = .userInteractive
        self.thread = thread
        thread.start()
    }

    func stop() {
        condition.lock()
        stopped = true
        queue.removeAll()
        condition.broadcast()
        condition.unlock()
    }

    func seek(to frame: Int) {
        condition.lock()
        pendingSeek = max(0, frame)
        generation += 1
        queue.removeAll()
        condition.broadcast()
        condition.unlock()
    }

    /// Takes the next decoded frame if one is ready.
    func pop() -> PlaybackFrame? {
        condition.lock()
        defer { condition.unlock() }
        guard !queue.isEmpty else { return nil }
        let frame = queue.removeFirst()
        condition.signal()
        return frame
    }

    private func run() {
        var reader: SegmentReader?
        var nextFrame = 0

        while true {
            condition.lock()
            while !stopped && pendingSeek == nil && queue.count >= capacity {
                condition.wait()
            }
            if stopped { condition.unlock(); break }
            if let target = pendingSeek {
                nextFrame = target
                pendingSeek = nil
                reader = nil
            }
            let myGeneration = generation
            condition.unlock()

            autoreleasepool {
                if reader == nil || !(reader!.segment.startFrame...reader!.segment.endFrame).contains(nextFrame) {
                    reader = nil
                    guard let segment = mirror.localSegment(atOrAfter: nextFrame) else {
                        setWaiting(true)
                        Thread.sleep(forTimeInterval: 0.1)
                        return
                    }
                    if segment.startFrame > nextFrame { nextFrame = segment.startFrame }
                    guard let opened = SegmentReader(url: mirror.url(for: segment), segment: segment,
                                                     startLocalFrame: nextFrame - segment.startFrame,
                                                     frameDuration: frameDuration, timeScale: timeScale) else {
                        setError("Couldn't read segment \(segment.index); skipping it.")
                        nextFrame = segment.endFrame
                        return
                    }
                    reader = opened
                }
                setWaiting(false)
                guard let current = reader else { return }
                if let frame = current.nextFrame() {
                    nextFrame = frame.index + 1
                    condition.lock()
                    if generation == myGeneration && pendingSeek == nil && !stopped {
                        queue.append(frame)
                    }
                    condition.unlock()
                } else {
                    nextFrame = max(nextFrame, current.segment.endFrame)
                    reader = nil
                }
            }
        }
    }

    private func setWaiting(_ value: Bool) {
        condition.lock()
        waitingForMedia = value
        condition.unlock()
    }

    private func setError(_ message: String) {
        condition.lock()
        lastError = message
        condition.unlock()
    }
}
