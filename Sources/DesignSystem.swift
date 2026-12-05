import SwiftUI
import UIKit

// MARK: - Design tokens
//
// Shared by Reel, Orbit and Umbra. Same type, spacing, controls and motion in
// all three; only the accent colour changes. System font only (SF Pro), tabular
// digits for every readout, and no decoration that isn't carrying information.

enum CU {
    enum Palette {
        static let background = Color(red: 0.039, green: 0.039, blue: 0.043)
        static let surface = Color.white.opacity(0.07)
        static let surfaceStrong = Color.white.opacity(0.12)
        static let hairline = Color.white.opacity(0.10)

        static let textPrimary = Color.white
        static let textSecondary = Color.white.opacity(0.62)
        static let textTertiary = Color.white.opacity(0.38)

        // iOS system-colour family so the apps sit naturally next to Apple's Camera.
        static let record = Color(red: 1.00, green: 0.23, blue: 0.19)
        static let success = Color(red: 0.20, green: 0.78, blue: 0.35)
        static let warning = Color(red: 1.00, green: 0.80, blue: 0.00)

        // One accent per app.
        static let cinema = Color(red: 1.00, green: 0.80, blue: 0.00)   // Reel
        static let sphere = Color(red: 0.39, green: 0.82, blue: 1.00)   // Orbit
        static let stealth = Color(red: 0.92, green: 0.92, blue: 0.94)  // Umbra
    }

    enum Radius {
        static let card: CGFloat = 16
        static let control: CGFloat = 12
    }

    enum Metrics {
        /// Apple HIG minimum comfortable tap size.
        static let minTap: CGFloat = 44
    }
}

// MARK: - Per-app accent (environment)

private struct CUAccentKey: EnvironmentKey {
    static let defaultValue: Color = CU.Palette.cinema
}

extension EnvironmentValues {
    var cuAccent: Color {
        get { self[CUAccentKey.self] }
        set { self[CUAccentKey.self] = newValue }
    }
}

extension View {
    /// Sets the accent colour used by chips, mode switches and tint inside this view tree.
    func toolAccent(_ color: Color) -> some View {
        self.environment(\.cuAccent, color).tint(color)
    }

    /// Dark frosted glass. Stays readable over bright skies and snow.
    func cuGlass<S: Shape>(_ shape: S) -> some View {
        self
            .background(Color.black.opacity(0.32), in: shape)
            .background(.ultraThinMaterial, in: shape)
            .overlay(shape.stroke(CU.Palette.hairline, lineWidth: 0.5))
    }

    /// Dark grouped-form look for settings sheets.
    func cuFormStyle() -> some View {
        self
            .scrollContentBackground(.hidden)
            .background(CU.Palette.background.ignoresSafeArea())
    }
}

// MARK: - Haptics

enum CUHaptics {
    static func tap() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    static func press() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    static func success() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    static func warning() {
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }
}

// MARK: - Chip

struct Chip: View {
    let text: String
    var active = false
    @Environment(\.cuAccent) private var accent

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .medium))
            .monospacedDigit()
            .tracking(0.3)
            .lineLimit(1)
            .foregroundColor(active ? .black : .white)
            .padding(.horizontal, 11)
            .frame(minHeight: 30)
            .background(
                active ? AnyShapeStyle(accent) : AnyShapeStyle(Color.black.opacity(0.38)),
                in: Capsule()
            )
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule().stroke(active ? Color.clear : CU.Palette.hairline, lineWidth: 0.5)
            )
            .contentShape(Capsule())
    }
}

// MARK: - Round icon button (HUD)

struct CUIconButton: View {
    let systemName: String
    let label: String
    var dimmed = false
    let action: () -> Void

    var body: some View {
        Button {
            CUHaptics.tap()
            action()
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(.white)
                .frame(width: 36, height: 36)
                .cuGlass(Circle())
                .frame(width: CU.Metrics.minTap, height: CU.Metrics.minTap)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(dimmed ? 0.35 : 1)
        .accessibilityLabel(label)
    }
}

/// Close button. Only shown if a screen is presented from somewhere else.
struct HubButton: View {
    let action: () -> Void

    var body: some View {
        CUIconButton(systemName: "xmark", label: "Close", action: action)
    }
}

// MARK: - Mode switch (VIDEO | PHOTO ...)

struct CUModeSwitch: View {
    let titles: [String]
    @Binding var selection: Int
    var disabled = false
    @Environment(\.cuAccent) private var accent

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(titles.enumerated()), id: \.offset) { idx, title in
                Button {
                    guard selection != idx else { return }
                    CUHaptics.tap()
                    withAnimation(.easeOut(duration: 0.18)) { selection = idx }
                } label: {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .tracking(0.6)
                        .foregroundColor(selection == idx ? accent : .white.opacity(0.72))
                        .frame(minWidth: 64, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == idx ? .isSelected : [])
            }
        }
        .padding(.horizontal, 6)
        .cuGlass(Capsule())
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
    }
}

// MARK: - Shutter / record button

struct CUShutterButton: View {
    let isVideo: Bool
    var isRecording = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .stroke(Color.white, lineWidth: 3)
                    .frame(width: 74, height: 74)

                if isVideo {
                    RoundedRectangle(cornerRadius: isRecording ? 7 : 30, style: .continuous)
                        .fill(CU.Palette.record)
                        .frame(width: isRecording ? 28 : 62, height: isRecording ? 28 : 62)
                } else {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 62, height: 62)
                }
            }
            .frame(width: 90, height: 84)
            .contentShape(Circle())
            .animation(.spring(response: 0.26, dampingFraction: 0.82), value: isRecording)
        }
        .buttonStyle(CUShutterPressStyle())
        .accessibilityLabel(isVideo ? (isRecording ? "Stop recording" : "Start recording") : "Take photo")
    }
}

private struct CUShutterPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

// MARK: - Recording badge

struct CURecordingBadge: View {
    let seconds: Int
    @State private var pulse = false

    private var text: String {
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        let s = seconds % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(Color.white)
                .frame(width: 7, height: 7)
                .opacity(pulse ? 0.3 : 1)
            Text(text)
                .font(.system(size: 13, weight: .semibold))
                .monospacedDigit()
                .foregroundColor(.white)
        }
        .padding(.horizontal, 11)
        .frame(minHeight: 30)
        .background(CU.Palette.record, in: Capsule())
        .onAppear {
            withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
        .accessibilityLabel("Recording, \(text)")
    }
}

// MARK: - Toast

struct CUToast: View {
    let message: String
    var systemImage: String? = nil

    var body: some View {
        HStack(spacing: 8) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .medium))
            }
            Text(message)
                .font(.system(size: 14))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundColor(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .cuGlass(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, 24)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Permission card

struct CUPermissionCard: View {
    var title = "Camera access is off"
    var message = "Turn on camera access in Settings to use this app. Nothing leaves your iPhone."

    var body: some View {
        VStack(spacing: 12) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(.white)
            Text(message)
                .font(.system(size: 14))
                .foregroundColor(CU.Palette.textSecondary)
                .multilineTextAlignment(.center)
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            } label: {
                Text("Open Settings")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 22)
                    .frame(minHeight: CU.Metrics.minTap)
                    .background(Color.white, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
        }
        .padding(24)
        .frame(maxWidth: 320)
        .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(CU.Palette.hairline, lineWidth: 0.5))
    }
}

// MARK: - Logarithmic slider mapping (ISO / shutter feel natural in stops)

enum CULogScale {
    static func position(of value: Double, min lo: Double, max hi: Double) -> Double {
        let a = Foundation.log(Swift.max(lo, 1e-9))
        let b = Foundation.log(Swift.max(hi, lo * 1.0001))
        guard b > a else { return 0 }
        let v = Foundation.log(Swift.min(Swift.max(value, lo), hi))
        return Swift.min(1, Swift.max(0, (v - a) / (b - a)))
    }

    static func value(at position: Double, min lo: Double, max hi: Double) -> Double {
        let a = Foundation.log(Swift.max(lo, 1e-9))
        let b = Foundation.log(Swift.max(hi, lo * 1.0001))
        let p = Swift.min(1, Swift.max(0, position))
        return Foundation.exp(a + (b - a) * p)
    }
}
