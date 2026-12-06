import Foundation
import AppKit
import CoreVideo
import CoreGraphics

/// One caption line (or two), timed in frames from the start of the recording.
public struct Caption: Codable, Identifiable, Hashable {
    public var id: String
    public var startFrame: Int
    public var endFrame: Int
    public var text: String
    public var updatedAt: Date

    public init(id: String = UUID().uuidString, startFrame: Int, endFrame: Int, text: String, updatedAt: Date = Date()) {
        self.id = id
        self.startFrame = startFrame
        self.endFrame = max(endFrame, startFrame + 1)
        self.text = text
        self.updatedAt = updatedAt
    }
}

/// What the Recorder returns for a session's captions. `captions` is nil when the
/// client already has this revision.
public struct CaptionList: Codable {
    public var revision: Int
    public var captions: [Caption]?

    public init(revision: Int, captions: [Caption]?) {
        self.revision = revision
        self.captions = captions
    }
}

public enum CaptionTrack {
    /// The caption showing at `frame` (captions must be sorted by startFrame).
    public static func active(in captions: [Caption], at frame: Int) -> Caption? {
        var low = 0
        var high = captions.count - 1
        var candidate = -1
        while low <= high {
            let mid = (low + high) / 2
            if captions[mid].startFrame <= frame {
                candidate = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        // Look back a little in case of overlapping captions.
        var index = candidate
        while index >= 0 && index > candidate - 4 {
            if captions[index].endFrame > frame { return captions[index] }
            index -= 1
        }
        return nil
    }
}

// MARK: - SRT

public enum SRT {
    public struct Entry {
        public var start: TimeInterval
        public var end: TimeInterval
        public var text: String
    }

    public static func parse(_ contents: String) -> [Entry] {
        let normalized = contents
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
        var entries: [Entry] = []
        for block in normalized.components(separatedBy: "\n\n") {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard let timeIndex = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[timeIndex].components(separatedBy: "-->")
            guard parts.count == 2,
                  let start = seconds(parts[0]),
                  let end = seconds(parts[1].trimmingCharacters(in: .whitespaces).components(separatedBy: " ").first ?? "") else { continue }
            let text = lines[(timeIndex + 1)...]
                .map { stripTags($0) }
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                .joined(separator: "\n")
            if !text.isEmpty { entries.append(Entry(start: start, end: end, text: text)) }
        }
        return entries.sorted { $0.start < $1.start }
    }

    public static func write(_ captions: [Caption], fps: Double) -> String {
        var output = ""
        for (number, caption) in captions.sorted(by: { $0.startFrame < $1.startFrame }).enumerated() {
            output += "\(number + 1)\n"
            output += "\(timestamp(Double(caption.startFrame) / fps)) --> \(timestamp(Double(caption.endFrame) / fps))\n"
            output += caption.text + "\n\n"
        }
        return output
    }

    /// "HH:MM:SS,mmm" (also accepts "." and missing hours).
    static func seconds(_ string: String) -> TimeInterval? {
        let cleaned = string.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let pieces = cleaned.split(separator: ":").map(String.init)
        guard (2...3).contains(pieces.count) else { return nil }
        var total = 0.0
        for piece in pieces {
            guard let value = Double(piece) else { return nil }
            total = total * 60 + value
        }
        return total
    }

    static func timestamp(_ seconds: TimeInterval) -> String {
        let milliseconds = max(0, Int((seconds * 1000).rounded()))
        return String(format: "%02d:%02d:%02d,%03d", milliseconds / 3_600_000, (milliseconds / 60_000) % 60,
                      (milliseconds / 1000) % 60, milliseconds % 1000)
    }

    private static func stripTags(_ line: String) -> String {
        line.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\{[^}]+\\}", with: "", options: .regularExpression)
    }
}

// MARK: - Style

/// How captions look. Stored per Player.
public struct CaptionStyle: Codable, Equatable {
    /// 1.0 = text about 4.5% of the frame height.
    public var size: Double = 1.0
    /// Bottom edge of the caption box, as a fraction of the frame height from the top.
    public var position: Double = 0.9
    /// Opacity of the black box behind the text (0 = no box).
    public var boxOpacity: Double = 0.65

    public init() {}

    public static func load() -> CaptionStyle {
        guard let data = UserDefaults.standard.data(forKey: "captionStyle"),
              let style = try? JSONDecoder().decode(CaptionStyle.self, from: data) else { return CaptionStyle() }
        return style
    }

    public func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: "captionStyle") }
    }
}

// MARK: - Rendering

/// A rendered caption box: premultiplied BGRA pixels plus where it sits in the frame.
public struct CaptionGraphic {
    public let x: Int          // left edge in frame pixels (multiple of 6)
    public let y: Int          // top edge in frame pixels
    public let width: Int      // multiple of 6
    public let height: Int
    public let bytesPerRow: Int
    public let pixels: [UInt8] // BGRA premultiplied, top row first
}

public enum CaptionRenderer {
    public static func render(_ text: String, frameWidth: Int, frameHeight: Int, style: CaptionStyle) -> CaptionGraphic? {
        let fontSize = CGFloat(Double(frameHeight) * 0.045 * style.size)
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph,
        ]
        let string = NSAttributedString(string: text, attributes: attributes)
        let maxTextWidth = CGFloat(frameWidth) * 0.8
        let bounds = string.boundingRect(with: CGSize(width: maxTextWidth, height: .greatestFiniteMagnitude),
                                         options: [.usesLineFragmentOrigin, .usesFontLeading])
        let padding = fontSize * 0.45
        var boxWidth = Int(ceil(bounds.width + padding * 2))
        let boxHeight = Int(ceil(bounds.height + padding * 1.4))
        boxWidth = min(frameWidth, ((boxWidth + 5) / 6) * 6)
        var x = (frameWidth - boxWidth) / 2
        x = (x / 6) * 6
        let bottom = Int(Double(frameHeight) * min(0.97, max(0.15, style.position)))
        let y = max(0, min(frameHeight - boxHeight, bottom - boxHeight))
        guard boxWidth > 0, boxHeight > 0 else { return nil }

        let bytesPerRow = boxWidth * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * boxHeight)
        let colorSpace = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()
        let drew: Bool = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: boxWidth, height: boxHeight,
                                          bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                              | CGBitmapInfo.byteOrder32Little.rawValue) else { return false }
            let graphics = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            let box = NSRect(x: 0, y: 0, width: boxWidth, height: boxHeight)
            if style.boxOpacity > 0 {
                NSColor(white: 0, alpha: CGFloat(style.boxOpacity)).setFill()
                NSBezierPath(roundedRect: box, xRadius: fontSize * 0.2, yRadius: fontSize * 0.2).fill()
            } else {
                // Without a box, a soft shadow keeps white text readable.
                let shadow = NSShadow()
                shadow.shadowColor = NSColor(white: 0, alpha: 0.9)
                shadow.shadowBlurRadius = fontSize * 0.12
                shadow.shadowOffset = .zero
                shadow.set()
            }
            let textRect = NSRect(x: padding, y: (CGFloat(boxHeight) - bounds.height) / 2,
                                  width: CGFloat(boxWidth) - padding * 2, height: bounds.height)
            string.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading])
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
        guard drew else { return nil }
        return CaptionGraphic(x: x, y: y, width: boxWidth, height: boxHeight, bytesPerRow: bytesPerRow, pixels: pixels)
    }

    /// A full-frame transparent BGRA buffer with the caption drawn in place (for key + fill output).
    public static func keyFrame(_ graphic: CaptionGraphic?, width: Int, height: Int) -> CVPixelBuffer? {
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        memset(base, 0, rowBytes * height)
        if let graphic {
            graphic.pixels.withUnsafeBytes { source in
                for row in 0..<graphic.height where graphic.y + row < height {
                    let destination = base.advanced(by: (graphic.y + row) * rowBytes + graphic.x * 4)
                    let count = min(graphic.bytesPerRow, (width - graphic.x) * 4)
                    memcpy(destination, source.baseAddress!.advanced(by: row * graphic.bytesPerRow), count)
                }
            }
        }
        return buffer
    }
}

// MARK: - Burn-in on 10-bit video

/// Blends a caption into v210 (10-bit 4:2:2) frames without leaving 10-bit YCbCr.
public final class V210CaptionCompositor {
    /// Caption converted to 10-bit video-range YCbCr with alpha (0...1024).
    private struct Overlay {
        let key: String
        let x: Int, y: Int, width: Int, height: Int
        let luma: [Int32]       // per pixel
        let lumaAlpha: [Int32]  // per pixel
        let cb: [Int32]         // per pixel pair
        let cr: [Int32]
        let chromaAlpha: [Int32]
        let groupHasAlpha: [Bool] // per row, per 6-pixel group
    }

    private var pool: CVPixelBufferPool?
    private var poolSize = (0, 0)
    private var overlay: Overlay?
    private var lastSource: CVPixelBuffer?
    private var lastKey = ""
    private var lastOutput: CVPixelBuffer?
    private let lock = NSLock()

    public init() {}

    /// Returns a copy of `source` with the caption burned in. `key` identifies the caption + style.
    public func composite(_ source: CVPixelBuffer, caption: String, key: String, style: CaptionStyle) -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        // A paused frame repeats the same buffer: reuse the last result.
        if let lastSource, lastSource === source, lastKey == key, let lastOutput { return lastOutput }

        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        guard CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_422YpCbCr10 else { return nil }
        if overlay?.key != key {
            guard let graphic = CaptionRenderer.render(caption, frameWidth: width, frameHeight: height, style: style) else { return nil }
            overlay = Self.makeOverlay(graphic, key: key)
        }
        guard let overlay, let output = makeBuffer(width: width, height: height) else { return nil }

        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(output, [])
        defer {
            CVPixelBufferUnlockBaseAddress(output, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        guard let sourceBase = CVPixelBufferGetBaseAddress(source),
              let outputBase = CVPixelBufferGetBaseAddress(output) else { return nil }
        let sourceRow = CVPixelBufferGetBytesPerRow(source)
        let outputRow = CVPixelBufferGetBytesPerRow(output)
        if sourceRow == outputRow {
            memcpy(outputBase, sourceBase, sourceRow * height)
        } else {
            for row in 0..<height {
                memcpy(outputBase.advanced(by: row * outputRow), sourceBase.advanced(by: row * sourceRow), min(sourceRow, outputRow))
            }
        }
        Self.blend(overlay, into: outputBase, rowBytes: outputRow, frameHeight: height)

        lastSource = source
        lastKey = key
        lastOutput = output
        return output
    }

    private func makeBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        if pool == nil || poolSize != (width, height) {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_422YpCbCr10,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            ]
            pool = nil
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
            poolSize = (width, height)
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        return buffer
    }

    private static func makeOverlay(_ graphic: CaptionGraphic, key: String) -> Overlay {
        let w = graphic.width
        let h = graphic.height
        var luma = [Int32](repeating: 64, count: w * h)
        var lumaAlpha = [Int32](repeating: 0, count: w * h)
        var cb = [Int32](repeating: 512, count: (w / 2) * h)
        var cr = [Int32](repeating: 512, count: (w / 2) * h)
        var chromaAlpha = [Int32](repeating: 0, count: (w / 2) * h)
        var groupHasAlpha = [Bool](repeating: false, count: (w / 6) * h)

        for row in 0..<h {
            for pair in 0..<(w / 2) {
                var pairCb = 0.0, pairCr = 0.0, pairAlpha = 0.0
                for half in 0..<2 {
                    let px = pair * 2 + half
                    let offset = row * graphic.bytesPerRow + px * 4
                    let b = Double(graphic.pixels[offset]) / 255
                    let g = Double(graphic.pixels[offset + 1]) / 255
                    let r = Double(graphic.pixels[offset + 2]) / 255
                    let a = Double(graphic.pixels[offset + 3]) / 255
                    guard a > 0 else { continue }
                    let (R, G, B) = (min(1, r / a), min(1, g / a), min(1, b / a))
                    let yPrime = 0.2126 * R + 0.7152 * G + 0.0722 * B
                    let cbPrime = (B - yPrime) / 1.8556
                    let crPrime = (R - yPrime) / 1.5748
                    luma[row * w + px] = Int32((64 + 876 * yPrime).rounded())
                    lumaAlpha[row * w + px] = Int32((a * 1024).rounded())
                    pairCb += (512 + 896 * cbPrime) * a
                    pairCr += (512 + 896 * crPrime) * a
                    pairAlpha += a
                    groupHasAlpha[row * (w / 6) + px / 6] = true
                }
                if pairAlpha > 0 {
                    cb[row * (w / 2) + pair] = Int32((pairCb / pairAlpha).rounded())
                    cr[row * (w / 2) + pair] = Int32((pairCr / pairAlpha).rounded())
                    chromaAlpha[row * (w / 2) + pair] = Int32((pairAlpha / 2 * 1024).rounded())
                }
            }
        }
        return Overlay(key: key, x: graphic.x, y: graphic.y, width: w, height: h, luma: luma, lumaAlpha: lumaAlpha,
                       cb: cb, cr: cr, chromaAlpha: chromaAlpha, groupHasAlpha: groupHasAlpha)
    }

    private static func blend(_ o: Overlay, into base: UnsafeMutableRawPointer, rowBytes: Int, frameHeight: Int) {
        @inline(__always) func mix(_ old: UInt32, _ new: Int32, _ alpha: Int32) -> UInt32 {
            let value = (Int32(old) * (1024 - alpha) + new * alpha + 512) >> 10
            return UInt32(max(4, min(1019, value)))
        }
        let groups = o.width / 6
        o.luma.withUnsafeBufferPointer { luma in
        o.lumaAlpha.withUnsafeBufferPointer { lumaAlpha in
        o.cb.withUnsafeBufferPointer { cb in
        o.cr.withUnsafeBufferPointer { cr in
        o.chromaAlpha.withUnsafeBufferPointer { chromaAlpha in
            for row in 0..<o.height where o.y + row < frameHeight {
                let words = base.advanced(by: (o.y + row) * rowBytes).assumingMemoryBound(to: UInt32.self)
                for group in 0..<groups where o.groupHasAlpha[row * groups + group] {
                    let w = words.advanced(by: (o.x / 6 + group) * 4)
                    let w0 = w[0], w1 = w[1], w2 = w[2], w3 = w[3]
                    var cb0 = w0 & 0x3FF, y0 = (w0 >> 10) & 0x3FF, cr0 = (w0 >> 20) & 0x3FF
                    var y1 = w1 & 0x3FF, cb2 = (w1 >> 10) & 0x3FF, y2 = (w1 >> 20) & 0x3FF
                    var cr2 = w2 & 0x3FF, y3 = (w2 >> 10) & 0x3FF, cb4 = (w2 >> 20) & 0x3FF
                    var y4 = w3 & 0x3FF, cr4 = (w3 >> 10) & 0x3FF, y5 = (w3 >> 20) & 0x3FF

                    let p = row * o.width + group * 6
                    y0 = mix(y0, luma[p], lumaAlpha[p])
                    y1 = mix(y1, luma[p + 1], lumaAlpha[p + 1])
                    y2 = mix(y2, luma[p + 2], lumaAlpha[p + 2])
                    y3 = mix(y3, luma[p + 3], lumaAlpha[p + 3])
                    y4 = mix(y4, luma[p + 4], lumaAlpha[p + 4])
                    y5 = mix(y5, luma[p + 5], lumaAlpha[p + 5])
                    let c = row * (o.width / 2) + group * 3
                    cb0 = mix(cb0, cb[c], chromaAlpha[c]); cr0 = mix(cr0, cr[c], chromaAlpha[c])
                    cb2 = mix(cb2, cb[c + 1], chromaAlpha[c + 1]); cr2 = mix(cr2, cr[c + 1], chromaAlpha[c + 1])
                    cb4 = mix(cb4, cb[c + 2], chromaAlpha[c + 2]); cr4 = mix(cr4, cr[c + 2], chromaAlpha[c + 2])

                    w[0] = cb0 | (y0 << 10) | (cr0 << 20)
                    w[1] = y1 | (cb2 << 10) | (y2 << 20)
                    w[2] = cr2 | (y3 << 10) | (cb4 << 20)
                    w[3] = y4 | (cr4 << 10) | (y5 << 20)
                }
            }
        }}}}}
    }
}
