import SwiftUI
import StreamCore

struct HudOverlayView: View {
    @ObservedObject var session: KagamiSession

    private var modeColor: Color {
        if session.telemetry.isLosslessActive {
            return KagamiTheme.mint
        }
        if session.telemetry.activeMode == "HEVC" {
            return KagamiTheme.lavender
        }
        return KagamiTheme.sky
    }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                Circle()
                    .fill(session.isConnected ? modeColor : KagamiTheme.amber)
                    .frame(width: 7, height: 7)
                Text(session.telemetry.activeMode)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(modeColor)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(modeColor.opacity(0.18), in: Capsule())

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
                    .foregroundStyle(KagamiTheme.sky)
            }

            divider

            Button {
                session.toggleLosslessRefinement()
            } label: {
                Text(session.losslessRefinementEnabled ? "无损锐化 ON" : "无损锐化 OFF")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(session.losslessRefinementEnabled ? KagamiTheme.mint : KagamiTheme.textMuted)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (session.losslessRefinementEnabled ? KagamiTheme.mint : Color.white).opacity(0.15),
                        in: Capsule()
                    )
            }
            .buttonStyle(.plain)
            .help("切换静止无损文字锐化 (⌘L)")

            Button {
                session.fpsPointerLock.toggle()
            } label: {
                Text(session.fpsPointerLock ? "FPS 锁鼠" : "自由光标")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(session.fpsPointerLock ? KagamiTheme.amber : KagamiTheme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (session.fpsPointerLock ? KagamiTheme.amber : Color.white).opacity(0.15),
                        in: Capsule()
                    )
            }
            .buttonStyle(.plain)
            .help("切换 FPS 相对鼠标锁定 (⌘G)")

            Button {
                NSApp.keyWindow?.toggleFullScreen(nil)
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(KagamiTheme.textPrimary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)
            .help("切换全屏模式 (⌘F)")

            Button {
                session.showHud = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(KagamiTheme.textSecondary)
                    .padding(4)
            }
            .buttonStyle(.plain)
            .help("隐藏指示条 (⌘I)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color(red: 0.08, green: 0.06, blue: 0.14).opacity(0.90), in: Capsule())
        .overlay(Capsule().strokeBorder(KagamiTheme.borderGradient, lineWidth: 1))
        .shadow(color: .black.opacity(0.55), radius: 12, y: 4)
        .preferredColorScheme(.dark)
    }

    private func metric(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundStyle(KagamiTheme.textPrimary)
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.18))
            .frame(width: 1, height: 11)
    }
}
