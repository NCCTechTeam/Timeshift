import SwiftUI
import AppKit
import UniformTypeIdentifiers
import TimeshiftCore

@main
struct RecorderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var engine = RecorderEngine()
    @StateObject private var updater = Updater(appName: "Timeshift Recorder", assetKeyword: "recorder")

    var body: some Scene {
        WindowGroup("Timeshift Recorder") {
            RecorderView(engine: engine)
                .frame(minWidth: 900, minHeight: 640)
                .onAppear {
                    appDelegate.engine = engine
                    let recorder = engine
                    updater.busyReason = {
                        recorder.isRecording || recorder.isStopping ? "A recording is in progress." : nil
                    }
                    updater.start()
                }
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { Task { await updater.check(manual: true) } }
                    .disabled(updater.isChecking || updater.isInstalling)
            }
        }

        Settings {
            RecorderSettingsView(engine: engine, updater: updater)
        }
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
    @State private var trimSession: SessionInfo?

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 14) {
                PreviewView(sink: engine.preview)
                    .onChange(of: engine.exportLatestRequest) { _ in exportLatest() }
                    .sheet(item: $trimSession) { session in TrimView(engine: engine, session: session) }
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
                            canEdit: { engine.canRename($0) },
                            addHint: engine.isRecording ? "Preset keys or \(engine.shortcuts.display("addMarker")) add at the live point" : "Start recording to add markers",
                            onAddPreset: { engine.addMarker(preset: $0) },
                            onAddCustom: { engine.addMarker(label: $0, color: $1) },
                            onEdit: { engine.editMarker($0, label: $1, frame: $2) },
                            currentFrame: { engine.liveFrame() },
                            currentFrameTitle: "Use live point",
                            onDelete: { engine.deleteMarker($0) },
                            onCreatePreset: { engine.createPreset(label: $0, color: $1) },
                            onDeletePreset: { engine.deletePreset($0) },
                            onExportPresets: { engine.exportPresets() },
                            onImportPresets: { engine.importPresets() })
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
            CollapsibleSection("Input", key: "input") {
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

            CollapsibleSection("Recording", key: "recording") {
                Picker("Quality", selection: $engine.preset) {
                    ForEach(EncodingPreset.allCases) { preset in
                        Text(preset.title).tag(preset)
                    }
                }
                .disabled(engine.isRecording)
                Picker("Audio channels", selection: $engine.audioChannelCount) {
                    Text("2 (SDI 1–2)").tag(2)
                    Text("4 (SDI 1–4)").tag(4)
                    Text("8 (SDI 1–8)").tag(8)
                }
                .disabled(engine.isRecording)
                Picker("Audio bit depth", selection: $engine.audioBitDepth) {
                    Text("16-bit").tag(16)
                    Text("24-bit").tag(24)
                }
                .pickerStyle(.segmented)
                .disabled(engine.isRecording)
                Toggle("Also record a 1080 copy (4K input only)", isOn: $engine.record1080Copy)
                    .disabled(engine.isRecording)
                Text("Players set to download 1080 get this smaller copy (about a third of the 4K data rate, up to \(engine.smallCopyCeiling / 1_000_000) Mbps). It's kept beside the 4K copy in a \"1080\" folder inside each recording.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Video data rates are for the picture only. Audio adds \(String(format: "%.1f", Double(engine.audioBitrate) / 1_000_000)) Mbps, uncompressed. The meters always show SDI 1–8.")
                    .font(.caption).foregroundStyle(.secondary)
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

            CollapsibleSection("Captions", key: "captions") {
                if LiveCaptioner.isSupported {
                    Picker("Speech is on", selection: $engine.captionChannel) {
                        ForEach(1...8, id: \.self) { channel in
                            Text("SDI channel \(channel)").tag(channel)
                        }
                    }
                    .disabled(engine.isCaptioning)
                    Picker("Language", selection: $engine.captionLanguage) {
                        ForEach(0..<LiveCaptioner.languages.count, id: \.self) { index in
                            Text(LiveCaptioner.languages[index].name).tag(LiveCaptioner.languages[index].id)
                        }
                    }
                    .disabled(engine.isCaptioning)
                    HStack {
                        Button(engine.isCaptioning ? "Stop Captioning" : "Start Captioning") {
                            engine.toggleCaptioning()
                        }
                        .disabled(!engine.isRecording && !engine.isCaptioning)
                        if engine.isCaptioning || engine.liveCaptionCount > 0 {
                            Text("\(engine.liveCaptionCount) captions")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if !engine.captionStatus.isEmpty {
                        Text(engine.captionStatus).font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("Captions are added to the recording in progress as people speak, timed to when the words were said. Players get them within about a second and can edit them. A “Captions start” marker goes where captioning begins. Companion can start and stop captioning; stopping the recording stops it too.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(LiveCaptioner.unsupportedReason)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            CollapsibleSection("Network", key: "network") {
                Text(engine.serverStatus).font(.caption)
                Text("\(engine.connectedPlayers) open connection(s)").font(.caption).foregroundStyle(.secondary)
                if engine.networkClients.isEmpty {
                    Text("No Players connected").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(engine.networkClients) { client in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(client.displayName).font(.caption.bold())
                        Text(String(format: "%d open  ·  %d requests/min  ·  %.1f Mbps", client.openConnections,
                                    client.requestsPerMinute, client.megabitsPerSecond))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }

            CollapsibleSection("Recordings", key: "recordings") {
                if engine.sessions.isEmpty {
                    Text("No recordings yet").foregroundStyle(.secondary)
                }
                ForEach(engine.sessions.prefix(12)) { session in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(session.displayTitle)
                            Text("\(TimeFormat.duration(session.publishedDuration))  ·  \(session.formatName)"
                                 + (session.trimmedAt != nil ? "  ·  trimmed" : "")
                                 + (session.has1080Copy ? "  ·  + 1080" : ""))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !session.isRecording {
                            Button("Trim…") { trimSession = session }
                                .disabled(exportProgress != nil || session.publishedFrames == 0)
                                .help("Keep only the part between two markers and delete the rest")
                            Button("Export…") { export(session) }
                                .disabled(exportProgress != nil)
                        }
                    }
                }
                if let exportProgress {
                    ProgressView(value: exportProgress) { Text("Exporting…").font(.caption) }
                }
                Toggle("After each recording stops, keep only between two markers", isOn: $engine.autoTrimEnabled)
                if engine.autoTrimEnabled {
                    TextField("From marker", text: $engine.autoTrimStartLabel)
                    TextField("Until marker", text: $engine.autoTrimEndLabel)
                    Text("Everything before “\(engine.autoTrimStartLabel)” and after “\(engine.autoTrimEndLabel)” is deleted for good (4K and 1080). If a recording is missing either marker, nothing is deleted.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !exportMessage.isEmpty {
                    Text(exportMessage).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    /// Where "export latest" saves: the folder of the last export, or Movies.
    private var exportFolder: URL {
        if let path = UserDefaults.standard.string(forKey: "exportFolder"),
           FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
    }

    /// The export-latest shortcut: confirm with the recording's name, then export.
    private func exportLatest() {
        let alert = NSAlert()
        guard exportProgress == nil else {
            alert.messageText = "An export is already running."
            _ = alert.runModal()
            return
        }
        guard let session = engine.sessions.first(where: { !$0.isRecording && $0.publishedFrames > 0 }) else {
            alert.messageText = "There's no finished recording to export yet."
            _ = alert.runModal()
            return
        }
        let folder = exportFolder
        alert.messageText = "Export the latest recording?"
        alert.informativeText = "“\(session.displayTitle)”\n\(TimeFormat.duration(session.publishedDuration))  ·  \(session.formatName)\n\nIt will be saved to \(folder.path)."
        alert.addButton(withTitle: "Export")
        alert.addButton(withTitle: "Choose Location…")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            var url = folder.appendingPathComponent("\(session.id).mov")
            var number = 2
            while FileManager.default.fileExists(atPath: url.path) {
                url = folder.appendingPathComponent("\(session.id) \(number).mov")
                number += 1
            }
            export(session, to: url)
        case .alertSecondButtonReturn:
            export(session)
        default:
            break
        }
    }

    /// Exports a recording as one .mov (plus marker files). Without `url`, asks where to save.
    private func export(_ session: SessionInfo, to chosenURL: URL? = nil) {
        let url: URL
        if let chosenURL {
            url = chosenURL
        } else {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.quickTimeMovie]
            panel.nameFieldStringValue = "\(session.id).mov"
            panel.directoryURL = exportFolder
            guard panel.runModal() == .OK, let picked = panel.url else { return }
            url = picked
        }
        UserDefaults.standard.set(url.deletingLastPathComponent().path, forKey: "exportFolder")
        let segments = engine.store.segments(session.id)
        let folder = engine.store.folder(for: session.id)
        exportProgress = 0
        exportMessage = ""
        Task {
            do {
                try await SegmentExporter.export(segments: segments, in: folder, session: session, to: url) { value in
                    DispatchQueue.main.async { exportProgress = value }
                }
                // A trimmed recording's file starts at its first kept segment: list only markers inside
                // it, and place them in the EDL relative to the file's start.
                let firstFrame = segments.first?.startFrame ?? 0
                let lastFrame = segments.last?.endFrame ?? 0
                let markers = engine.store.markers(session.id).filter { $0.frame >= firstFrame && $0.frame < lastFrame }
                let edlMarkers = markers.map { marker -> Marker in
                    var shifted = marker
                    shifted.frame -= firstFrame
                    return shifted
                }
                if !markers.isEmpty {
                    let base = url.deletingPathExtension()
                    let title = base.lastPathComponent
                    try? MarkerExport.csv(markers, session: session)
                        .write(to: base.appendingPathExtension("markers.csv"), atomically: true, encoding: .utf8)
                    try? MarkerExport.resolveEDL(edlMarkers, session: session, title: title)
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

/// The Recorder's Settings window.
struct RecorderSettingsView: View {
    @ObservedObject var engine: RecorderEngine
    @ObservedObject var updater: Updater

    var body: some View {
        TabView {
            ShortcutsSettingsView(store: engine.shortcuts, sections: ["Markers", "Audio monitor", "Recordings"],
                                  note: "Hold the audio monitor key and press 1–8 to mute or unmute that channel.")
                .tabItem { Label("Shortcuts", systemImage: "keyboard") }
            ShortcutsSettingsView(store: engine.shortcuts, sections: [ShortcutStore.presetSection],
                                  note: "Each preset marker can have its own key. Preset keys work while recording. Add, rename or remove presets with Edit Presets… in the Markers panel.")
                .tabItem { Label("Presets", systemImage: "bookmark") }
            UpdateSettingsView(updater: updater)
                .tabItem { Label("Updates", systemImage: "arrow.down.circle") }
        }
        .frame(width: 560, height: 520)
    }
}
