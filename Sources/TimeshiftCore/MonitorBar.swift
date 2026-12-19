import SwiftUI
import AppKit

/// Per-channel meters (with held peak dBFS above each) and monitor mute buttons, a monitor on/off button, volume and mono.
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

            HStack(spacing: 2) {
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
                        .fixedSize()
                        .help("Off: odd channels left, even channels right. On: every channel in both ears.")
                    Button("All on") { onAll(true) }
                    Button("All off") { onAll(false) }
                }
                .fixedSize()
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

    /// Highest peak seen recently, held for a couple of seconds.
    @State private var heldPeak: Float = -90
    @State private var heldAt = Date.distantPast
    private static let holdSeconds: TimeInterval = 2

    var body: some View {
        VStack(spacing: 3) {
            Text(PeakText.format(heldPeak))
                .font(.system(size: 9, weight: .semibold).monospacedDigit())
                .foregroundStyle(PeakText.color(heldPeak))
                .frame(width: 32, height: 12)
                .contentShape(Rectangle())
                .onTapGesture { heldPeak = level; heldAt = Date() }
                .help("Peak level in dBFS, held for \(Int(Self.holdSeconds)) seconds. Click to reset.")

            Button(action: action) {
                VStack(spacing: 3) {
                    GeometryReader { geometry in
                        let fraction = Self.fraction(level)
                        let peakFraction = Self.fraction(heldPeak)
                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 2).fill(Color.gray.opacity(0.25))
                            RoundedRectangle(cornerRadius: 2)
                                .fill(Self.color(level))
                                .opacity(muted ? 0.35 : 1)
                                .frame(height: geometry.size.height * fraction)
                            if heldPeak > -60 {
                                Rectangle()
                                    .fill(Self.color(heldPeak))
                                    .frame(height: 2)
                                    .offset(y: -(geometry.size.height * peakFraction - 1))
                            }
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
        .onChange(of: level) { newLevel in
            let now = Date()
            if newLevel >= heldPeak || now.timeIntervalSince(heldAt) > Self.holdSeconds {
                heldPeak = newLevel
                heldAt = now
            }
        }
    }

    private static func fraction(_ level: Float) -> CGFloat {
        CGFloat(max(0, min(1, (level + 60) / 60)))
    }

    private static func color(_ level: Float) -> Color {
        level > -6 ? .red : (level > -18 ? .yellow : .green)
    }
}

/// How a held peak is shown above each meter.
enum PeakText {
    static func format(_ level: Float) -> String {
        if level <= -89.5 { return "-inf" }
        if level >= -0.05 { return "0.0" }
        return String(format: "%.1f", level)
    }

    static func color(_ level: Float) -> Color {
        if level >= -0.1 { return .red }        // at or near full scale: likely clipping
        if level > -6 { return .orange }
        return .secondary
    }
}

/// Shared mute/solo helpers.
public enum MonitorMutes {
    public static func solo(_ muted: [Bool], channel: Int) -> [Bool] {
        let alreadySolo = muted.enumerated().allSatisfy { $0.offset == channel ? !$0.element : $0.element }
        return muted.indices.map { alreadySolo ? false : $0 != channel }
    }
}
