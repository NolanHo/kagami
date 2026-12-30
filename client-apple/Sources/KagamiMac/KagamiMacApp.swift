import AppKit
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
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
    var dumpFramePath: String?
    var verifyGui: Bool = false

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
            case "--dump-frame":
                if i + 1 < args.count { out.dumpFramePath = args[i + 1]; i += 1 }
            case "--verify-gui":
                out.verifyGui = true
            default:
                break
            }
            i += 1
        }
        return out
    }
}

enum ResolutionPreset: String, CaseIterable, Identifiable {
    case auto = "应用默认"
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
// Add / Edit Host Modal Sheet
// =============================================================================

struct HostEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let editing: HostProfile?
    let onSave: (HostProfile) -> Void

    @State private var name: String
    @State private var host: String
    @State private var portStr: String
    @State private var note: String
    @State private var fingerprint: String

    init(editing: HostProfile?, onSave: @escaping (HostProfile) -> Void) {
        self.editing = editing
        self.onSave = onSave
        _name = State(initialValue: editing?.name ?? "")
        _host = State(initialValue: editing?.host ?? "192.168.5.")
        _portStr = State(initialValue: String(editing?.port ?? 48910))
        _note = State(initialValue: editing?.note ?? "")
        _fingerprint = State(initialValue: editing?.fingerprint ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "server.rack")
                    .foregroundStyle(KagamiTheme.sakura)
                    .font(.system(size: 18, weight: .semibold))
                Text(editing == nil ? "添加远程主机" : "编辑主机配置")
                    .font(.system(size: 17, weight: .bold, design: .rounded))
                    .foregroundStyle(KagamiTheme.textPrimary)
                Spacer()
            }

            VStack(alignment: .leading, spacing: 12) {
                fieldRow("主机名称", placeholder: "例如：nolan-arch / 卧室主力机", text: $name)
                HStack(spacing: 12) {
                    fieldRow("IP 或域名", placeholder: "192.168.5.11", text: $host)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("QUIC 端口")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(KagamiTheme.textSecondary)
                        TextField("48910", text: $portStr)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(KagamiTheme.textPrimary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(KagamiTheme.inputBg, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.14)))
                            .frame(width: 92)
                    }
                }
                fieldRow("备注（选填）", placeholder: "CachyOS • AMD 780M", text: $note)
                fieldRow("TLS SHA-256 指纹（局域网可留空）", placeholder: "AA:BB:CC:...", text: $fingerprint, mono: true)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(.plain)
                    .foregroundStyle(KagamiTheme.textSecondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)

                Button("保存并连接") {
                    let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cleanHost.isEmpty else { return }
                    let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let profile = HostProfile(
                        id: editing?.id ?? UUID(),
                        name: cleanName.isEmpty ? cleanHost : cleanName,
                        host: cleanHost,
                        port: UInt16(portStr) ?? 48910,
                        fingerprint: fingerprint.trimmingCharacters(in: .whitespacesAndNewlines),
                        note: note.trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                    onSave(profile)
                    dismiss()
                }
                .buttonStyle(.plain)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(KagamiTheme.sakuraGradient, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
        }
        .padding(22)
        .frame(width: 440)
        .background(KagamiTheme.bgMid)
        .preferredColorScheme(.dark)
    }

    private func fieldRow(_ label: String, placeholder: String, text: Binding<String>, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(KagamiTheme.textSecondary)
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(mono ? .system(size: 12, design: .monospaced) : .system(size: 13))
                .foregroundStyle(KagamiTheme.textPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(KagamiTheme.inputBg, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.14)))
        }
    }
}

// =============================================================================
// Window 1: Kagami Anime-Themed Management Console + Multi-Host Sidebar
// =============================================================================

struct ConsoleView: View {
    @ObservedObject var session: KagamiSession
    @ObservedObject var hostStore: HostStore
    @StateObject private var backdrop = BackdropStore()

    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    @AppStorage("kagami.codec") private var selectedCodec: String = "hevc"
    @State private var resPreset: ResolutionPreset = .auto
    @State private var enableAudio: Bool = true
    @State private var selectedCategory: String = "All"

    @State private var showAddHostSheet = false
    @State private var editingHost: HostProfile?
    @State private var hoveredAppId: String?
    @State private var copiedFp = false

    private let cli: CliArgs

    init(session: KagamiSession, hostStore: HostStore, cli: CliArgs) {
        self.session = session
        self.hostStore = hostStore
        self.cli = cli
    }

    private var filteredApps: [AppEntry] {
        if selectedCategory == "All" { return session.apps }
        return session.apps.filter { $0.category.caseInsensitiveCompare(selectedCategory) == .orderedSame }
    }

    private var availableCategories: [String] {
        let cats = Array(Set(session.apps.map(\.category))).sorted()
        return ["All"] + cats
    }

    var body: some View {
        ZStack {
            SakuraAtmosphereView(paused: session.isStreaming)
                .ignoresSafeArea()

            HStack(spacing: 0) {
                hostSidebar
                Divider().overlay(Color.white.opacity(0.08))
                mainStage
            }
        }
        .frame(minWidth: 960, minHeight: 600)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showAddHostSheet) {
            HostEditorSheet(editing: nil) { profile in
                hostStore.upsert(profile)
                connect(to: profile)
            }
        }
        .sheet(item: $editingHost) { profile in
            HostEditorSheet(editing: profile) { updated in
                hostStore.upsert(updated)
                connect(to: updated)
            }
        }
        .onAppear {
            if let h = cli.host, !h.isEmpty {
                selectedCodec = cli.codec
                let p = hostStore.ensureHost(host: h, port: cli.port)
                connect(to: p)
            } else if !session.isConnected, let current = hostStore.selectedHost {
                connect(to: current)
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

    // MARK: - Left Host Manager Sidebar

    private var hostSidebar: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Brand emblem
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(KagamiTheme.sakuraGradient)
                        .frame(width: 36, height: 36)
                        .shadow(color: KagamiTheme.sakura.opacity(0.45), radius: 8, y: 2)
                    Text("鏡")
                        .font(.system(size: 20, weight: .bold, design: .serif))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("KAGAMI")
                        .font(.system(size: 16, weight: .heavy, design: .rounded))
                        .tracking(1.4)
                        .foregroundStyle(KagamiTheme.textPrimary)
                    Text("桜宵 • v0.3")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(KagamiTheme.sakura)
                }
                Spacer()
            }
            .padding(.top, 8)

            // Hosts header + Add button
            HStack {
                Text("主机管理")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(KagamiTheme.textMuted)
                    .tracking(0.8)
                Spacer()
                Button {
                    showAddHostSheet = true
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .bold))
                        Text("添加")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(KagamiTheme.sakura)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(KagamiTheme.sakura.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            // Host list
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(hostStore.hosts) { item in
                        hostRow(item)
                    }
                }
            }

            Spacer(minLength: 6)

            // Active node telemetry & TLS info card
            if session.isConnected {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        Circle().fill(KagamiTheme.mint).frame(width: 7, height: 7)
                        Text(session.hostName)
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(KagamiTheme.textPrimary)
                        Spacer()
                        Text(String(format: "%.1f ms", session.telemetry.rttMs))
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(KagamiTheme.mint)
                    }
                    HStack {
                        Text(session.headlessCapable ? "无头渲染就绪" : "仅桌面模式")
                            .font(.system(size: 10))
                            .foregroundStyle(KagamiTheme.textSecondary)
                        Spacer()
                        Text("QUIC v1")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(KagamiTheme.lavender)
                    }
                    if !session.peerFingerprint.isEmpty {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(session.peerFingerprint, forType: .string)
                            copiedFp = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedFp = false }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: copiedFp ? "checkmark" : "lock.shield")
                                    .font(.system(size: 9))
                                Text(copiedFp ? "已复制 TLS 指纹" : "TLS \(session.peerFingerprint.prefix(17))…")
                                    .font(.system(size: 9, design: .monospaced))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(KagamiTheme.textMuted)
                        }
                        .buttonStyle(.plain)
                        .help("点击复制主机 TLS SHA-256 完整指纹")
                    }
                }
                .padding(12)
                .background(KagamiTheme.cardBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.10)))
            }
        }
        .padding(16)
        .frame(width: 248)
        .background(KagamiTheme.sidebarBg)
    }

    private func hostRow(_ item: HostProfile) -> some View {
        let isSelected = hostStore.selectedHostId == item.id
        let isLive = isSelected && session.isConnected

        return HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(isLive ? KagamiTheme.mint.opacity(0.22) : Color.white.opacity(0.08))
                    .frame(width: 28, height: 28)
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isLive ? KagamiTheme.mint : (isSelected ? KagamiTheme.sakura : KagamiTheme.textSecondary))
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(item.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(KagamiTheme.textPrimary)
                        .lineLimit(1)
                    if isLive {
                        Circle().fill(KagamiTheme.mint).frame(width: 6, height: 6)
                    }
                }
                Text("\(item.host):\(item.port)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(KagamiTheme.textSecondary)
                if !item.note.isEmpty {
                    Text(item.note)
                        .font(.system(size: 10))
                        .foregroundStyle(KagamiTheme.textMuted)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 2)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(isSelected ? KagamiTheme.sakura.opacity(0.16) : Color.white.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(isSelected ? KagamiTheme.sakura.opacity(0.55) : Color.white.opacity(0.06), lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            hostStore.selectedHostId = item.id
            connect(to: item)
        }
        .contextMenu {
            Button("重新连接") {
                hostStore.selectedHostId = item.id
                connect(to: item)
            }
            Button("编辑主机…") {
                editingHost = item
            }
            if hostStore.hosts.count > 1 {
                Divider()
                Button("删除主机", role: .destructive) {
                    hostStore.delete(item)
                    if let next = hostStore.selectedHost {
                        connect(to: next)
                    }
                }
            }
        }
    }

    // MARK: - Right Main Stage

    private var mainStage: some View {
        VStack(alignment: .leading, spacing: 16) {
            animeHeroBanner

            if let err = session.errorBanner {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(KagamiTheme.amber)
                    Text(err)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KagamiTheme.textPrimary)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(11)
                .background(KagamiTheme.amber.opacity(0.18), in: RoundedRectangle(cornerRadius: 11))
                .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(KagamiTheme.amber.opacity(0.45)))
            }

            if let running = session.runningSessionOnHost {
                runningSessionBanner(running)
            }

            if session.isConnected {
                // Category filter chips
                HStack(spacing: 8) {
                    ForEach(availableCategories, id: \.self) { cat in
                        let active = selectedCategory == cat
                        Button {
                            selectedCategory = cat
                        } label: {
                            Text(categoryLabel(cat))
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .foregroundStyle(active ? .white : KagamiTheme.textSecondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(
                                    active
                                        ? AnyShapeStyle(KagamiTheme.sakuraGradient)
                                        : AnyShapeStyle(Color.white.opacity(0.07)),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }

                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 255, maximum: 360), spacing: 14)],
                        spacing: 14
                    ) {
                        ForEach(filteredApps) { app in
                            appCard(app)
                        }
                    }
                    .padding(.vertical, 2)
                }
            } else {
                Spacer()
                VStack(spacing: 12) {
                    ProgressView().tint(KagamiTheme.sakura)
                    Text(session.statusText)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(KagamiTheme.textSecondary)
                    if let current = hostStore.selectedHost {
                        Button("重新连接 \(current.name)") { connect(to: current) }
                            .buttonStyle(.plain)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                            .background(KagamiTheme.sakuraGradient, in: Capsule())
                    }
                }
                .frame(maxWidth: .infinity)
                Spacer()
            }

            bottomControlDock
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 18)
    }

    private var animeHeroBanner: some View {
        ZStack(alignment: .leading) {
            // Optional custom anime wallpaper softly glazed behind twilight gradient
            if let img = backdrop.image {
                GeometryReader { geo in
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }
                .overlay(
                    LinearGradient(
                        colors: [
                            Color(red: 0.06, green: 0.04, blue: 0.14).opacity(0.86),
                            Color(red: 0.10, green: 0.06, blue: 0.20).opacity(0.62),
                            Color(red: 0.07, green: 0.05, blue: 0.15).opacity(0.75),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
            } else {
                LinearGradient(
                    colors: [
                        Color(red: 0.20, green: 0.10, blue: 0.34).opacity(0.88),
                        Color(red: 0.11, green: 0.09, blue: 0.24).opacity(0.92),
                        Color(red: 0.10, green: 0.18, blue: 0.32).opacity(0.86),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }

            // Subtle decorative Japanese Kanji watermark on right
            HStack {
                Spacer()
                Text("鏡")
                    .font(.system(size: 112, weight: .ultraLight, design: .serif))
                    .foregroundStyle(Color.white.opacity(0.08))
                    .padding(.trailing, 24)
            }

            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(hostStore.selectedHost?.name ?? "Kagami Host")
                            .font(.system(size: 22, weight: .heavy, design: .rounded))
                            .foregroundStyle(.white)
                        Text(session.isConnected ? "ONLINE" : "CONNECTING")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(session.isConnected ? KagamiTheme.mint : KagamiTheme.amber)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                (session.isConnected ? KagamiTheme.mint : KagamiTheme.amber).opacity(0.20),
                                in: Capsule()
                            )
                    }
                    Text("单窗口低延迟串流 • AMD VA-API 硬编 + 静止无损文字锐化 + 独立 Opus 音频")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KagamiTheme.textSecondary)
                }

                Spacer()

                HStack(spacing: 8) {
                    Button {
                        backdrop.pickCustomBackdrop()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "photo.artframe")
                            Text("换壁纸")
                        }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(KagamiTheme.textPrimary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.38), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.18)))
                    }
                    .buttonStyle(.plain)

                    Button {
                        if session.isConnected {
                            session.refreshApps()
                        } else if let cur = hostStore.selectedHost {
                            connect(to: cur)
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.clockwise")
                            Text("刷新")
                        }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(KagamiTheme.textPrimary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.38), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.18)))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
        }
        .frame(height: 108)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(KagamiTheme.borderGradient, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
    }

    private func runningSessionBanner(_ running: ActiveSessionInfo) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(KagamiTheme.mint.opacity(0.22)).frame(width: 30, height: 30)
                Circle().fill(KagamiTheme.mint).frame(width: 9, height: 9)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(session.isStreaming ? "正在游玩：\(running.window_title)" : "后台运行中：\(running.window_title)")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(KagamiTheme.textPrimary)
                Text("\(running.width)×\(running.height) @ \(running.fps)fps  •  \(running.encoder_name)  •  音频 \(running.audio_enabled ? "开启" : "关闭")")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(KagamiTheme.textSecondary)
            }
            Spacer()

            Button {
                if session.isStreaming {
                    openWindow(id: "game-player")
                } else {
                    session.launchAppById(
                        running.app_id,
                        width: running.width,
                        height: running.height,
                        codec: running.codec,
                        audio: running.audio_enabled
                    )
                }
            } label: {
                Text(session.isStreaming ? "切到窗口" : "打开窗口")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Color(red: 0.03, green: 0.14, blue: 0.10))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(KagamiTheme.mint, in: Capsule())
            }
            .buttonStyle(.plain)

            Button {
                session.stopRemoteApp()
            } label: {
                Text("停止运行")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(KagamiTheme.textPrimary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.red.opacity(0.28), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.red.opacity(0.55)))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color(red: 0.06, green: 0.18, blue: 0.16).opacity(0.75), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(KagamiTheme.mint.opacity(0.45), lineWidth: 1)
        )
    }

    private func appCard(_ app: AppEntry) -> some View {
        let accent = KagamiTheme.accent(for: app.category)
        let icon = KagamiTheme.icon(for: app.category)
        let isThisRunning = session.runningSessionOnHost?.app_id == app.id
        let isHovered = hoveredAppId == app.id

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(accent.opacity(0.20))
                        .frame(width: 36, height: 36)
                    Image(systemName: icon)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(accent)
                }
                Spacer()
                Text(isThisRunning ? "运行中" : categoryLabel(app.category))
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundStyle(isThisRunning ? KagamiTheme.mint : accent)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background((isThisRunning ? KagamiTheme.mint : accent).opacity(0.18), in: Capsule())
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(app.name)
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(KagamiTheme.textPrimary)
                    .lineLimit(1)
                Text(app.description)
                    .font(.system(size: 11.5))
                    .foregroundStyle(KagamiTheme.textSecondary)
                    .lineLimit(2)
                    .frame(height: 32, alignment: .topLeading)
            }

            HStack {
                Text("\(app.default_width)×\(app.default_height)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(KagamiTheme.textMuted)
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
                            ProgressView().controlSize(.mini).tint(.white)
                        } else {
                            Image(systemName: "play.fill").font(.system(size: 10))
                        }
                        Text(isThisRunning ? "打开窗口" : "启动")
                            .font(.system(size: 12, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(
                        LinearGradient(
                            colors: [accent, accent.opacity(0.75)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        in: Capsule()
                    )
                    .shadow(color: accent.opacity(0.38), radius: 6, y: 2)
                }
                .buttonStyle(.plain)
                .disabled(session.isLaunching)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(isHovered ? KagamiTheme.cardHoverBg : KagamiTheme.cardBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    isHovered ? accent.opacity(0.60) : Color.white.opacity(0.11),
                    lineWidth: isHovered ? 1.2 : 1
                )
        )
        .shadow(color: .black.opacity(isHovered ? 0.42 : 0.25), radius: isHovered ? 14 : 8, y: 4)
        .onHover { over in
            withAnimation(.easeOut(duration: 0.15)) {
                hoveredAppId = over ? app.id : nil
            }
        }
    }

    private var bottomControlDock: some View {
        HStack(spacing: 16) {
            HStack(spacing: 8) {
                Text("编码")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(KagamiTheme.textSecondary)
                Picker("", selection: $selectedCodec) {
                    Text("HEVC").tag("hevc")
                    Text("H.264").tag("h264")
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 120)
            }

            HStack(spacing: 8) {
                Text("分辨率")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(KagamiTheme.textSecondary)
                Picker("", selection: $resPreset) {
                    ForEach(ResolutionPreset.allCases) { p in
                        Text(p.rawValue).tag(p)
                    }
                }
                .labelsHidden()
                .frame(width: 116)
            }

            HStack(spacing: 6) {
                Text("Opus 音频")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(KagamiTheme.textSecondary)
                Toggle("", isOn: $enableAudio)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(KagamiTheme.sakura)
                    .controlSize(.small)
            }

            Spacer()

            Text("⌘I 状态条  •  ⌘F 全屏  •  ⌘G FPS锁鼠  •  ⌘L 无损锐化")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(KagamiTheme.textMuted)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(KagamiTheme.cardBg, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(Color.white.opacity(0.09)))
    }

    private func categoryLabel(_ raw: String) -> String {
        switch raw.lowercased() {
        case "all": return "全部"
        case "desktop": return "桌面"
        case "galgame": return "Galgame"
        case "launcher": return "平台"
        case "diagnostic": return "测试"
        case "fps": return "FPS"
        default: return raw
        }
    }

    private func connect(to profile: HostProfile) {
        let fp = profile.fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        let cfg = ConnectionConfig(
            host: profile.host,
            port: profile.port,
            expectedFingerprint: fp.isEmpty ? nil : fp,
            allowInsecure: fp.isEmpty
        )
        session.connect(config: cfg)
    }
}

// =============================================================================
// Window 2: Dedicated Independent Native Game / Desktop Window
// =============================================================================

struct GamePlayerWindowView: View {
    @ObservedObject var session: KagamiSession
    @State private var fpsBannerText: String?

    var body: some View {
        ZStack(alignment: .topTrailing) {
            MetalVideoRepresentable(session: session)
                .background(Color.black)

            if !session.hasVisibleFrame {
                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.regular)
                        .tint(KagamiTheme.sakura)
                    Text("正在启动 \(session.windowTitle)…")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(KagamiTheme.textPrimary)
                    let dbg = session.debugStats
                    Text("已收 \(dbg.videoReceived) 帧 • 已解码 \(dbg.decodedOk) 帧 • \(session.telemetry.resolution)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(KagamiTheme.textSecondary)
                    Text("Wine / Steam 首次拉起通常需 2~5 秒；若长时间无画面可点下方刷新")
                        .font(.system(size: 11))
                        .foregroundStyle(KagamiTheme.textMuted)
                    Button("刷新关键帧") {
                        session.requestKeyframe(reason: "user_refresh")
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(KagamiTheme.sakura.opacity(0.32), in: Capsule())
                    .overlay(Capsule().strokeBorder(KagamiTheme.sakura.opacity(0.65)))
                }
                .padding(24)
                .background(Color(red: 0.06, green: 0.05, blue: 0.12).opacity(0.86), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.14)))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if session.showHud {
                HudOverlayView(session: session)
                    .padding(.top, 12)
                    .padding(.trailing, 12)
                    .transition(.opacity)
            }

            if let toast = fpsBannerText {
                VStack {
                    Text(toast)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(KagamiTheme.textPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color(red: 0.08, green: 0.06, blue: 0.14).opacity(0.90), in: Capsule())
                        .overlay(Capsule().strokeBorder(KagamiTheme.amber.opacity(0.60), lineWidth: 1))
                        .padding(.top, 16)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .frame(minWidth: 640, minHeight: 360)
        .navigationTitle(session.windowTitle)
        .preferredColorScheme(.dark)
        .onChange(of: session.fpsPointerLock) { _, locked in
            withAnimation(.easeInOut(duration: 0.2)) {
                fpsBannerText = locked ? "FPS 锁鼠已开启 — 按 ⌘G 释放光标" : "已释放自由光标"
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                withAnimation(.easeOut(duration: 0.35)) {
                    fpsBannerText = nil
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            // Safety: always release cursor lock if user Cmd-Tabs away!
            if session.fpsPointerLock {
                session.fpsPointerLock = false
            }
        }
        .onAppear {
            if let existing = session.latestPixelBuffer {
                KagamiMetalNSView.activeViewForDiag?.updatePixelBuffer(existing)
            } else {
                KagamiMetalNSView.activeViewForDiag?.clearPixelBuffer()
            }
            KagamiMetalNSView.activeViewForDiag?.forceRedraw()
            if session.isStreaming {
                session.requestKeyframe(reason: "window_appear")
            }
        }
        .onDisappear {
            session.fpsPointerLock = false
            if session.isStreaming {
                session.detachToLibrary()
            }
        }
    }
}

private struct PixelStats {
    var meanLuma: Double = 0
    var nonBlackPct: Double = 0
    var maxChannel: UInt8 = 0
}

private func analyzeBGRAPixelBuffer(_ pb: CVPixelBuffer) -> PixelStats {
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(pb) else { return PixelStats() }
    let w = CVPixelBufferGetWidth(pb)
    let h = CVPixelBufferGetHeight(pb)
    let stride = CVPixelBufferGetBytesPerRow(pb)
    let ptr = base.assumingMemoryBound(to: UInt8.self)

    let step = 8
    var sampled = 0
    var nonBlack = 0
    var lumaSum: Double = 0
    var maxCh: UInt8 = 0
    var y = 0
    while y < h {
        let row = ptr + y * stride
        var x = 0
        while x < w {
            let b = row[x * 4]
            let g = row[x * 4 + 1]
            let r = row[x * 4 + 2]
            let hi = max(r, max(g, b))
            if hi > maxCh { maxCh = hi }
            if hi > 14 { nonBlack += 1 }
            lumaSum += 0.299 * Double(r) + 0.587 * Double(g) + 0.114 * Double(b)
            sampled += 1
            x += step
        }
        y += step
    }
    guard sampled > 0 else { return PixelStats() }
    return PixelStats(
        meanLuma: lumaSum / Double(sampled),
        nonBlackPct: Double(nonBlack) * 100.0 / Double(sampled),
        maxChannel: maxCh
    )
}

private func saveBGRAPixelBufferPNG(_ pb: CVPixelBuffer, to path: String) -> Bool {
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(pb) else { return false }
    let w = CVPixelBufferGetWidth(pb)
    let h = CVPixelBufferGetHeight(pb)
    let stride = CVPixelBufferGetBytesPerRow(pb)
    let data = Data(bytes: base, count: stride * h)
    guard let provider = CGDataProvider(data: data as CFData) else { return false }
    let bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
    guard let cgImg = CGImage(
        width: w,
        height: h,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: stride,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: bitmapInfo,
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
    ) else { return false }
    let url = URL(fileURLWithPath: path)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        return false
    }
    CGImageDestinationAddImage(dest, cgImg, nil)
    return CGImageDestinationFinalize(dest)
}

/// Automated end-to-end verification mode:
/// `--host 192.168.5.11 --launch l4d2 --codec hevc --smoke-seconds 18 --dump-frame /tmp/kagami_l4d2.png`
/// Supports comma-separated multi-session switching on the SAME QUIC connection:
/// `--launch amatsutsumi,l4d2 --smoke-seconds 16`
func runHeadlessSmoke(cli: CliArgs, duration: Double) -> Never {
    let host = cli.host ?? "127.0.0.1"
    let targets = (cli.launchAppId ?? "test").split(separator: ",").map(String.init)
    let cfg = ConnectionConfig(
        host: host,
        port: cli.port,
        expectedFingerprint: cli.fingerprint,
        allowInsecure: cli.fingerprint == nil,
        clientName: "kagami-macos-smoke"
    )
    let session = KagamiSession(enableAudioPlayback: true)
    if cli.verifyGui {
        NSApplication.shared.setActivationPolicy(.accessory)
    }
    var guiWindow: NSWindow?
    let lock = NSLock()
    var decodedFrames = 0
    var nonBlackFrames = 0
    var lastStats = PixelStats()
    var peakStats = PixelStats()
    var lastPB: CVPixelBuffer?
    var firstNonBlackSec: Double?
    var stepStart = Date()

    let attachSmokeObserver = {
        let prevCallback = session.onDecodedPixelBuffer
        session.onDecodedPixelBuffer = { pb in
            prevCallback?(pb)
            lock.lock()
            decodedFrames += 1
            let idx = decodedFrames
            lastPB = pb
            let shouldSample = (idx <= 5) || (idx % 10 == 0)
            lock.unlock()

            if shouldSample {
                let st = analyzeBGRAPixelBuffer(pb)
                lock.lock()
                lastStats = st
                if st.nonBlackPct >= 1.0 {
                    nonBlackFrames += 1
                    if firstNonBlackSec == nil {
                        firstNonBlackSec = Date().timeIntervalSince(stepStart)
                    }
                }
                if st.nonBlackPct > peakStats.nonBlackPct {
                    peakStats = st
                }
                lock.unlock()
            }
        }
    }
    attachSmokeObserver()

    print("[smoke] Connecting to \(host):\(cli.port) -> targets=\(targets) (\(cli.codec)) verifyGui=\(cli.verifyGui)...")
    session.connect(config: cfg)

    let connDeadline = Date().addingTimeInterval(8.0)
    while Date() < connDeadline && (!session.isConnected || session.apps.isEmpty) {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
    guard session.isConnected else {
        print("[smoke] FAILED: could not connect to \(host):\(cli.port)")
        exit(1)
    }
    let appIds = session.apps.map(\.id).joined(separator: ",")
    print("[smoke] Catalog received from \(session.hostName) (headless=\(session.headlessCapable)): [\(appIds)]")

    var allPassed = true
    for (idx, targetApp) in targets.enumerated() {
        let isLast = (idx == targets.count - 1)
        let stepDur = isLast ? duration : min(duration, 5.0)
        let appSpec = session.apps.first { $0.id == targetApp }
        let reqW = appSpec?.default_width ?? cli.width
        let reqH = appSpec?.default_height ?? cli.height

        lock.lock()
        decodedFrames = 0
        nonBlackFrames = 0
        lastStats = PixelStats()
        peakStats = PixelStats()
        lastPB = nil
        firstNonBlackSec = nil
        stepStart = Date()
        lock.unlock()
        session.resetDebugStats()

        print("[smoke] Step \(idx + 1)/\(targets.count): launching '\(targetApp)' (\(reqW)×\(reqH) \(cli.codec)) for \(stepDur)s...")
        session.launchAppById(targetApp, width: reqW, height: reqH, codec: cli.codec, audio: true)

        var openedGuiForStep = false
        let deadline = Date().addingTimeInterval(stepDur)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            // Mirror real GUI: open GamePlayerWindowView AFTER SessionStarted flips isStreaming=true!
            if cli.verifyGui && !openedGuiForStep && session.isStreaming {
                openedGuiForStep = true
                let hosting = NSHostingView(rootView: GamePlayerWindowView(session: session))
                let win = NSWindow(
                    contentRect: NSRect(x: -2400, y: -2400, width: 1280, height: 720),
                    styleMask: [.titled, .closable, .resizable],
                    backing: .buffered,
                    defer: false
                )
                win.contentView = hosting
                win.orderBack(nil)
                win.displayIfNeeded()
                guiWindow = win
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                if let v = KagamiMetalNSView.activeViewForDiag {
                    v.diagReadbackEnabled = true
                    if isLast, let path = cli.dumpFramePath {
                        v.diagDumpRenderedPngPath = path
                    }
                }
                attachSmokeObserver()
            }
        }

        lock.lock()
        let total = decodedFrames
        let finalPB = lastPB
        let peak = peakStats
        let _ = nonBlackFrames
        let firstVis = firstNonBlackSec
        lock.unlock()

        let finalStats = finalPB.map { analyzeBGRAPixelBuffer($0) } ?? lastStats
        var dumped = "none"
        if isLast, let path = cli.dumpFramePath {
            if cli.verifyGui, FileManager.default.fileExists(atPath: path) {
                dumped = path
            } else if let pb = finalPB {
                dumped = saveBGRAPixelBufferPNG(pb, to: path) ? path : "save_failed"
            }
        }

        var guiDiag = ""
        var metalOk = true
        if cli.verifyGui {
            if let v = KagamiMetalNSView.activeViewForDiag {
                guiDiag = String(
                    format: " metal(upd=%d draw=%d nilDrw=%d texOk=%d texSt=%d gpuNonBlack=%.1f%% gpuLuma=%.1f bounds=%.0fx%.0f)",
                    v.diagUpdateCount,
                    v.diagDrawCount,
                    v.diagDrawableNilCount,
                    v.diagTexOkCount,
                    v.diagLastTexStatus,
                    v.diagLastRenderedNonBlackPct,
                    v.diagLastRenderedLuma,
                    v.bounds.width,
                    v.bounds.height
                )
                if v.diagDrawCount == 0 || v.diagTexOkCount == 0 || v.diagLastRenderedNonBlackPct < 1.0 {
                    metalOk = false
                }
            } else {
                guiDiag = " metal(NO_VIEW)"
                metalOk = false
            }
        }

        let t = session.telemetry
        let dbg = session.debugStats
        let firstVisStr = firstVis.map { String(format: "%.1fs", $0) } ?? "never"
        let visualStatus = (finalStats.nonBlackPct >= 1.0 && metalOk) ? "VISIBLE" : "BLACK_SCREEN"
        print(String(
            format: "[smoke] STEP %d (%@) visual=%@ streaming=%@ decoded=%d rx=%llu kf=%llu dropOld=%llu dropIdr=%llu decFail=%llu fps=%.1f bitrate=%.2fMbps rtt=%.2fms dec=%.2fms res=%@ luma=%.1f nonBlack=%.1f%% peak=%.1f%% firstVis=%@ dump=%@%@",
            idx + 1,
            targetApp,
            visualStatus,
            session.isStreaming ? "true" : "false",
            total,
            dbg.videoReceived,
            dbg.keyframesReceived,
            dbg.droppedOldId,
            dbg.droppedAwaitIdr,
            dbg.decodeFailed,
            t.fps,
            t.bitrateMbps,
            t.rttMs,
            t.clientDecodeMs,
            t.resolution,
            finalStats.meanLuma,
            finalStats.nonBlackPct,
            peak.nonBlackPct,
            firstVisStr,
            dumped,
            guiDiag
        ))
        if total == 0 || finalStats.nonBlackPct < 1.0 || !metalOk {
            allPassed = false
        }

        if let win = guiWindow {
            win.orderOut(nil)
            win.contentView = nil
            guiWindow = nil
        }

        if !isLast {
            session.detachToLibrary()
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            session.stopRemoteApp()
            RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        } else {
            session.stopRemoteApp()
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        }
    }

    session.disconnect()
    exit(allPassed ? 0 : 2)
}

@main
struct KagamiMacApp: App {
    @StateObject private var session = KagamiSession()
    @StateObject private var hostStore = HostStore()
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
        Window("Kagami 控制台", id: "console") {
            ConsoleView(session: session, hostStore: hostStore, cli: cli)
        }
        .defaultSize(width: 1040, height: 640)

        Window(session.windowTitle, id: "game-player") {
            GamePlayerWindowView(session: session)
        }
        .defaultSize(width: 1280, height: 748)
        .commands {
            CommandMenu("Stream") {
                Button(session.showHud ? "隐藏指示条" : "显示指示条") {
                    session.showHud.toggle()
                }
                .keyboardShortcut("i", modifiers: .command)

                Button(session.losslessRefinementEnabled ? "关闭无损文字锐化" : "开启无损文字锐化") {
                    session.toggleLosslessRefinement()
                }
                .keyboardShortcut("l", modifiers: .command)

                Button(session.fpsPointerLock ? "退出 FPS 锁鼠" : "开启 FPS 锁鼠") {
                    session.fpsPointerLock.toggle()
                }
                .keyboardShortcut("g", modifiers: .command)

                Button("切换全屏模式") {
                    NSApp.keyWindow?.toggleFullScreen(nil)
                }
                .keyboardShortcut("f", modifiers: .command)

                Divider()

                Button("停止远端运行") {
                    session.stopRemoteApp()
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            }
        }
    }
}
