import SwiftUI
import AppKit
import UniformTypeIdentifiers
import TimeshiftCore

/// Caption import/export, output settings, style, and the live editor.
struct CaptionPanel: View {
    @ObservedObject var model: PlayerModel
    @State private var newCaption = ""
    @State private var followPlayhead = true
    @State private var importing = false
    @State private var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Captions").font(.headline)
                Spacer()
                Button("Import SRT…") { importing = true }
                    .disabled(!model.canEdit)
                Button("Export SRT…", action: exportSRT)
                    .disabled(model.captions.isEmpty)
            }
            if !message.isEmpty {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
            if model.folderMode && !model.canEdit {
                Text(model.playingDownloads
                     ? "Captions are read-only on a downloaded copy. Connect to the Recorder to edit them."
                     : "This recording is still in progress, so its captions are read-only here. Connect to the Recorder to edit them.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            outputSection
            styleSection

            HStack(spacing: 6) {
                TextField("New caption at playhead", text: $newCaption)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addCaption)
                Button("Add", action: addCaption)
                    .disabled(newCaption.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .disabled(!model.canEdit)

            HStack {
                Toggle("Follow playhead", isOn: $followPlayhead)
                Spacer()
                Text("Shift all").font(.caption).foregroundStyle(.secondary)
                Button("−½s") { model.shiftCaptions(seconds: -0.5) }
                Button("+½s") { model.shiftCaptions(seconds: 0.5) }
            }
            .controlSize(.small)
            .disabled(model.captions.isEmpty || !model.canEdit)

            captionList
        }
        .sheet(isPresented: $importing) {
            SRTImportSheet(model: model) { result in message = result }
        }
    }

    // MARK: Sections

    private var outputSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Burn captions into the program output", isOn: $model.burnInCaptions)
                Toggle("Send captions as key + fill", isOn: Binding(get: { model.keyOutputEnabled },
                                                                    set: { model.setKeyOutput($0) }))
                if model.keyOutputEnabled {
                    Picker("Key + fill device", selection: $model.keyDeviceID) {
                        Text("Choose…").tag("")
                        ForEach(model.keyCapableDevices, id: \.identifier) { device in
                            Text(device.name + (device.supportsExternalKeying ? "" : "  (no keying)")).tag(device.identifier)
                        }
                    }
                    .disabled(model.outputActive)
                    Text(model.keyStatus.isEmpty
                         ? "Fill and key come out of the device's paired SDI connectors. In the ATEM, key them with Pre Multiplied Key on."
                         : model.keyStatus)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var styleSection: some View {
        DisclosureGroup("Look") {
            VStack(alignment: .leading, spacing: 4) {
                LabeledSlider(title: "Size", value: $model.captionStyle.size, range: 0.6...1.6)
                LabeledSlider(title: "Position", value: $model.captionStyle.position, range: 0.6...0.95)
                LabeledSlider(title: "Box", value: $model.captionStyle.boxOpacity, range: 0...1)
                Button("Reset to classic") { model.captionStyle = CaptionStyle() }
                    .buttonStyle(.link)
            }
            .padding(.top, 4)
        }
    }

    private var captionList: some View {
        ScrollViewReader { proxy in
            List {
                if model.captions.isEmpty {
                    Text("No captions. Import an SRT or add one at the playhead.").foregroundStyle(.secondary)
                }
                ForEach(model.captions) { caption in
                    CaptionRow(model: model, caption: caption, isActive: caption.id == model.activeCaption?.id)
                        .id(caption.id)
                }
            }
            .listStyle(.inset)
            .frame(minHeight: 160)
            .onChange(of: model.activeCaption?.id) { id in
                if followPlayhead, let id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
            }
        }
    }

    // MARK: Actions

    private func addCaption() {
        let text = newCaption.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        model.addCaption(text)
        newCaption = ""
    }

    private func exportSRT() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "srt") ?? .plainText]
        panel.nameFieldStringValue = "\(model.currentSession?.id ?? "Captions").srt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        message = model.exportSRT(to: url)
    }
}

private struct CaptionRow: View {
    @ObservedObject var model: PlayerModel
    let caption: Caption
    let isActive: Bool
    @State private var text = ""
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Button(model.timecode(caption.startFrame)) { model.seek(to: caption.startFrame) }
                    .buttonStyle(.link)
                    .font(.caption.monospacedDigit())
                    .help("Go to this caption")
                Text("→ " + model.timecode(caption.endFrame))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Group {
                Button { model.setCaptionStart(caption) } label: { Image(systemName: "arrow.right.to.line") }
                    .help("Start this caption at the playhead")
                Button { model.setCaptionEnd(caption) } label: { Image(systemName: "arrow.left.to.line") }
                    .help("End this caption at the playhead")
                Button { model.deleteCaption(caption) } label: { Image(systemName: "trash") }
                    .help("Delete")
                }
                .disabled(!model.canEdit)
            }
            .buttonStyle(.borderless)
            TextField("Caption", text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...3)
                .focused($editing)
                .onSubmit(commit)
                .disabled(!model.canEdit)
                .onChange(of: editing) { isEditing in if !isEditing { commit() } }
        }
        .padding(6)
        .background(isActive ? Color.accentColor.opacity(0.18) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6))
        .onAppear { text = caption.text }
        .onChange(of: caption.text) { newValue in if !editing { text = newValue } }
    }

    private func commit() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            text = caption.text
        } else if trimmed != caption.text {
            model.updateCaption(caption, text: trimmed)
        }
    }
}

private struct LabeledSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>

    var body: some View {
        HStack {
            Text(title).frame(width: 60, alignment: .leading)
            Slider(value: $value, in: range)
        }
        .font(.caption)
    }
}

private struct SRTImportSheet: View {
    @ObservedObject var model: PlayerModel
    let onDone: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var fileURL: URL?
    @State private var anchor: PlayerModel.SRTAnchor = .recordingStart
    @State private var timeOfDay = Date()
    @State private var offset = 0.0
    @State private var replace = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Import SRT").font(.title3.bold())
            HStack {
                Button("Choose File…", action: chooseFile)
                Text(fileURL?.lastPathComponent ?? "No file chosen")
                    .foregroundStyle(fileURL == nil ? .secondary : .primary)
                    .lineLimit(1)
            }
            Picker("The SRT's 00:00:00 is", selection: $anchor) {
                Text("The start of the recording").tag(PlayerModel.SRTAnchor.recordingStart)
                Text("The current playhead").tag(PlayerModel.SRTAnchor.playhead)
                Text("A time of day").tag(PlayerModel.SRTAnchor.timeOfDay)
                Text("The “Captions start” marker").tag(PlayerModel.SRTAnchor.captionsStartMarker)
            }
            .pickerStyle(.radioGroup)
            if anchor == .captionsStartMarker {
                Text(model.captionsStartMarker.map {
                    "Lines up with the marker at \(TimeFormat.timecode(frame: $0.frame, nominalFPS: model.currentSession?.nominalFPS ?? 30)). Use this for an SRT that started when the Recorder's captioning did, such as one from Live Captions started on the same Companion button."
                } ?? "This recording has no “Captions start” marker. The Recorder adds one when its captioning starts.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            if anchor == .timeOfDay {
                DatePicker("Time of day", selection: $timeOfDay, displayedComponents: .hourAndMinute)
                Text("For example, the time Live Captions started. Use the shift below for seconds.").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Text("Then shift by")
                TextField("0", value: $offset, format: .number)
                    .frame(width: 70)
                    .textFieldStyle(.roundedBorder)
                Text("seconds (negative = earlier)").foregroundStyle(.secondary)
            }
            Toggle("Replace existing captions", isOn: $replace)
            if replace && !model.captions.isEmpty {
                Text("This removes the \(model.captions.count) captions already on this recording, including any the Recorder is adding live.")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Import") {
                    if let fileURL {
                        onDone(model.importSRT(from: fileURL, anchor: anchor, timeOfDay: timeOfDay,
                                               offsetSeconds: offset, replace: replace))
                    }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(fileURL == nil)
            }
        }
        .padding()
        .frame(width: 460)
        .onAppear {
            if let start = model.currentSession?.startedAt { timeOfDay = start }
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "srt") ?? .plainText, .plainText]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK { fileURL = panel.url }
    }
}

/// Classic lower-third preview of the current caption, drawn over the on-screen preview.
struct CaptionOverlay: View {
    let caption: Caption?
    let style: CaptionStyle

    var body: some View {
        GeometryReader { geometry in
            if let caption {
                let fontSize = geometry.size.height * 0.045 * style.size
                Text(caption.text)
                    .font(.system(size: fontSize, weight: .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, fontSize * 0.45)
                    .padding(.vertical, fontSize * 0.25)
                    .background(Color.black.opacity(style.boxOpacity), in: RoundedRectangle(cornerRadius: fontSize * 0.2))
                    .shadow(color: style.boxOpacity == 0 ? .black : .clear, radius: fontSize * 0.1)
                    .frame(maxWidth: geometry.size.width * 0.8)
                    .fixedSize(horizontal: false, vertical: true)
                    .position(x: geometry.size.width / 2,
                              y: geometry.size.height * style.position - fontSize * 0.9)
            }
        }
        .allowsHitTesting(false)
    }
}
