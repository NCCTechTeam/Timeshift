import Foundation
import AppKit
import SwiftUI
import CoreVideo
import VideoToolbox
import QuartzCore

/// Converts full-size v210 frames into small BGRA frames for on-screen preview.
public final class PixelScaler {
    private var transferSession: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private let width: Int
    private let height: Int
    private let lock = NSLock()

    public init(width: Int = 960, height: Int = 540) {
        self.width = width
        self.height = height
        VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &transferSession)
        if let transferSession {
            VTSessionSetProperty(transferSession, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
        }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
    }

    public func scale(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        guard let transferSession, let pool else { return nil }
        var destination: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &destination)
        guard let destination else { return nil }
        let status = VTPixelTransferSessionTransferImage(transferSession, from: source, to: destination)
        return status == noErr ? destination : nil
    }
}

/// Shows preview frames in a layer. Thread-safe: call `submit` from any thread.
public final class PreviewSink {
    public let layer: CALayer
    private let scaler: PixelScaler
    private let queue = DispatchQueue(label: "timeshift.preview")
    private var busy = false
    private let lock = NSLock()
    private var current: CVPixelBuffer?

    public init(width: Int = 960, height: Int = 540) {
        scaler = PixelScaler(width: width, height: height)
        layer = CALayer()
        layer.backgroundColor = NSColor.black.cgColor
        layer.contentsGravity = .resizeAspect
    }

    /// Queues a frame for display, skipping it if the previous one is still being converted.
    public func submit(_ pixelBuffer: CVPixelBuffer) {
        lock.lock()
        if busy { lock.unlock(); return }
        busy = true
        lock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            let scaled = self.scaler.scale(pixelBuffer)
            DispatchQueue.main.async {
                if let scaled, let surface = CVPixelBufferGetIOSurface(scaled)?.takeUnretainedValue() {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    self.layer.contents = surface
                    CATransaction.commit()
                    self.current = scaled   // keep the buffer alive while it is displayed
                }
                self.lock.lock()
                self.busy = false
                self.lock.unlock()
            }
        }
    }

    public func clear() {
        DispatchQueue.main.async {
            self.layer.contents = nil
            self.current = nil
        }
    }
}

/// SwiftUI view that hosts a PreviewSink's layer.
public struct PreviewView: NSViewRepresentable {
    public let sink: PreviewSink

    public init(sink: PreviewSink) { self.sink = sink }

    public func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer = CALayer()
        view.layer?.backgroundColor = NSColor.black.cgColor
        sink.layer.frame = view.bounds
        sink.layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer?.addSublayer(sink.layer)
        return view
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        sink.layer.frame = nsView.bounds
    }
}

public enum PixelBufferFactory {
    /// A black v210 (10-bit 4:2:2, video levels) IOSurface-backed frame.
    public static func blackV210(width: Int, height: Int) -> CVPixelBuffer? {
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_422YpCbCr10,
                            attributes as CFDictionary, &buffer)
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        // v210 words alternate Cb Y Cr / Y Cb Y / Cr Y Cb / Y Cr Y. Black: Y = 64, Cb = Cr = 512.
        let wordA: UInt32 = 0x2001_0200
        let wordB: UInt32 = 0x0408_0040
        for row in 0..<height {
            let rowPointer = base.advanced(by: row * rowBytes).assumingMemoryBound(to: UInt32.self)
            for word in 0..<(rowBytes / 4) {
                rowPointer[word] = (word % 2 == 0) ? wordA : wordB
            }
        }
        return buffer
    }
}

/// Keeps the Mac from sleeping or App-Napping while recording or playing out.
public final class ActivityToken {
    private var token: NSObjectProtocol?

    public init() {}

    public func begin(_ reason: String) {
        guard token == nil else { return }
        token = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled, .latencyCritical],
            reason: reason)
    }

    public func end() {
        if let token { ProcessInfo.processInfo.endActivity(token) }
        token = nil
    }
}
