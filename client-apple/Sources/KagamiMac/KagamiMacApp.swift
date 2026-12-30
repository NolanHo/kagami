import AppKit
import SwiftUI
import StreamCore

struct CliArgs {
    var host: String?
    var port: UInt16 = 48910
    var fingerprint: String?
    var launchAppId: String?
    var codec: String = "hevc"
    var width: UInt16 = 1280
    var height: UInt16 = 720
    var smokeSeconds: Double?

    static func parse() -> CliArgs {
        var out = CliArgs()
        let args = CommandLine.arguments
        var i = 1
        while i < args.count {
            switch args[i] {
            case "--host":
                if i + 1 < args.count { out.host = args[i + 1]; i += 1 }
            case "--port":
                if i + 1 < args.count, let p = UInt16(args[i + 1]) { out.port = p; i += 1 }
            case "--fingerprint":
                if i + 1 < args.count { out.fingerprint = args[i + 1]; i += 1 }
            case "--launch":
                if i + 1 < args.count { out.launchAppId = args[i + 1]; i += 1 }
            case "--codec":
                if i + 1 < args.count { out.codec = args[i + 1]; i += 1 }
            case "--width":
                if i + 1 < args.count, let w = UInt16(args[i + 1]) { out.width = w; i += 1 }
            case "--height":
                if i + 1 < args.count, let h = UInt16(args[i + 1]) { out.height = h; i += 1 }
            case "--smoke-seconds":
                if i + 1 < args.count, let s = Double(args[i + 1]) { out.smokeSeconds = s; i += 1 }
            default:
                break
            }
            i += 1
        }
        return out
    }
}

enum ResolutionPreset: String, CaseIterable, Identifiable {
    case auto = "App Default"
    case p720 = "1280×720"
    case p900 = "1600×900"
    case p1080 = "1920×1080"

    var id: String { rawValue }

    var dims: (UInt16, UInt16)? {
        switch self {
        case .auto: return nil
        case .p720: return (1280, 720)
        case .p900: return (1600, 900)
        case .p1080: return (1920, 1080)
        }
    }
}

// =============================================================================
// Window 1: Kagami Management Console (always stays clean as your control deck)
// =============================================================================

struct ConsoleView: View {
    @ObservedObject var session: KagamiSession
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    @AppStorage("kagami.lastHost") private var hostInput: String = "192.168.5.11"
    @AppStorage("kagami.lastPort") private var portInput: String = "48910"
    @AppStorage("kagami.codec") private var selectedCodec: String = "hevc"
    @State private var resPreset: ResolutionPreset = .auto
    @State private var enableAudio: Bool = true

    private let cli: CliArgs

    init(session: KagamiSession, cli: CliArgs) {
        self.session = session
        self.cli = cli
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.06, green: 0.06, blue: 0.11),
                    Color(red: 0.11, green: 0.08, blue: 0.17),
                    Color(red: 0.07, green: 0.09, blue: 0.15),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 18) {
                topBar

                if let err = session.errorBanner {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(err)
                            .font(.system(size: 12))
                            .lineLimit(2)
                        Spacer()
                    }
                    .padding(10)
                    .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                }

                if let running = session.runningSessionOnHost {
                    runningSessionBanner(running)
                }

                if session.isConnected {
                    ScrollView {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 250, maximum: 340), spacing: 16)],
                            spacing: 16
                        ) {
                            ForEach(session.apps) { app in
                                appCard(app)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } else {
                    Spacer()
                    VStack(spacing: 12) {
                        ProgressView().controlSize(.regular)
                        Text(session.statusText)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Button("Reconnect") { connectToHost() }
                            .buttonStyle(.borderedProminent)
                            .tint(Color(red: 0.58, green: 0.44, blue: 0.96))
                    }
                    .frame(maxWidth: .infinity)
                    Spacer()
                }

                footerBar
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
        }
        .frame(minWidth: 780, minHeight: 500)
        .onAppear {
            if let h = cli.host, !h.isEmpty {
                hostInput = h
                portInput = String(cli.port)
                selectedCodec = cli.codec
            }
            if !session.isConnected {
                connectToHost()
            }
        }
        .onChange(of: session.isStreaming) { _, streaming in
            if streaming {
                openWindow(id: "game-player")
            } else {
                dismissWindow(id: "game-player")
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 14) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color(red: 0.62, green: 0.44, blue: 0.98), Color(red: 0.34, green: 0.76, blue: 0.98)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 36, height: 36)
                    Image(systemName: "sparkles")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Kagami 控制台")
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                    HStack(spacing: 6) {
                        Circle()
                            .fill(session.isConnected ? Color.green : Color.orange)
                            .frame(width: 7, height: 7)
                        Text(session.isConnected
                             ? "\(session.hostName) • Headless \(session.headlessCapable ? "Ready" : "Off") • RTT \(String(format: "%.1f", session.telemetry.rttMs))ms"
                             : session.statusText)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()

            HStack(spacing: 8) {
                TextField("192.168.5.11", text: $hostInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 128)
                    .font(.system(size: 12, design: .monospaced))
                TextField("48910", text: $portInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 64)
                    .font(.system(size: 12, design: .monospaced))
                Button(session.isConnected ? "Refresh" : "Connect") {
                    if session.isConnected {
                        session.refreshApps()
                    } else {
                        connectToHost()
                    }
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private func runningSessionBanner(_ running: ActiveSessionInfo) -> some View {
        HStack(spacing: 12) {
            Circle()
                .fill(.green)
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.isStreaming ? "正在游玩：\(running.window_title)" : "后台挂机中：\(running.window_title)")
                    .font(.system(size: 13, weight: .semibold))
                Text("\(running.width)×\(running.height) @ \(running.fps)fps • \(running.encoder_name) • Audio \(running.audio_enabled ? "ON" : "OFF")")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(session.isStreaming ? "切到游戏窗口" : "打开游戏窗口") {
                if session.isStreaming {
                    openWindow(id: "game-player")
                } else {
                    session.launchAppById(running.app_id, width: running.width, height: running.height, codec: running.codec, audio: running.audio_enabled)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.green)

            Button("停止游戏") {
                session.stopRemoteApp()
            }
            .buttonStyle(.bordered)
        }
        .padding(14)
        .background(.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.green.opacity(0.32), lineWidth: 1)
        )
    }

    private func appCard(_ app: AppEntry) -> some View {
        let accent: Color = {
            switch app.category.lowercased() {
            case "galgame": return Color(red: 0.86, green: 0.56, blue: 0.98)
            case "fps": return Color(red: 0.98, green: 0.56, blue: 0.42)
            case "launcher": return Color(red: 0.42, green: 0.74, blue: 0.98)
            default: return Color(red: 0.48, green: 0.88, blue: 0.72)
            }
        }()
        let icon: String = {
            switch app.category.lowercased() {
            case "galgame": return "book.pages.fill"
            case "fps": return "scope"
            case "launcher": return "gamecontroller.fill"
            default: return "waveform.path.ecg.rectangle"
            }
        }()
        let isThisRunning = session.runningSessionOnHost?.app_id == app.id

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(accent)
                    .frame(width: 34, height: 34)
                    .background(accent.opacity(0.16), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                Spacer()
                Text(isThisRunning ? "运行中" : app.category)
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(isThisRunning ? .green : accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background((isThisRunning ? Color.green : accent).opacity(0.14), in: Capsule())
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(app.name)
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .lineLimit(1)
                Text(app.description)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(height: 30, alignment: .topLeading)
            }

            HStack {
                Text("\(app.default_width)×\(app.default_height)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    let dims = resPreset.dims
                    session.launchApp(
                        app,
                        width: dims?.0,
                        height: dims?.1,
                        codec: selectedCodec,
                        audio: enableAudio
                    )
                } label: {
                    HStack(spacing: 5) {
                        if session.isLaunching {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "play.fill").font(.system(size: 10))
                        }
                        Text(isThisRunning ? "打开窗口" : "启动游戏")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
                .disabled(session.isLaunching)
            }
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 1)
        )
    }

    private var footerBar: some View {
        HStack(spacing: 14) {
            Picker("Codec", selection: $selectedCodec) {
                Text("HEVC").tag("hevc")
                Text("H.264").tag("h264")
            }
            .pickerStyle(.segmented)
            .frame(width: 145)

            Picker("Resolution", selection: $resPreset) {
                ForEach(ResolutionPreset.allCases) { p in
                    Text(p.rawValue).tag(p)
                }
            }
            .frame(width: 175)

            Toggle("Opus 音频", isOn: $enableAudio)
                .toggleStyle(.switch)
                .controlSize(.small)

            Spacer()

            Text("游戏内：⌘I 显示/隐藏指示条 • ⌘L 无损锐化 • ⌘G FPS锁鼠")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }

    private func connectToHost() {
        let port = UInt16(portInput) ?? 48910
        let cfg = ConnectionConfig(
            host: hostInput.trimmingCharacters(in: .whitespacesAndNewlines),
            port: port,
            expectedFingerprint: cli.fingerprint,
            allowInsecure: cli.fingerprint == nil
        )
        session.connect(config: cfg)
    }
}

// =============================================================================
// Window 2: Dedicated Independent Native Game Window (Zero Clutter!)
// =============================================================================

struct GamePlayerWindowView: View {
    @ObservedObject var session: KagamiSession

    var body: some View {
        ZStack(alignment: .topTrailing) {
            MetalVideoRepresentable(session: session)
                .background(Color.black)

            if session.showHud {
                HudOverlayView(session: session)
                    .padding(.top, 12)
                    .padding(.trailing, 12)
                    .transition(.opacity)
            }
        }
        .frame(minWidth: 640, minHeight: 360)
        .navigationTitle(session.windowTitle)
        .onDisappear {
            // Closing the game window cleanly detaches stream & stops audio,
            // while keeping the Console window open so you can Resume or Stop the game.
            if session.isStreaming {
                session.detachToLibrary()
            }
        }
    }
}

/// Automated end-to-end verification mode:
/// `--host 192.168.5.11 --launch amatsutsumi --codec hevc --smoke-seconds 6`
func runHeadlessSmoke(cli: CliArgs, duration: Double) -> Never {
    let host = cli.host ?? "127.0.0.1"
    let targetApp = cli.launchAppId ?? "test"
    let cfg = ConnectionConfig(
        host: host,
        port: cli.port,
        expectedFingerprint: cli.fingerprint,
        allowInsecure: cli.fingerprint == nil,
        clientName: "kagami-macos-smoke"
    )
    let session = KagamiSession(enableAudioPlayback: true)
    var decodedFrames = 0
    var launched = false
    let lock = NSLock()

    session.onDecodedPixelBuffer = { _ in
        lock.lock()
        decodedFrames += 1
        lock.unlock()
    }

    print("[smoke] Connecting to \(host):\(cli.port) -> launching '\(targetApp)' (\(cli.codec)) for \(duration)s...")
    session.connect(config: cfg)

    let deadline = Date().addingTimeInterval(duration)
    while Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        if !launched && session.isConnected && !session.apps.isEmpty {
            launched = true
            let appIds = session.apps.map(\.id).joined(separator: ",")
            print("[smoke] Catalog received from \(session.hostName) (headless=\(session.headlessCapable)): [\(appIds)]")
            session.launchAppById(targetApp, width: cli.width, height: cli.height, codec: cli.codec, audio: true)

            DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) {
                session.sendInput(.mouseMove(xNorm: 0.5, yNorm: 0.5))
                session.sendInput(.mouseButton(button: 1, pressed: true, xNorm: 0.5, yNorm: 0.5))
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) {
                    session.sendInput(.mouseButton(button: 1, pressed: false, xNorm: 0.5, yNorm: 0.5))
                }
            }
        }
    }

    lock.lock()
    let total = decodedFrames
    lock.unlock()
    let t = session.telemetry
    print(String(
        format: "[smoke] DONE connected=%@ streaming=%@ decoded=%d video=%llu lossless=%llu audioPkts=%llu fps=%.1f bitrate=%.2fMbps rtt=%.2fms dec=%.2fms res=%@ enc=%@",
        session.isConnected ? "true" : "false",
        session.isStreaming ? "true" : "false",
        total,
        t.videoFramesCount,
        t.losslessCount,
        session.audioPacketsReceived,
        t.fps,
        t.bitrateMbps,
        t.rttMs,
        t.clientDecodeMs,
        t.resolution,
        t.encoderName
    ))
    session.stopRemoteApp()
    RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    session.disconnect()
    exit(total > 0 ? 0 : 1)
}

@main
struct KagamiMacApp: App {
    @StateObject private var session = KagamiSession()
    private let cli: CliArgs

    init() {
        let parsed = CliArgs.parse()
        if let smoke = parsed.smokeSeconds {
            runHeadlessSmoke(cli: parsed, duration: smoke)
        }
        self.cli = parsed
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        // Dedicated Management Console Window
        Window("Kagami 控制台", id: "console") {
            ConsoleView(session: session, cli: cli)
        }
        .defaultSize(width: 920, height: 580)

        // Dedicated Independent Game Window (pure unobstructed game view, HUD hidden by default)
        Window(session.windowTitle, id: "game-player") {
            GamePlayerWindowView(session: session)
        }
        .defaultSize(width: 1280, height: 748)
        .commands {
            CommandMenu("Stream") {
                Button(session.showHud ? "Hide Telemetry HUD" : "Show Telemetry HUD") {
                    session.showHud.toggle()
                }
                .keyboardShortcut("i", modifiers: .command)

                Button(session.losslessRefinementEnabled ? "Disable Lossless Text Sharpening" : "Enable Lossless Text Sharpening") {
                    session.toggleLosslessRefinement()
                }
                .keyboardShortcut("l", modifiers: .command)

                Button(session.fpsPointerLock ? "Release FPS Pointer Lock" : "Enable FPS Pointer Lock") {
                    session.fpsPointerLock.toggle()
                }
                .keyboardShortcut("g", modifiers: .command)

                Divider()

                Button("Stop Remote Game") {
                    session.stopRemoteApp()
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            }
        }
    }
}
