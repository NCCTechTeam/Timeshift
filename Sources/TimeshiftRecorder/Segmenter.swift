import Foundation
import AVFoundation
import CoreMedia
import TimeshiftCore

/// Writes encoded video + PCM audio into a series of short, self-contained .mov files.
/// A segment is only renamed to its final name (and announced) once it is completely written,
/// so a player never sees a half-written file.
final class Segmenter {
    private let folder: URL
    private let framesPerSegment: Int
    private let frameDuration: CMTime
    private let queue = DispatchQueue(label: "timeshift.segmenter")
    private let pendingFinishes = DispatchGroup()
    private let audioFormat: CMAudioFormatDescription

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var segmentIndex = 0
    private var segmentStartFrame = 0
    private var framesInSegment = 0
    private var samplesInSegment = 0

    /// Called on a background queue when a segment file is complete.
    var onSegmentFinished: ((SegmentInfo) -> Void)?
    /// Called on a background queue when something goes wrong.
    var onError: ((String) -> Void)?

    init(folder: URL, framesPerSegment: Int, frameDuration: Int64, timeScale: Int64) throws {
        self.folder = folder
        self.framesPerSegment = framesPerSegment
        self.frameDuration = CMTime(value: frameDuration, timescale: CMTimeScale(timeScale))

        let channels = UInt32(Timeshift.storedAudioChannels)
        var description = AudioStreamBasicDescription(
            mSampleRate: Float64(Timeshift.audioSampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 3 * channels,
            mFramesPerPacket: 1,
            mBytesPerFrame: 3 * channels,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 24,
            mReserved: 0)
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_DiscreteInOrder | channels
        var format: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                                                    asbd: &description,
                                                    layoutSize: MemoryLayout<AudioChannelLayout>.size,
                                                    layout: &layout,
                                                    magicCookieSize: 0,
                                                    magicCookie: nil,
                                                    extensions: nil,
                                                    formatDescriptionOut: &format)
        guard status == noErr, let format else { throw NSError(domain: "Segmenter", code: Int(status)) }
        audioFormat = format
    }

    func append(video: CMSampleBuffer?, frame: CapturedFrame) {
        queue.async { self.appendOnQueue(video: video, frame: frame) }
    }

    /// Closes the last segment. `completion` runs on the main queue once every segment is on disk.
    func finish(completion: @escaping () -> Void) {
        queue.async {
            self.closeCurrentSegment()
            self.pendingFinishes.notify(queue: .main, execute: completion)
        }
    }

    // MARK: - Private (segmenter queue)

    private func appendOnQueue(video: CMSampleBuffer?, frame: CapturedFrame) {
        if let video {
            let needsNewSegment = writer == nil || (framesInSegment >= framesPerSegment && Self.isKeyFrame(video))
            if needsNewSegment {
                closeCurrentSegment()
                guard let videoFormat = CMSampleBufferGetFormatDescription(video) else { return }
                openSegment(videoFormat: videoFormat, startFrame: frame.frameIndex)
            }
        }
        // Without an open segment (no video yet), the frame can't be stored.
        guard writer != nil else { return }

        if let video, let videoInput {
            let localFrame = Int64(frame.frameIndex - segmentStartFrame)
            var timing = CMSampleTimingInfo(duration: frameDuration,
                                            presentationTimeStamp: CMTime(value: localFrame * frameDuration.value,
                                                                          timescale: frameDuration.timescale),
                                            decodeTimeStamp: .invalid)
            var retimed: CMSampleBuffer?
            CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                                                  sampleBuffer: video,
                                                  sampleTimingEntryCount: 1,
                                                  sampleTimingArray: &timing,
                                                  sampleBufferOut: &retimed)
            if let retimed, videoInput.isReadyForMoreMediaData {
                if !videoInput.append(retimed) {
                    onError?("Couldn't write video: \(writer?.error?.localizedDescription ?? "unknown error")")
                }
            }
        }
        framesInSegment += 1

        if frame.audioSampleFrames > 0, let audioInput,
           let audioBuffer = makeAudioBuffer(frame.audio, sampleFrames: frame.audioSampleFrames,
                                             at: CMTime(value: Int64(samplesInSegment),
                                                        timescale: CMTimeScale(Timeshift.audioSampleRate))) {
            if audioInput.isReadyForMoreMediaData {
                audioInput.append(audioBuffer)
            }
            samplesInSegment += frame.audioSampleFrames
        }
    }

    private func openSegment(videoFormat: CMFormatDescription, startFrame: Int) {
        let partURL = folder.appendingPathComponent(String(format: "seg_%06d.writing.mov", segmentIndex))
        try? FileManager.default.removeItem(at: partURL)
        do {
            let writer = try AVAssetWriter(outputURL: partURL, fileType: .mov)
            let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat)
            videoInput.expectsMediaDataInRealTime = true
            let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audioFormat)
            audioInput.expectsMediaDataInRealTime = true
            guard writer.canAdd(videoInput), writer.canAdd(audioInput) else {
                onError?("Couldn't set up the segment writer.")
                return
            }
            writer.add(videoInput)
            writer.add(audioInput)
            guard writer.startWriting() else {
                onError?("Couldn't start writing: \(writer.error?.localizedDescription ?? "unknown error")")
                return
            }
            writer.startSession(atSourceTime: .zero)
            self.writer = writer
            self.videoInput = videoInput
            self.audioInput = audioInput
            segmentStartFrame = startFrame
            framesInSegment = 0
            samplesInSegment = 0
        } catch {
            onError?("Couldn't create segment file: \(error.localizedDescription)")
        }
    }

    private func closeCurrentSegment() {
        guard let writer, let videoInput, let audioInput else { return }
        self.writer = nil
        self.videoInput = nil
        self.audioInput = nil

        let index = segmentIndex
        segmentIndex += 1
        let finalName = String(format: "seg_%06d.mov", index)
        let finalURL = folder.appendingPathComponent(finalName)
        let partURL = writer.outputURL
        let info = SegmentInfo(index: index, startFrame: segmentStartFrame, frameCount: framesInSegment,
                               audioSampleCount: samplesInSegment, fileName: finalName, byteCount: 0)

        videoInput.markAsFinished()
        audioInput.markAsFinished()
        // Capture everything strongly: the Segmenter may be released (when recording stops)
        // before the last segment finishes writing, and the result must still be delivered.
        let group = pendingFinishes
        let onFinished = onSegmentFinished
        let onError = onError
        group.enter()
        writer.finishWriting {
            defer { group.leave() }
            guard writer.status == .completed else {
                onError?("Segment \(index) failed: \(writer.error?.localizedDescription ?? "unknown error")")
                return
            }
            let fm = FileManager.default
            try? fm.removeItem(at: finalURL)
            do {
                try fm.moveItem(at: partURL, to: finalURL)
            } catch {
                onError?("Couldn't finalize segment \(index): \(error.localizedDescription)")
                return
            }
            var finished = info
            let size = (try? fm.attributesOfItem(atPath: finalURL.path)[.size] as? NSNumber)?.int64Value
            finished.byteCount = size ?? 0
            onFinished?(finished)
        }
    }

    private func makeAudioBuffer(_ data: Data, sampleFrames: Int, at time: CMTime) -> CMSampleBuffer? {
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
                                                 memoryBlock: nil,
                                                 blockLength: data.count,
                                                 blockAllocator: kCFAllocatorDefault,
                                                 customBlockSource: nil,
                                                 offsetToData: 0,
                                                 dataLength: data.count,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &blockBuffer) == noErr,
              let blockBuffer else { return nil }
        let copied = data.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: blockBuffer,
                                                 offsetIntoDestination: 0, dataLength: data.count)
        }
        guard copied == noErr else { return nil }
        var sampleBuffer: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault,
                                                                          dataBuffer: blockBuffer,
                                                                          formatDescription: audioFormat,
                                                                          sampleCount: sampleFrames,
                                                                          presentationTimeStamp: time,
                                                                          packetDescriptions: nil,
                                                                          sampleBufferOut: &sampleBuffer)
        return status == noErr ? sampleBuffer : nil
    }

    private static func isKeyFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else { return true }
        return !((first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
    }
}
