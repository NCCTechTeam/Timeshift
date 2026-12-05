import Foundation
import VideoToolbox
import CoreMedia

/// Everything that belongs to one captured frame, carried through the encoder.
final class CapturedFrame {
    let frameIndex: Int
    let audio: Data            // interleaved packed 24-bit little-endian, Timeshift.storedAudioChannels wide
    let audioSampleFrames: Int

    init(frameIndex: Int, audio: Data, audioSampleFrames: Int) {
        self.frameIndex = frameIndex
        self.audio = audio
        self.audioSampleFrames = audioSampleFrames
    }
}

enum EncoderError: LocalizedError {
    case createFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .createFailed(let status):
            return "Couldn't start the hardware HEVC encoder (error \(status)). This Mac may not support 10-bit HEVC encoding at this resolution."
        }
    }
}

/// Recording quality settings offered in the UI.
enum EncodingPreset: String, CaseIterable, Identifiable {
    case qualityStandard, qualityHigh, qualityVeryHigh, fixed40, fixed60

    enum Mode { case quality(Double), bitrate(Int) }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .qualityStandard: return "Quality-based: Standard"
        case .qualityHigh: return "Quality-based: High (recommended)"
        case .qualityVeryHigh: return "Quality-based: Very high"
        case .fixed40: return "Fixed 40 Mbps"
        case .fixed60: return "Fixed 60 Mbps"
        }
    }

    var mode: Mode {
        switch self {
        case .qualityStandard: return .quality(0.55)
        case .qualityHigh: return .quality(0.65)
        case .qualityVeryHigh: return .quality(0.75)
        case .fixed40: return .bitrate(40_000_000)
        case .fixed60: return .bitrate(60_000_000)
        }
    }

    /// Hard limit on the video data rate.
    var ceilingBitrate: Int {
        switch self {
        case .qualityStandard: return 50_000_000
        case .qualityHigh: return 70_000_000
        case .qualityVeryHigh: return 90_000_000
        case .fixed40: return 60_000_000
        case .fixed60: return 90_000_000
        }
    }

    /// Used if the encoder can't do quality-based encoding.
    var fallbackBitrate: Int {
        switch mode {
        case .bitrate(let bitrate): return bitrate
        case .quality: return ceilingBitrate * 2 / 3
        }
    }
}

/// Hardware HEVC Main10 encoder (no B-frames, keyframe every second).
final class HEVCEncoder {
    private var session: VTCompressionSession?
    private let frameDuration: CMTime
    private let inFlightLock = NSLock()
    private var inFlightCount = 0

    /// Called (on a VideoToolbox thread, in order) for every frame. sampleBuffer is nil if encoding failed.
    var onEncoded: ((CMSampleBuffer?, CapturedFrame) -> Void)?

    var framesInFlight: Int {
        inFlightLock.lock(); defer { inFlightLock.unlock() }
        return inFlightCount
    }

    /// Describes how the encoder is actually running (shown in the UI).
    private(set) var modeDescription = ""

    init(width: Int, height: Int, frameDuration: Int64, timeScale: Int64, preset: EncodingPreset) throws {
        self.frameDuration = CMTime(value: frameDuration, timescale: CMTimeScale(timeScale))
        let specification: [CFString: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: kCFAllocatorDefault,
                                                width: Int32(width),
                                                height: Int32(height),
                                                codecType: kCMVideoCodecType_HEVC,
                                                encoderSpecification: specification as CFDictionary,
                                                imageBufferAttributes: nil,
                                                compressedDataAllocator: nil,
                                                outputCallback: nil,
                                                refcon: nil,
                                                compressionSessionOut: &created)
        guard status == noErr, let created else { throw EncoderError.createFailed(status) }
        session = created

        let fps = Double(timeScale) / Double(frameDuration)
        let keyInterval = max(1, Int(fps.rounded()))
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_HEVC_Main10_AutoLevel,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: keyInterval,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 1.0,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ]
        for (key, value) in properties {
            VTSessionSetProperty(created, key: key, value: value as CFTypeRef)
        }

        // Ceiling so busy scenes can't spike the data rate (bytes per one-second window).
        let ceilingBytes = Double(preset.ceilingBitrate) / 8.0
        let ceilingStatus = VTSessionSetProperty(created, key: kVTCompressionPropertyKey_DataRateLimits,
                                                 value: [ceilingBytes, 1.0] as CFArray)
        let ceilingText = ceilingStatus == noErr ? ", max \(preset.ceilingBitrate / 1_000_000) Mbps" : ""

        switch preset.mode {
        case .quality(let quality):
            let qualityStatus = VTSessionSetProperty(created, key: kVTCompressionPropertyKey_Quality,
                                                     value: NSNumber(value: quality))
            if qualityStatus == noErr {
                modeDescription = "Quality-based\(ceilingText)"
            } else {
                // This Mac's encoder doesn't do constant quality: fall back to an average bitrate.
                let fallback = preset.fallbackBitrate
                VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AverageBitRate,
                                     value: NSNumber(value: fallback))
                modeDescription = "Fixed \(fallback / 1_000_000) Mbps (this Mac doesn't support quality-based encoding)"
            }
        case .bitrate(let bitrate):
            VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AverageBitRate,
                                 value: NSNumber(value: bitrate))
            modeDescription = "Fixed \(bitrate / 1_000_000) Mbps"
        }
        VTCompressionSessionPrepareToEncodeFrames(created)
    }

    func encode(_ pixelBuffer: CVPixelBuffer, frame: CapturedFrame, forceKeyFrame: Bool) {
        guard let session else {
            onEncoded?(nil, frame)
            return
        }
        let pts = CMTime(value: Int64(frame.frameIndex) * frameDuration.value, timescale: frameDuration.timescale)
        let options: CFDictionary? = forceKeyFrame
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            : nil
        inFlightLock.lock(); inFlightCount += 1; inFlightLock.unlock()
        let status = VTCompressionSessionEncodeFrame(session,
                                                     imageBuffer: pixelBuffer,
                                                     presentationTimeStamp: pts,
                                                     duration: frameDuration,
                                                     frameProperties: options,
                                                     infoFlagsOut: nil) { [weak self] status, _, sampleBuffer in
            self?.inFlightLock.lock(); self?.inFlightCount -= 1; self?.inFlightLock.unlock()
            self?.onEncoded?(status == noErr ? sampleBuffer : nil, frame)
        }
        if status != noErr {
            inFlightLock.lock(); inFlightCount -= 1; inFlightLock.unlock()
            onEncoded?(nil, frame)
        }
    }

    /// Blocks until every submitted frame has been delivered, then shuts the encoder down.
    func finish() {
        guard let session else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
        self.session = nil
    }
}
