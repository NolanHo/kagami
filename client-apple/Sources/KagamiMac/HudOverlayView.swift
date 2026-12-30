import SwiftUI
import StreamCore

struct HudOverlayView: View {
    @ObservedObject var session: KagamiSession

    private var modeColor: Color {
        if session.telemetry.isLosslessActive {
            return Color(red: 0.35, green: 0.92, blue: 0.62)
        }
        if session.telemetry.activeMode == "HEVC" {
            return Color(red: 0.78, green: 0.62, blue: 1.0)
        }
        return Color(red: 0.45, green: 0.78, blue: 1.0)
    }

    var body: some View {
        HStack(spacing: 9) {
            HStack(spacing: 5) {
                Circle()
                    .fill(session.isConnected ? modeColor : .orange)
                    .frame(width: 7, height: 7)
                Text(session.telemetry.activeMode)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(modeColor)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(modeColor.opacity(0.14), in: Capsule())

            metric(String(format: "%.0f fps", session.telemetry.fps))
            divider
            metric(String(format: "%.1f Mbps", session.telemetry.bitrateMbps))
            divider
            metric(String(format: "RTT %.1fms", session.telemetry.rttMs))
            divider
            metric(String(format: "Dec %.1fms", session.telemetry.clientDecodeMs))

            if session.telemetry.audioEnabled {
                divider
                Image(systemName: "speaker.wave.2.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(Color(red: 0.65, green: 0.85, blue: 1.0))
            }

            divider

            Button {
                session.toggleLosslessRefinement()
            } label: {
                Text(session.losslessRefinementEnabled ? "Sharpen ON" : "Sharpen OFF")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(session.losslessRefinementEnabled ? .green : .secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        (session.losslessRefinementEnabled ? Color.green : Color.gray).opacity(0.18),
                        in: Capsule()
                    )
            }
            .buttonStyle(.plain)
            .help("Toggle Progressive Lossless Text Sharpening (⌘L)")

            Button {
                session.fpsPointerLock.toggle()
            } label: {
                Text(session.fpsPointerLock ? "FPS Lock" : "Free Mouse")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(session.fpsPointerLock ? .orange : .secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        (session.fpsPointerLock ? Color.orange : Color.gray).opacity(0.18),
                        in: Capsule()
                    )
            }
            .buttonStyle(.plain)
            .help("Toggle FPS Relative Pointer Lock for 3D games like L4D2 (⌘G)")

            Button {
                session.detachToLibrary()
            } label: {
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.85))
            }
            .buttonStyle(.plain)
            .help("Return to Library (keeps game running in background)")

            Button {
                session.stopRemoteApp()
            } label: {
                Image(systemName: "stop.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.red.opacity(0.85))
            }
            .buttonStyle(.plain)
            .help("Stop remote game & return to Library")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.15), lineWidth: 0.7))
        .shadow(color: .black.opacity(0.4), radius: 10, y: 4)
    }

    private func metric(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(.primary.opacity(0.92))
    }

    private var divider: some View {
        Rectangle()
            .fill(.white.opacity(0.18))
            .frame(width: 1, height: 11)
    }
}
