import Foundation
import CoreVideo

/// Copies each captured frame out of the DeckLink card's own memory into a buffer the app owns.
///
/// The card hands us frames that point at its capture buffers, and it reuses those buffers for
/// new frames. The encoder works asynchronously and can hold dozens of frames, so without a copy
/// it can read a buffer that the card has already started filling with a newer frame. That mixes
/// two moments in one picture: ghosting on anything that moves. Copying on the capture thread,
/// before the callback returns, means the encoder only ever sees complete, stable frames.
final class FrameCopier {
    private var pool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0
    private var poolFormat: OSType = 0

    /// Frames that couldn't be copied (shown with dropped frames).
    private(set) var failures = 0

    /// Returns an app-owned copy of `source`, or nil if a buffer couldn't be made.
    func copy(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        let format = CVPixelBufferGetPixelFormatType(source)
        if pool == nil || width != poolWidth || height != poolHeight || format != poolFormat {
            pool = Self.makePool(width: width, height: height, format: format)
            poolWidth = width; poolHeight = height; poolFormat = format
        }
        guard let pool else { failures += 1; return nil }

        var created: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &created) == kCVReturnSuccess,
              let destination = created else { failures += 1; return nil }

        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(destination, [])
        defer {
            CVPixelBufferUnlockBaseAddress(destination, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }

        if CVPixelBufferIsPlanar(source) {
            for plane in 0..<CVPixelBufferGetPlaneCount(source) {
                Self.copyRows(from: CVPixelBufferGetBaseAddressOfPlane(source, plane),
                              sourceStride: CVPixelBufferGetBytesPerRowOfPlane(source, plane),
                              to: CVPixelBufferGetBaseAddressOfPlane(destination, plane),
                              destinationStride: CVPixelBufferGetBytesPerRowOfPlane(destination, plane),
                              rows: CVPixelBufferGetHeightOfPlane(source, plane))
            }
        } else {
            Self.copyRows(from: CVPixelBufferGetBaseAddress(source),
                          sourceStride: CVPixelBufferGetBytesPerRow(source),
                          to: CVPixelBufferGetBaseAddress(destination),
                          destinationStride: CVPixelBufferGetBytesPerRow(destination),
                          rows: height)
        }
        // Keep the color tags and anything else attached to the frame.
        CVBufferPropagateAttachments(source, destination)
        return destination
    }

    private static func copyRows(from source: UnsafeMutableRawPointer?, sourceStride: Int,
                                 to destination: UnsafeMutableRawPointer?, destinationStride: Int, rows: Int) {
        guard let source, let destination else { return }
        if sourceStride == destinationStride {
            memcpy(destination, source, sourceStride * rows)
        } else {
            let rowBytes = min(sourceStride, destinationStride)
            for row in 0..<rows {
                memcpy(destination + row * destinationStride, source + row * sourceStride, rowBytes)
            }
        }
    }

    private static func makePool(width: Int, height: Int, format: OSType) -> CVPixelBufferPool? {
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: format,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        var pool: CVPixelBufferPool?
        // The pool grows as needed (encoder queue + 1080 copy + preview), and keeps spare buffers
        // around so the capture thread rarely has to allocate.
        CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                [kCVPixelBufferPoolMinimumBufferCountKey: 16] as CFDictionary,
                                attributes as CFDictionary, &pool)
        return pool
    }
}
