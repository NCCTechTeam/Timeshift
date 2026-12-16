import Foundation
import CoreVideo
import VideoToolbox

/// Shrinks captured 4K frames to 1080 for the smaller copy, using the GPU.
/// Runs on its own queue so the capture thread is never held up.
final class Downscaler {
    let width: Int
    let height: Int
    private let session: VTPixelTransferSession
    private let pool: CVPixelBufferPool
    private let queue = DispatchQueue(label: "timeshift.downscale", qos: .userInitiated)
    private let lock = NSLock()
    private var pending = 0

    /// Output keeps the source's shape: 3840×2160 → 1920×1080, 4096×2160 → 2048×1080.
    init?(sourceWidth: Int, sourceHeight: Int, targetHeight: Int = 1080) {
        guard sourceHeight > targetHeight else { return nil }
        height = targetHeight
        width = (sourceWidth * targetHeight / sourceHeight) & ~1
        var created: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &created) == noErr,
              let created else { return nil }
        VTSessionSetProperty(created, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
        // 10-bit 4:2:0, what the HEVC Main10 encoder works in.
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        var createdPool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                      [kCVPixelBufferPoolMinimumBufferCountKey: 8] as CFDictionary,
                                      attributes as CFDictionary, &createdPool) == kCVReturnSuccess,
              let createdPool else {
            VTPixelTransferSessionInvalidate(created)
            return nil
        }
        session = created
        pool = createdPool
    }

    deinit { VTPixelTransferSessionInvalidate(session) }

    /// Frames waiting to be scaled.
    var framesPending: Int { lock.withLock { pending } }

    /// DeckLink frames arrive without color tags. Tag them as Rec. 709 (what the recording is)
    /// so scaling doesn't convert colors. Call on the capture thread before anything uses the frame.
    static func tagRec709IfUntagged(_ buffer: CVPixelBuffer) {
        guard CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) == nil else { return }
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    }

    /// Scales `source` and calls `completion` on the downscale queue (nil if scaling failed).
    func scale(_ source: CVPixelBuffer, completion: @escaping (CVPixelBuffer?) -> Void) {
        lock.withLock { pending += 1 }
        queue.async { [self] in
            var output: CVPixelBuffer?
            if CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &output) != kCVReturnSuccess {
                output = nil
            }
            if let out = output {
                CVBufferSetAttachment(out, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
                CVBufferSetAttachment(out, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
                CVBufferSetAttachment(out, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
                if VTPixelTransferSessionTransferImage(session, from: source, to: out) != noErr { output = nil }
            }
            lock.withLock { pending -= 1 }
            completion(output)
        }
    }

    /// Blocks until every frame handed to `scale` has been delivered.
    func drain() { queue.sync {} }
}
