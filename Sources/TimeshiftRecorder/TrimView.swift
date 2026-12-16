import SwiftUI
import TimeshiftCore

/// "Trim…" for a finished recording: keep what's between two markers and delete the rest.
struct TrimView: View {
    @ObservedObject var engine: RecorderEngine
    let session: SessionInfo
    @Environment(\.dismiss) private var dismiss

    /// Marker IDs, or "" for the beginning / end of the recording.
    @State private var startID = ""
    @State private var endID = ""
    @State private var confirming = false

    private var markers: [Marker] { engine.store.markers(session.id) }
    private var startMarker: Marker? { markers.first { $0.id == startID } }
    private var endMarker: Marker? { markers.first { $0.id == endID } }
    private var startFrame: Int { startMarker?.frame ?? 0 }
    /// One past the end marker's frame, so the marker's own frame is kept.
    private var endFrame: Int { endMarker.map { $0.frame + 1 } ?? session.publishedFrames }

    /// Segments (all copies) that would be deleted.
    private var removed: [SegmentInfo] {
        let keeps: (SegmentInfo) -> Bool = { $0.endFrame > startFrame && $0.startFrame < endFrame }
        var all = engine.store.segments(session.id)
        if session.has1080Copy { all += engine.store.segments(session.id, rendition: Timeshift.hd1080Rendition) }
        return all.filter { !keeps($0) }
    }

    private var keptSeconds: Double {
        let kept = engine.store.segments(session.id).filter { $0.endFrame > startFrame && $0.startFrame < endFrame }
        return Double(kept.reduce(0) { $0 + $1.frameCount }) / session.fps
    }

    private var isValid: Bool { endFrame > startFrame && keptSeconds > 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Trim \(session.displayTitle)").font(.headline)
            Text("Keeps only the part between the two points and permanently deletes the rest of the video (the 4K and 1080 copies). Players drop the deleted parts from their downloads too.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Form {
                Picker("Keep from", selection: $startID) {
                    Text("Beginning of the recording").tag("")
                    ForEach(markers) { marker in
                        Text(label(marker)).tag(marker.id)
                    }
                }
                Picker("Keep until", selection: $endID) {
                    Text("End of the recording").tag("")
                    ForEach(markers.filter { $0.frame > startFrame }) { marker in
                        Text(label(marker)).tag(marker.id)
                    }
                }
                LabeledContent("Kept") {
                    Text(isValid ? TimeFormat.duration(keptSeconds) : "Nothing — choose a later end").foregroundStyle(isValid ? Color.primary : Color.red)
                }
                LabeledContent("Deleted") {
                    Text(TimeFormat.bytes(removed.reduce(0) { $0 + $1.byteCount }))
                }
                Text("Files are 4-second pieces, so up to 4 seconds beyond each point may be kept.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Trim…") { confirming = true }
                    .disabled(!isValid || removed.isEmpty)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear(perform: preselect)
        .onChange(of: startID) { _ in
            if let end = endMarker, end.frame <= startFrame { endID = "" }
        }
        .confirmationDialog("Permanently delete \(TimeFormat.bytes(removed.reduce(0) { $0 + $1.byteCount })) of video?",
                            isPresented: $confirming) {
            Button("Delete and Trim", role: .destructive) {
                engine.trim(session.id, startFrame: startFrame, endFrame: endFrame)
                dismiss()
            }
        } message: {
            Text("This can't be undone.")
        }
    }

    private func label(_ marker: Marker) -> String {
        "\(marker.label)  ·  \(TimeFormat.timecode(frame: marker.frame, nominalFPS: session.nominalFPS))"
    }

    /// Starts with the automatic-trim markers if this recording has them.
    private func preselect() {
        if let start = engine.marker(named: engine.autoTrimStartLabel, in: session.id) {
            startID = start.id
            if let end = engine.marker(named: engine.autoTrimEndLabel, in: session.id, atOrAfter: start.frame + 1) {
                endID = end.id
            }
        }
    }
}
