import SwiftUI
import AppKit
import UniformTypeIdentifiers
import TimeshiftCore

@main
struct RecorderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var engine = RecorderEngine()

    var body: some Scene {
        WindowGroup("Timeshift Recorder") {
            RecorderView(engine: engine)
                .frame(minWidth: 900, minHeight: 640)
                .onAppear { appDelegate.engine = engine }
        }
        .windowResizability(.contentMinSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var engine: RecorderEngine?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let engine, engine.isRecording || engine.isStopping else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "A recording is in progress"
        alert.informativeText = "Quitting will stop the recording. Everything recorded so far is kept."
        alert.addButton(withTitle: "Keep Recording")
        alert.addButton(withTitle: "Stop and Quit")
        if alert.runModal() == .alertFirstButtonReturn { return .terminateCancel }
        engine.stopRecording()
        // Give the last segment a moment to be written.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}

struct RecorderView: View {
    @ObservedObject var engine: RecorderEngine
    @State private var exportProgress: Double?
    @State private var exportMessage = ""

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 14) {
                PreviewView(sink: engine.preview)
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .overlay(alignment: .topLeading) { signalBadge.padding(8) }
                    .overlay(alignment: .topTrailing) {
                        if engine.isRecording { recBadge.padding(8) }
                    }

                MonitorBar(levels: engine.audioLevels, muted: engine.monitorMuted,
                           enabled: $engine.monitorEnabled, mono: $engine.monitorMono, volume: $engine.monitorVolume,
                           note: "This only affects what you hear. Every channel is still recorded.",
                           onToggle: { engine.toggleMonitorChannel($0) },
                           onSolo: { engine.soloMonitorChannel($0) },
                           onAll: { engine.setAllMonitorChannels(on: $0) })

                HStack(spacing: 8) {
                    Text("Recording name").foregroundStyle(.secondary)
                    TextField("e.g. Sunday 9am", text: $engine.recordingName)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 320)
                        .disabled(engine.isRecording || engine.isStopping)
                    if let id = engine.recordingID {
                        Text("Folder: \(id)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }

                HStack(spacing: 16) {
                    Button(action: { engine.isRecording ? engine.stopRecording() : engine.startRecording() }) {
                        Label(engine.isRecording ? "Stop Recording" : (engine.isStopping ? "Finishing…" : "Record"),
                              systemImage: engine.isRecording ? "stop.fill" : "record.circle")
                            .frame(minWidth: 160)
                    }
                    .controlSize(.large)
                    .tint(engine.isRecording ? .gray : .red)
                    .buttonStyle(.borderedProminent)
                    .disabled(engine.isStopping)
                    .keyboardShortcut("r", modifiers: [.command])

                    VStack(alignment: .leading, spacing: 2) {
                        Text(engine.elapsedText).font(.system(.title2, design: .monospaced))
                        Text("\(engine.segmentsWritten) segments  ·  \(engine.droppedFrames) dropped frames")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("SDI timecode").font(.caption).foregroundStyle(.secondary)
                        Text(engine.timecode).font(.system(.body, design: .monospaced))
                    }
                }

                MarkerPanel(markers: engine.markers,
                            presets: engine.presets,
                            nominalFPS: engine.markerSession?.nominalFPS ?? 30,
                            session: engine.markerSession,
                            canAdd: engine.isRecording,
                            canRename: { engine.canRename($0) },
                            addHint: engine.isRecording ? "Keys 1–9 or M add at the live point" : "Start recording to add markers",
                            onAddPreset: { engine.addMarker(preset: $0) },
                            onAddCustom: { engine.addMarker(label: $0, color: $1) },
                            onRename: { engine.renameMarker($0, to: $1) },
                            onDelete: { engine.deleteMarker($0) },
                            onCreatePreset: { engine.createPreset(label: $0, color: $1) },
                            onDeletePreset: { engine.deletePreset($0) })
                    .frame(minHeight: 220)

                if !engine.statusMessage.isEmpty {
                    Text(engine.statusMessage)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding()
            .frame(minWidth: 560)

            settingsPanel
                .frame(minWidth: 300, idealWidth: 320, maxWidth: 380)
        }
    }

    private var signalBadge: some View {
        Text(engine.hasSignal ? engine.formatText : "NO SIGNAL")
            .font(.caption.bold())
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(engine.hasSignal ? Color.black.opacity(0.6) : Color.orange.opacity(0.85))
            .foregroundStyle(.white)
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    private var recBadge: some View {
        Label("REC", systemImage: "circle.fill")
            .font(.caption.bold())
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Color.red)
            .foregroundStyle(.white)
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    private var settingsPanel: some View {
        Form {
            Section("Input") {
                Picker("Device", selection: $engine.selectedDeviceID) {
                    if engine.devices.isEmpty { Text("No capture devices").tag("") }
                    ForEach(engine.devices, id: \.identifier) { device in
                        Text(device.name).tag(device.identifier)
                    }
                }
                .disabled(engine.isRecording)
                Button("Refresh Devices") { engine.refreshDevices() }
                    .disabled(engine.isRecording)
                Text(engine.driverMessage).font(.caption).foregroundStyle(.secondary)
            }

            Section("Recording") {
                Picker("Quality", selection: $engine.preset) {
                    ForEach(EncodingPreset.allCases) { preset in
                        Text(preset.title).tag(preset)
                    }
                }
                .disabled(engine.isRecording)
                if engine.isRecording {
                    if !engine.encoderMode.isEmpty {
                        Text(engine.encoderMode).font(.caption).foregroundStyle(.secondary)
                    }
                    if !engine.averageBitrateText.isEmpty {
                        Text(engine.averageBitrateText).font(.caption).foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Folder") {
                    Text(engine.recordingRoot.path)
                        .font(.caption)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                HStack {
                    Button("Change…") { engine.chooseRecordingFolder() }
                        .disabled(engine.isRecording || engine.isStopping)
                    Button("Show in Finder") { engine.revealRecordings() }
                }
                Text(engine.freeSpaceText).font(.caption).foregroundStyle(.secondary)
                if !engine.currentSizeText.isEmpty {
                    Text(engine.currentSizeText).font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("Network") {
                Text(engine.serverStatus).font(.caption)
                Text("\(engine.connectedPlayers) active transfer(s)").font(.caption).foregroundStyle(.secondary)
            }

            Section("Recordings") {
                if engine.sessions.isEmpty {
                    Text("No recordings yet").foregroundStyle(.secondary)
                }
                ForEach(engine.sessions.prefix(12)) { session in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(session.displayTitle)
                            Text("\(TimeFormat.duration(session.publishedDuration))  ·  \(session.formatName)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !session.isRecording {
                            Button("Export…") { export(session) }
                                .disabled(exportProgress != nil)
                        }
                    }
                }
                if let exportProgress {
                    ProgressView(value: exportProgress) { Text("Exporting…").font(.caption) }
                }
                if !exportMessage.isEmpty {
                    Text(exportMessage).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func export(_ session: SessionInfo) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.quickTimeMovie]
        panel.nameFieldStringValue = "\(session.id).mov"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let segments = engine.store.segments(session.id)
        let folder = engine.store.folder(for: session.id)
        exportProgress = 0
        exportMessage = ""
        Task {
            do {
                try await SegmentExporter.export(segments: segments, in: folder, session: session, to: url) { value in
                    DispatchQueue.main.async { exportProgress = value }
                }
                let markers = engine.store.markers(session.id)
                if !markers.isEmpty {
                    let base = url.deletingPathExtension()
                    let title = base.lastPathComponent
                    try? MarkerExport.csv(markers, session: session)
                        .write(to: base.appendingPathExtension("markers.csv"), atomically: true, encoding: .utf8)
                    try? MarkerExport.resolveEDL(markers, session: session, title: title)
                        .write(to: base.appendingPathExtension("markers.edl"), atomically: true, encoding: .utf8)
                }
                await MainActor.run {
                    exportProgress = nil
                    exportMessage = markers.isEmpty ? "Exported \(url.lastPathComponent)"
                        : "Exported \(url.lastPathComponent) with \(markers.count) markers (.csv and .edl)"
                }
            } catch {
                await MainActor.run {
                    exportProgress = nil
                    exportMessage = "Export failed: \(error.localizedDescription)"
                }
            }
        }
    }
}

struct AudioMeters: View {
    let levels: [Float]

    var body: some View {
        HStack(spacing: 10) {
            ForEach(Array(levels.enumerated()), id: \.offset) { index, level in
                VStack(spacing: 3) {
                    GeometryReader { geometry in
                        let fraction = CGFloat(max(0, min(1, (level + 60) / 60)))
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 2).fill(Color.gray.opacity(0.25))
                            RoundedRectangle(cornerRadius: 2)
                                .fill(level > -6 ? Color.red : (level > -18 ? Color.yellow : Color.green))
                                .frame(width: geometry.size.width * fraction)
                        }
                    }
                    .frame(height: 8)
                    Text("Ch \(index + 1)").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }
}
