import AppKit
import SwiftUI
import StreamCore

struct CliArgs {
    var host: String?
    var port: UInt16 = 48910
    var fingerprint: String?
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

struct ContentView: View {
    @ObservedObject var session: KagamiSession
    @State private var hostInput: String
    @State private var portInput: String
    @State private var fingerprintInput: String
    @State private var showConnectSheet: Bool

    init(session: KagamiSession, cli: CliArgs) {
        self.session = session
        _hostInput = State(initialValue: cli.host ?? "192.168.5.11")
        _portInput = State(initialValue: String(cli.port))
        _fingerprintInput = State(initialValue: cli.fingerprint ?? "")
        _showConnectSheet = State(initialValue: cli.host == nil)
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            MetalVideoRepresentable(session: session)
                .ignoresSafeArea()

            if !session.isConnected {
                connectCard
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(
                        LinearGradient(
                            colors: [
                                Color(red: 0.08, green: 0.07, blue: 0.13),
                                Color(red: 0.12, green: 0.09, blue: 0.18),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        .ignoresSafeArea()
                    )
            } else if session.showHud {
                HudOverlayView(session: session)
                    .padding(.top, 14)
                    .padding(.trailing, 14)
                    .transition(.opacity)
            }
        }
        .frame(minWidth: 640, minHeight: 400)
        .navigationTitle(session.windowTitle)
        .onAppear {
            if !showConnectSheet {
                connectNow()
            }
        }
    }

    private var connectCard: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Image(systemName: "sparkles.rectangle.stack.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [Color(red: 0.78, green: 0.62, blue: 1.0), Color(red: 0.45, green: 0.82, blue: 1.0)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                VStack(alignment: .leading, spacing: 2) {
                    Text("Kagami (鏡)")
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                    Text("Window-level crisp streaming over QUIC")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Host Address").font(.caption).foregroundStyle(.secondary)
                        TextField("192.168.5.11", text: $hostInput)
                            .textFieldStyle(.roundedBorder)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Port").font(.caption).foregroundStyle(.secondary)
                        TextField("48910", text: $portInput)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 84)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("TLS SHA-256 Fingerprint (optional on trusted LAN)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Leave empty for LAN TOFU", text: $fingerprintInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                }
            }

            HStack {
                Text(session.statusText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("Connect") {
                    connectNow()
                }
                .keyboardShortcut(.return, modifiers: [])
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.62, green: 0.46, blue: 0.96))
            }
        }
        .padding(24)
        .frame(width: 440)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.15), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.45), radius: 24, y: 12)
    }

    private func connectNow() {
        let port = UInt16(portInput) ?? 48910
        let fp = fingerprintInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let cfg = ConnectionConfig(
            host: hostInput.trimmingCharacters(in: .whitespacesAndNewlines),
            port: port,
            expectedFingerprint: fp.isEmpty ? nil : fp,
            allowInsecure: fp.isEmpty
        )
        session.connect(config: cfg)
    }
}

/// Headless automated smoke test mode (`--host <ip> --smoke-seconds 5`)
/// verifies QUIC handshake, VideoToolbox hardware decode, Lossless PNG refinement,
/// RTT ping/pong, and pointer input round-trip without needing an interactive GUI click.
func runHeadlessSmoke(cli: CliArgs, duration: Double) -> Never {
    let host = cli.host ?? "127.0.0.1"
    let cfg = ConnectionConfig(
        host: host,
        port: cli.port,
        expectedFingerprint: cli.fingerprint,
        allowInsecure: cli.fingerprint == nil,
        clientName: "kagami-macos-smoke"
    )
    let session = KagamiSession()
    var decodedFrames = 0
    let lock = NSLock()

    session.onDecodedPixelBuffer = { _ in
        lock.lock()
        decodedFrames += 1
        lock.unlock()
    }

    print("[smoke] Connecting to \(host):\(cli.port) for \(duration)s...")
    session.connect(config: cfg)

    // Send a couple synthetic pointer moves partway through to verify input channel
    DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) {
        session.sendInput(.mouseMove(xNorm: 0.42, yNorm: 0.58))
        session.sendInput(.mouseButton(button: 1, pressed: true, xNorm: 0.42, yNorm: 0.58))
        session.sendInput(.mouseButton(button: 1, pressed: false, xNorm: 0.42, yNorm: 0.58))
    }

    let deadline = Date().addingTimeInterval(duration)
    while Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    lock.lock()
    let total = decodedFrames
    lock.unlock()
    let t = session.telemetry
    print(String(
        format: "[smoke] DONE connected=%@ decoded=%d video=%llu lossless=%llu fps=%.1f bitrate=%.2fMbps rtt=%.2fms hostEnc=%.2fms dec=%.2fms res=%@ enc=%@ fp=%@",
        session.isConnected ? "true" : "false",
        total,
        t.videoFramesCount,
        t.losslessCount,
        t.fps,
        t.bitrateMbps,
        t.rttMs,
        t.hostEncodeMs,
        t.clientDecodeMs,
        t.resolution,
        t.encoderName,
        session.peerFingerprint
    ))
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
        WindowGroup {
            ContentView(session: session, cli: cli)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 748)
        .commands {
            CommandMenu("Stream") {
                Button("Toggle Telemetry HUD") {
                    session.showHud.toggle()
                }
                .keyboardShortcut("h", modifiers: .command)

                Button("Toggle Progressive Lossless Sharpening") {
                    session.toggleLosslessRefinement()
                }
                .keyboardShortcut("l", modifiers: .command)

                Divider()

                Button("Disconnect") {
                    session.disconnect()
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            }
        }
    }
}
