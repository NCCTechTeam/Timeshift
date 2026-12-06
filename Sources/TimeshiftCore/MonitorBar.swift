import SwiftUI
import AppKit

/// Per-channel meters with monitor mute buttons, a monitor on/off button, volume and mono.
/// Muting only affects what you hear on this Mac.
public struct MonitorBar: View {
    let levels: [Float]
    let muted: [Bool]
    @Binding var enabled: Bool
    @Binding var mono: Bool
    @Binding var volume: Double
    let note: String
    let onToggle: (Int) -> Void
    let onSolo: (Int) -> Void
    let onAll: (Bool) -> Void

    public init(levels: [Float], muted: [Bool], enabled: Binding<Bool>, mono: Binding<Bool>, volume: Binding<Double>,
                note: String, onToggle: @escaping (Int) -> Void, onSolo: @escaping (Int) -> Void,
                onAll: @escaping (Bool) -> Void) {
        self.levels = levels
        self.muted = muted
        self._enabled = enabled
        self._mono = mono
        self._volume = volume
        self.note = note
        self.onToggle = onToggle
        self.onSolo = onSolo
        self.onAll = onAll
    }

    public var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Toggle(isOn: $enabled) {
                Label("Monitor", systemImage: enabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
            }
            .toggleStyle(.button)
            .help("Play the audio on this Mac's sound output. \(note)")

            HStack(spacing: 6) {
                ForEach(0..<levels.count, id: \.self) { channel in
                    ChannelStrip(channel: channel, level: levels[channel],
                                 muted: (channel < muted.count && muted[channel]) || !enabled) {
                        if NSEvent.modifierFlags.contains(.option) { onSolo(channel) } else { onToggle(channel) }
                    }
                }
            }
            .help("Click a channel to mute or unmute it in the monitor. Option-click to hear only that channel.")

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "speaker.fill").font(.caption)
                    Slider(value: $volume, in: 0...1).frame(width: 110)
                    Image(systemName: "speaker.wave.3.fill").font(.caption)
                }
                HStack(spacing: 8) {
                    Toggle("Mono", isOn: $mono)
                        .help("Off: odd channels left, even channels right. On: every channel in both ears.")
                    Button("All on") { onAll(true) }
                    Button("All off") { onAll(false) }
                }
                .controlSize(.small)
            }
            .disabled(!enabled)
            Spacer(minLength: 0)
        }
    }
}

private struct ChannelStrip: View {
    let channel: Int
    let level: Float
    let muted: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                GeometryReader { geometry in
                    let fraction = CGFloat(max(0, min(1, (level + 60) / 60)))
                    ZStack(alignment: .bottom) {
                        RoundedRectangle(cornerRadius: 2).fill(Color.gray.opacity(0.25))
                        RoundedRectangle(cornerRadius: 2)
                            .fill(level > -6 ? Color.red : (level > -18 ? Color.yellow : Color.green))
                            .opacity(muted ? 0.35 : 1)
                            .frame(height: geometry.size.height * fraction)
                    }
                }
                .frame(width: 14, height: 44)
                Text("\(channel + 1)")
                    .font(.caption2.monospacedDigit().bold())
                    .frame(width: 22, height: 16)
                    .background(muted ? Color.gray.opacity(0.3) : Color.accentColor,
                                in: RoundedRectangle(cornerRadius: 3))
                    .foregroundStyle(muted ? Color.secondary : Color.white)
            }
        }
        .buttonStyle(.plain)
    }
}

/// Shared mute/solo helpers.
public enum MonitorMutes {
    public static func solo(_ muted: [Bool], channel: Int) -> [Bool] {
        let alreadySolo = muted.enumerated().allSatisfy { $0.offset == channel ? !$0.element : $0.element }
        return muted.indices.map { alreadySolo ? false : $0 != channel }
    }
}
