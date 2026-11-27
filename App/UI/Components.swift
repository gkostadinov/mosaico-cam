import SwiftUI

/// UI preferences that aren't part of the picture (per user, not per camera).
enum UIKeys {
    static let inspectorTab = "ui.inspectorTab"
    static let showInspector = "ui.showInspector"
    static let showPerformance = "ui.showPerformance"
    static let setupDone = "ui.setupDone"
}

enum InspectorTab: String, CaseIterable, Identifiable {
    case picture, enhance, voice, output
    var id: String { rawValue }
    var title: String {
        switch self {
        case .picture: "Picture"
        case .enhance: "Enhance"
        case .voice: "Voice"
        case .output: "Output"
        }
    }
    var symbol: String {
        switch self {
        case .picture: "camera.filters"
        case .enhance: "wand.and.stars"
        case .voice: "waveform"
        case .output: "dot.radiowaves.left.and.right"
        }
    }
}

/// A slider with an icon, its label and value; double-click the value to reset.
struct LabeledSlider: View {
    let title: String
    let symbol: String?
    @Binding var value: Double
    let range: ClosedRange<Double>
    let neutral: Double
    let format: String

    init(_ title: String, symbol: String? = nil, value: Binding<Double>, range: ClosedRange<Double>, neutral: Double? = nil,
         format: String = "%.2f") {
        self.title = title
        self.symbol = symbol
        _value = value
        self.range = range
        self.neutral = neutral ?? range.lowerBound
        self.format = format
    }

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if let symbol {
                    Label(title, systemImage: symbol)
                } else {
                    Text(title)
                }
            }
            .frame(width: 112, alignment: .leading)
            Slider(value: $value, in: range)
                .controlSize(.small)
            Text(range == 0...1 && format == "%.2f" ? "\(Int((value * 100).rounded()))%" : String(format: format, value))
                .font(.caption.monospacedDigit())
                .foregroundStyle(abs(value - neutral) < 0.0001 ? .tertiary : .secondary)
                .frame(width: 46, alignment: .trailing)
                .onTapGesture(count: 2) { withAnimation(.snappy) { value = neutral } }
                .help("Double-click to reset")
        }
    }
}

/// A level bar from −60 to 0 dBFS: green, yellow from −12, red from −3.
struct LevelBar: View {
    let level: Float
    var height: CGFloat = 6

    var body: some View {
        GeometryReader { geometry in
            let fraction = CGFloat(max(0, min(1, (level + 60) / 60)))
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(LinearGradient(colors: [.green, level > -12 ? .yellow : .green, level > -3 ? .red : .green],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(height, geometry.size.width * fraction))
                    .opacity(fraction > 0 ? 1 : 0)
            }
        }
        .frame(height: height)
        .animation(.linear(duration: 0.1), value: level)
    }
}

struct LevelMeter: View {
    let title: String
    let symbol: String
    let level: Float

    var body: some View {
        HStack(spacing: 8) {
            Label(title, systemImage: symbol).frame(width: 112, alignment: .leading)
            LevelBar(level: level)
            Text(level <= -119 ? "—" : String(format: "%.0f dB", level))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 46, alignment: .trailing)
        }
    }
}

/// A coloured dot with a short status text.
struct StatusDot: View {
    enum Tone { case good, waiting, problem, off }
    let tone: Tone
    let text: String

    var color: Color {
        switch tone {
        case .good: .green
        case .waiting: .yellow
        case .problem: .orange
        case .off: .secondary
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
                .shadow(color: color.opacity(tone == .good ? 0.8 : 0), radius: 3)
            Text(text).lineLimit(1)
        }
    }
}

/// A look preset's swatch: a small gradient that hints at the look.
struct LookSwatch: View {
    let preset: LookPreset
    let selected: Bool

    private var colors: [Color] {
        switch preset {
        case .none: [Color(red: 0.93, green: 0.80, blue: 0.70), Color(red: 0.45, green: 0.62, blue: 0.80)]
        case .vivid: [Color(red: 1, green: 0.35, blue: 0.45), Color(red: 0.25, green: 0.55, blue: 1)]
        case .warm: [Color(red: 1, green: 0.72, blue: 0.40), Color(red: 0.85, green: 0.45, blue: 0.30)]
        case .cool: [Color(red: 0.60, green: 0.82, blue: 1), Color(red: 0.25, green: 0.40, blue: 0.75)]
        case .cinematic: [Color(red: 0.98, green: 0.62, blue: 0.35), Color(red: 0.10, green: 0.38, blue: 0.45)]
        case .fade: [Color(red: 0.86, green: 0.82, blue: 0.78), Color(red: 0.62, green: 0.66, blue: 0.70)]
        case .mono: [Color(white: 0.85), Color(white: 0.35)]
        case .noir: [Color(white: 0.95), Color(white: 0.05)]
        case .chrome: [Color(red: 0.95, green: 0.88, blue: 0.55), Color(red: 0.20, green: 0.45, blue: 0.70)]
        case .instant: [Color(red: 0.98, green: 0.90, blue: 0.75), Color(red: 0.55, green: 0.70, blue: 0.62)]
        case .sepia: [Color(red: 0.90, green: 0.78, blue: 0.58), Color(red: 0.45, green: 0.30, blue: 0.18)]
        case .dramatic: [Color(red: 0.55, green: 0.45, blue: 0.40), Color(red: 0.08, green: 0.08, blue: 0.12)]
        }
    }

    var body: some View {
        VStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay {
                    Image(systemName: "person.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(.black.opacity(0.28))
                        .offset(y: 4)
                }
                .frame(height: 42)
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(selected ? Color.accentColor : .primary.opacity(0.08), lineWidth: selected ? 2.5 : 1)
                }
            Text(preset.title)
                .font(.caption)
                .foregroundStyle(selected ? .primary : .secondary)
                .lineLimit(1)
        }
        .contentShape(Rectangle())
    }
}

/// A round button on the preview's floating bar.
struct StageButton: View {
    let symbol: String
    let help: String
    var active = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 34, height: 34)
                .foregroundStyle(active ? Color.accentColor : .primary)
                .background(active ? Color.accentColor.opacity(0.18) : .clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}
