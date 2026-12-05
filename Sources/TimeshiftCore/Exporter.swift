import Foundation
import AVFoundation

/// Joins a recording's segment files into one .mov without re-encoding.
public enum SegmentExporter {
    public static func export(segments: [SegmentInfo], in folder: URL, session: SessionInfo, to output: URL,
                              progress: @escaping (Double) -> Void) async throws {
        let composition = AVMutableComposition()
        guard let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let audioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw NSError(domain: "Export", code: 1, userInfo: [NSLocalizedDescriptionKey: "Couldn't create the export."])
        }
        var cursor = CMTime.zero
        for (number, segment) in segments.enumerated() {
            let asset = AVURLAsset(url: folder.appendingPathComponent(segment.fileName))
            let duration = CMTime(value: Int64(segment.frameCount) * session.frameDuration,
                                  timescale: CMTimeScale(session.timeScale))
            if let video = try await asset.loadTracks(withMediaType: .video).first {
                let range = try await video.load(.timeRange)
                try videoTrack.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(range.duration, duration)),
                                               of: video, at: cursor)
            }
            if let audio = try await asset.loadTracks(withMediaType: .audio).first {
                let range = try await audio.load(.timeRange)
                try audioTrack.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(range.duration, duration)),
                                               of: audio, at: cursor)
            }
            cursor = CMTimeAdd(cursor, duration)
            progress(0.1 * Double(number + 1) / Double(max(1, segments.count)))
        }

        try? FileManager.default.removeItem(at: output)
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw NSError(domain: "Export", code: 2, userInfo: [NSLocalizedDescriptionKey: "Passthrough export isn't available."])
        }
        exporter.outputURL = output
        exporter.outputFileType = .mov

        let poller = Task {
            while !Task.isCancelled {
                progress(0.1 + 0.9 * Double(exporter.progress))
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        await exporter.export()
        poller.cancel()
        if exporter.status != .completed {
            throw exporter.error ?? NSError(domain: "Export", code: 3,
                                            userInfo: [NSLocalizedDescriptionKey: "The export didn't finish."])
        }
        progress(1)
    }
}
