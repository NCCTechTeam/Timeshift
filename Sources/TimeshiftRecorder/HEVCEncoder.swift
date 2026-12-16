import Foundation
import VideoToolbox
import CoreMedia

/// Everything that belongs to one captured frame, carried through the encoder.
final class CapturedFrame {
    let frameIndex: Int
    let audio: Data            // interleaved packed little-endian PCM in the recording's channel count and bit depth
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
    case qualityCompact, qualityLow, qualityStandard, qualityHigh, qualityVeryHigh, fixed40, fixed60

    enum Mode { case quality(Double), bitrate(Int) }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .qualityCompact: return "Compact (quality-based, up to 20 Mbps)"
        case .qualityLow: return "Low (quality-based, up to 30 Mbps)"
        case .qualityStandard: return "Standard (quality-based, up to 50 Mbps)"
        case .qualityHigh: return "High (quality-based, up to 70 Mbps) – recommended"
        case .qualityVeryHigh: return "Very high (quality-based, up to 90 Mbps)"
        case .fixed40: return "Fixed 40 Mbps (peaks up to 60 Mbps)"
        case .fixed60: return "Fixed 60 Mbps (peaks up to 90 Mbps)"
        }
    }

    var mode: Mode {
        switch self {
        case .qualityCompact: return .quality(0.35)
        case .qualityLow: return .quality(0.45)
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
        case .qualityCompact: return 20_000_000
        case .qualityLow: return 30_000_000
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

/// Hardware HEVC Main10 encoder: B-frames on, closed GOPs, a keyframe every 2 seconds
/// (plus one forced at the start of every segment so each segment plays on its own).
final class HEVCEncoder {
    private var session: VTCompressionSession?
    private let frameDuration: CMTime
    private let inFlightLock = NSLock()
    private var inFlightCount = 0

    /// Called on a VideoToolbox thread for every frame, in decode order (with B-frames that isn't
    /// capture order). sampleBuffer is nil if encoding failed.
    var onEncoded: ((CMSampleBuffer?, CapturedFrame) -> Void)?

    var framesInFlight: Int {
        inFlightLock.lock(); defer { inFlightLock.unlock() }
        return inFlightCount
    }

    /// Describes how the encoder is actually running (shown in the UI).
    private(set) var modeDescription = ""

    /// `ceilingBitrate` overrides the preset's ceiling (used for the smaller 1080 copy).
    init(width: Int, height: Int, frameDuration: Int64, timeScale: Int64, preset: EncodingPreset,
         ceilingBitrate: Int? = nil) throws {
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
        let keyInterval = max(1, Int(fps.rounded())) * 2
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_HEVC_Main10_AutoLevel,
            // B-frames, but every keyframe starts a closed group so segments never depend on each other.
            kVTCompressionPropertyKey_AllowFrameReordering: true,
            kVTCompressionPropertyKey_AllowOpenGOP: false,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: keyInterval,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 2.0,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ]
        for (key, value) in properties {
            VTSessionSetProperty(created, key: key, value: value as CFTypeRef)
        }

        // Ceiling so busy scenes can't spike the data rate (bytes per one-second window).
        let ceiling = ceilingBitrate ?? preset.ceilingBitrate
        let ceilingBytes = Double(ceiling) / 8.0
        let ceilingStatus = VTSessionSetProperty(created, key: kVTCompressionPropertyKey_DataRateLimits,
                                                 value: [ceilingBytes, 1.0] as CFArray)
        let ceilingText = ceilingStatus == noErr ? ", max \(ceiling / 1_000_000) Mbps" : ""

        switch preset.mode {
        case .quality(let quality):
            let qualityStatus = VTSessionSetProperty(created, key: kVTCompressionPropertyKey_Quality,
                                                     value: NSNumber(value: quality))
            if qualityStatus == noErr {
                modeDescription = "Quality-based\(ceilingText)"
            } else {
                // This Mac's encoder doesn't do constant quality: fall back to an average bitrate.
                let fallback = ceilingBitrate.map { $0 * 2 / 3 } ?? preset.fallbackBitrate
                VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AverageBitRate,
                                     value: NSNumber(value: fallback))
                modeDescription = "Fixed \(fallback / 1_000_000) Mbps (this Mac doesn't support quality-based encoding)"
            }
        case .bitrate(let presetBitrate):
            // A smaller copy keeps the same ratio of average to ceiling as the preset.
            let bitrate = ceilingBitrate.map { Int(Double($0) * Double(presetBitrate) / Double(preset.ceilingBitrate)) } ?? presetBitrate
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
        if forceKeyFrame && frame.frameIndex > 0 {
            // A segment starts here. Make the encoder finish every earlier frame first, so no
            // B-frame from the previous segment comes out after this keyframe.
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: CMTimeSubtract(pts, frameDuration))
        }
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
