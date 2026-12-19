import Foundation
import SwiftUI
import AppKit
import IOKit

/// Identifies this Mac (the same for the Recorder and the Player on one computer).
public enum MachineIdentity {
    public static let id: String = {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        defer { IOObjectRelease(service) }
        if service != 0,
           let value = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String {
            return value
        }
        // Fallback: a random ID kept for this app.
        if let saved = UserDefaults.standard.string(forKey: "machineID") { return saved }
        let made = UUID().uuidString
        UserDefaults.standard.set(made, forKey: "machineID")
        return made
    }()

    public static let name: String = Host.current().localizedName ?? "Mac"
}

/// A cue marker on a recording. Stored by the Recorder and shared with every Player.
public struct Marker: Codable, Identifiable, Hashable {
    public var id: String
    public var frame: Int
    public var label: String
    public var color: String
    public var author: String
    /// The Mac that added the marker (nil for markers from Companion). Only that Mac can rename it.
    public var authorID: String?
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: String = UUID().uuidString, frame: Int, label: String, color: String, author: String,
                authorID: String? = nil, createdAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id
        self.frame = frame
        self.label = label
        self.color = color
        self.author = author
        self.authorID = authorID
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// A one-click marker button.
public struct MarkerPreset: Codable, Identifiable, Hashable {
    public var id: String
    public var label: String
    public var color: String

    public init(id: String = UUID().uuidString, label: String, color: String) {
        self.id = id
        self.label = label
        self.color = color
    }

    public static let defaults: [MarkerPreset] = [
        MarkerPreset(label: "Walk-in", color: "green"),
        MarkerPreset(label: "Song", color: "purple"),
        MarkerPreset(label: "Announcements", color: "yellow"),
        MarkerPreset(label: "Sermon start", color: "blue"),
        MarkerPreset(label: "Worship", color: "orange"),
        MarkerPreset(label: "Issue", color: "red"),
        MarkerPreset(label: "Sermon end", color: "blue"),
    ]
}

public enum MarkerColor {
    public static let all = ["red", "orange", "yellow", "green", "blue", "purple", "gray"]

    public static func color(_ name: String) -> Color {
        switch name.lowercased() {
        case "red": return .red
        case "orange": return .orange
        case "yellow": return .yellow
        case "green": return .green
        case "purple": return .purple
        case "gray": return Color(white: 0.35)
        default: return .blue
        }
    }

    public static func normalized(_ name: String?) -> String {
        guard let name = name?.lowercased(), all.contains(name) else { return "blue" }
        return name
    }

    /// DaVinci Resolve's marker color names.
    static func resolveName(_ name: String) -> String {
        switch name.lowercased() {
        case "red": return "ResolveColorRed"
        case "orange": return "ResolveColorSand"
        case "yellow": return "ResolveColorYellow"
        case "green": return "ResolveColorGreen"
        case "purple": return "ResolveColorPurple"
        case "gray": return "ResolveColorCocoa"   // Resolve has no gray; Cocoa is the darkest
        default: return "ResolveColorBlue"
        }
    }
}

/// Marker files written next to an exported recording.
public enum MarkerExport {
    /// Spreadsheet-friendly list.
    public static func csv(_ markers: [Marker], session: SessionInfo) -> String {
        var lines = ["Timecode,Time of day,Label,Added by"]
        for marker in markers.sorted(by: { $0.frame < $1.frame }) {
            let fields = [
                TimeFormat.timecode(frame: marker.frame, nominalFPS: session.nominalFPS),
                TimeFormat.clock(session.wallClock(forFrame: marker.frame)),
                marker.label,
                marker.author,
            ].map { field -> String in
                // A leading = + - @ would make a spreadsheet run the label as a formula.
                let safe = field.first.map { "=+-@".contains($0) } == true ? "'" + field : field
                return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            lines.append(fields.joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// EDL that DaVinci Resolve imports as timeline markers
    /// (Timeline > Import > Timeline Markers from EDL).
    public static func resolveEDL(_ markers: [Marker], session: SessionInfo, title: String) -> String {
        var lines = ["TITLE: \(title)", "FCM: NON-DROP FRAME", ""]
        for (number, marker) in markers.sorted(by: { $0.frame < $1.frame }).enumerated() {
            let start = TimeFormat.timecode(frame: marker.frame, nominalFPS: session.nominalFPS)
            let end = TimeFormat.timecode(frame: marker.frame + 1, nominalFPS: session.nominalFPS)
            let label = marker.label.replacingOccurrences(of: "|", with: "/")
                .components(separatedBy: .newlines).joined(separator: " ")
            lines.append(String(format: "%03d", number + 1) + "  001      V     C        \(start) \(end) \(start) \(end)  ")
            lines.append(" |C:\(MarkerColor.resolveName(marker.color)) |M:\(label) |D:1")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Shared marker panel UI

/// Preset buttons, free-text entry and the marker list. Used by both apps.
public struct MarkerPanel: View {
    let markers: [Marker]
    let presets: [MarkerPreset]
    let nominalFPS: Int
    let session: SessionInfo?
    let canAdd: Bool
    let canDelete: Bool
    let canEdit: (Marker) -> Bool
    let addHint: String
    let onAddPreset: (MarkerPreset) -> Void
    let onAddCustom: (String, String) -> Void
    let onEdit: (Marker, String, Int) -> Void
    let currentFrame: (() -> Int?)?
    let currentFrameTitle: String
    /// When set (the Player's playhead), each marker shows how far ahead (+) or behind (−) it is.
    let referenceFrame: Int?
    let onDelete: (Marker) -> Void
    let onJump: ((Marker) -> Void)?
    let onCreatePreset: (String, String) -> Void
    let onDeletePreset: (MarkerPreset) -> Void
    let onExportPresets: (() -> Void)?
    let onImportPresets: (() -> Void)?

    @State private var customLabel = ""
    @State private var customColor = "blue"
    @State private var editingPresets = false
    @State private var editing: Marker?

    public init(markers: [Marker], presets: [MarkerPreset], nominalFPS: Int, session: SessionInfo?,
                canAdd: Bool, canDelete: Bool = true, canEdit: @escaping (Marker) -> Bool = { _ in true },
                addHint: String,
                onAddPreset: @escaping (MarkerPreset) -> Void,
                onAddCustom: @escaping (String, String) -> Void,
                onEdit: @escaping (Marker, String, Int) -> Void,
                currentFrame: (() -> Int?)? = nil,
                currentFrameTitle: String = "Use playhead",
                referenceFrame: Int? = nil,
                onDelete: @escaping (Marker) -> Void,
                onJump: ((Marker) -> Void)? = nil,
                onCreatePreset: @escaping (String, String) -> Void,
                onDeletePreset: @escaping (MarkerPreset) -> Void,
                onExportPresets: (() -> Void)? = nil,
                onImportPresets: (() -> Void)? = nil) {
        self.markers = markers
        self.presets = presets
        self.nominalFPS = nominalFPS
        self.session = session
        self.canAdd = canAdd
        self.canDelete = canDelete
        self.canEdit = canEdit
        self.addHint = addHint
        self.onAddPreset = onAddPreset
        self.onAddCustom = onAddCustom
        self.onEdit = onEdit
        self.currentFrame = currentFrame
        self.currentFrameTitle = currentFrameTitle
        self.referenceFrame = referenceFrame
        self.onDelete = onDelete
        self.onJump = onJump
        self.onCreatePreset = onCreatePreset
        self.onDeletePreset = onDeletePreset
        self.onExportPresets = onExportPresets
        self.onImportPresets = onImportPresets
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Markers").font(.headline)
                Text(addHint).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Edit Presets…") { editingPresets = true }
                    .buttonStyle(.link)
            }

            FlowButtons(presets: presets, enabled: canAdd, onTap: onAddPreset)

            HStack(spacing: 6) {
                TextField("Custom marker", text: $customLabel)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addCustom)
                ColorDots(selection: $customColor)
                Button("Add", action: addCustom)
                    .disabled(!canAdd || customLabel.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            List {
                if markers.isEmpty {
                    Text("No markers yet").foregroundStyle(.secondary)
                }
                ForEach(markers.sorted(by: { $0.frame > $1.frame })) { marker in
                    HStack(spacing: 8) {
                        if let onJump {
                            Button { onJump(marker) } label: { Image(systemName: "arrow.right.circle") }
                                .buttonStyle(.borderless)
                                .help("Go to this marker")
                        }
                        Button {
                            editing = marker
                        } label: { Image(systemName: "pencil") }
                            .buttonStyle(.borderless)
                            .help(canEdit(marker) ? "Edit the name or time" : "Only the computer that added this marker can edit it")
                            .disabled(!canEdit(marker))
                        Circle().fill(MarkerColor.color(marker.color)).frame(width: 10, height: 10)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(marker.label).lineLimit(1)
                            // Times on one line (never cut off), who added it on the next.
                            Text(times(for: marker)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                .lineLimit(1).fixedSize()
                            Text(marker.author).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if let referenceFrame {
                            let offset = marker.frame - referenceFrame
                            Text(TimeFormat.signedTimecode(frames: offset, nominalFPS: nominalFPS))
                                .font(.callout.monospacedDigit())
                                .fixedSize()
                                .foregroundStyle(offset > 0 ? Color.green : (offset < 0 ? Color.secondary : Color.accentColor))
                                .help(offset > 0 ? "Time until this marker" : "Time since this marker")
                        }
                        if canDelete {
                            Button { onDelete(marker) } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                                .help("Delete")
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { onJump?(marker) }
                }
            }
            .listStyle(.inset)
            .frame(minHeight: 120)
        }
        .sheet(isPresented: $editingPresets) {
            PresetEditor(presets: presets, onCreate: onCreatePreset, onDelete: onDeletePreset,
                         onExport: onExportPresets, onImport: onImportPresets)
        }
        .sheet(item: $editing) { marker in
            MarkerEditor(marker: marker, session: session, nominalFPS: nominalFPS,
                         currentFrame: currentFrame, currentFrameTitle: currentFrameTitle) { label, frame in
                onEdit(marker, label, frame)
            }
        }
    }

    private func addCustom() {
        let label = customLabel.trimmingCharacters(in: .whitespaces)
        guard canAdd, !label.isEmpty else { return }
        onAddCustom(label, customColor)
        customLabel = ""
    }

    private func times(for marker: Marker) -> String {
        var parts = [TimeFormat.timecode(frame: marker.frame, nominalFPS: nominalFPS)]
        if let session { parts.append(TimeFormat.clock(session.wallClock(forFrame: marker.frame))) }
        return parts.joined(separator: "  ·  ")
    }

}

/// Edits a marker's name and cue time.
private struct MarkerEditor: View {
    let marker: Marker
    let session: SessionInfo?
    let nominalFPS: Int
    let currentFrame: (() -> Int?)?
    let currentFrameTitle: String
    let onSave: (String, Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var label = ""
    @State private var timeText = ""
    @State private var problem = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit Marker").font(.title3.bold())
            TextField("Name", text: $label)
                .textFieldStyle(.roundedBorder)
            HStack {
                TextField("Time", text: $timeText)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospacedDigit())
                    .frame(width: 160)
                if let currentFrame {
                    Button(currentFrameTitle) {
                        if let frame = currentFrame() {
                            timeText = TimeFormat.timecode(frame: frame, nominalFPS: nominalFPS)
                        }
                    }
                }
            }
            Text("Type a timecode like 0:01:23:12, a time like 1:23:45 or 1:23.12 (frames after the period), or a time of day like 10:15 AM.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !problem.isEmpty {
                Text(problem).font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(label.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding()
        .frame(width: 420)
        .onAppear {
            label = marker.label
            timeText = TimeFormat.timecode(frame: marker.frame, nominalFPS: nominalFPS)
        }
    }

    private func save() {
        let name = label.trimmingCharacters(in: .whitespaces)
        var frame = marker.frame
        let typed = timeText.trimmingCharacters(in: .whitespaces)
        if typed != TimeFormat.timecode(frame: marker.frame, nominalFPS: nominalFPS) {
            guard let session, let parsed = TimeInput.frame(from: typed, session: session) else {
                problem = "That time isn't valid. Try something like 0:01:23:12 or 1:23.12."
                return
            }
            frame = parsed
        }
        onSave(name, frame)
        dismiss()
    }
}

private struct FlowButtons: View {
    let presets: [MarkerPreset]
    let enabled: Bool
    let onTap: (MarkerPreset) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(Array(presets.enumerated()), id: \.element.id) { index, preset in
                Button { onTap(preset) } label: {
                    HStack(spacing: 4) {
                        if index < 9 { Text("\(index + 1)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary) }
                        Text(preset.label).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                }
                .tint(MarkerColor.color(preset.color))
                .buttonStyle(.borderedProminent)
                .disabled(!enabled)
                .help(index < 9 ? "Shortcut: \(index + 1)" : "")
            }
        }
    }
}

private struct ColorDots: View {
    @Binding var selection: String

    var body: some View {
        HStack(spacing: 3) {
            ForEach(MarkerColor.all, id: \.self) { name in
                Circle()
                    .fill(MarkerColor.color(name))
                    .frame(width: 14, height: 14)
                    .overlay(Circle().stroke(Color.primary, lineWidth: selection == name ? 2 : 0))
                    .onTapGesture { selection = name }
            }
        }
    }
}

private struct PresetEditor: View {
    let presets: [MarkerPreset]
    let onCreate: (String, String) -> Void
    let onDelete: (MarkerPreset) -> Void
    let onExport: (() -> Void)?
    let onImport: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var label = ""
    @State private var color = "blue"

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Marker Presets").font(.title3.bold())
            Text("Presets are shared by the Recorder and every Player. Keys 1–9 trigger the first nine.")
                .font(.caption).foregroundStyle(.secondary)
            List {
                ForEach(presets) { preset in
                    HStack {
                        Circle().fill(MarkerColor.color(preset.color)).frame(width: 10, height: 10)
                        Text(preset.label)
                        Spacer()
                        Button { onDelete(preset) } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                    }
                }
            }
            .frame(minHeight: 200)
            HStack {
                TextField("New preset", text: $label)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(add)
                ColorDots(selection: $color)
                Button("Add", action: add)
                    .disabled(label.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            HStack {
                if let onExport { Button("Export…", action: onExport).help("Save these presets to a file (for a backup or another Recorder)") }
                if let onImport { Button("Import…", action: onImport).help("Add presets from a file") }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 420, height: 420)
    }

    private func add() {
        let trimmed = label.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        onCreate(trimmed, color)
        label = ""
    }
}

// MARK: - Layout

/// A Form section whose contents can be collapsed by clicking its header. Remembers its state.
public struct CollapsibleSection<Content: View>: View {
    private let title: String
    @AppStorage private var expanded: Bool
    private let content: Content

    public init(_ title: String, key: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self._expanded = AppStorage(wrappedValue: true, "section.expanded.\(key)")
        self.content = content()
    }

    public var body: some View {
        // The disclosure row sits inside the section's box, so a collapsed section keeps its box
        // and title instead of turning into a faint header.
        Section {
            DisclosureGroup(isExpanded: $expanded) {
                content
            } label: {
                Text(title)
                    .font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() } }
            }
        }
    }
}
