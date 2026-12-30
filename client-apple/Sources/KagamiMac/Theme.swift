import AppKit
import SwiftUI

/// High-contrast "Sakura Twilight (桜宵)" palette designed strictly for dark glass legibility.
enum KagamiTheme {
    static let bgTop = Color(red: 0.045, green: 0.038, blue: 0.095)
    static let bgMid = Color(red: 0.085, green: 0.058, blue: 0.155)
    static let bgBottom = Color(red: 0.050, green: 0.068, blue: 0.135)

    static let sidebarBg = Color(red: 0.062, green: 0.050, blue: 0.125).opacity(0.92)
    static let cardBg = Color(red: 0.105, green: 0.085, blue: 0.185).opacity(0.88)
    static let cardHoverBg = Color(red: 0.145, green: 0.115, blue: 0.245).opacity(0.94)
    static let inputBg = Color(red: 0.075, green: 0.062, blue: 0.140)

    static let textPrimary = Color(red: 0.98, green: 0.96, blue: 1.00)
    static let textSecondary = Color(red: 0.78, green: 0.74, blue: 0.89)
    static let textMuted = Color(red: 0.56, green: 0.52, blue: 0.70)

    static let sakura = Color(red: 0.98, green: 0.48, blue: 0.76)
    static let lavender = Color(red: 0.69, green: 0.54, blue: 1.00)
    static let sky = Color(red: 0.32, green: 0.78, blue: 1.00)
    static let mint = Color(red: 0.25, green: 0.90, blue: 0.66)
    static let amber = Color(red: 1.00, green: 0.70, blue: 0.32)

    static let sakuraGradient = LinearGradient(
        colors: [sakura, lavender],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let borderGradient = LinearGradient(
        colors: [
            sakura.opacity(0.38),
            lavender.opacity(0.28),
            sky.opacity(0.22),
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static func accent(for category: String) -> Color {
        switch category.lowercased() {
        case "desktop": return sky
        case "galgame": return sakura
        case "fps": return amber
        case "launcher": return lavender
        default: return mint
        }
    }

    static func icon(for category: String) -> String {
        switch category.lowercased() {
        case "desktop": return "macwindow.on.rectangle"
        case "galgame": return "sparkles.rectangle.stack.fill"
        case "fps": return "scope"
        case "launcher": return "gamecontroller.fill"
        default: return "waveform.path.ecg.rectangle"
        }
    }
}

/// Manages optional user-chosen anime hero backdrop stored in `~/Library/Application Support/Kagami/backdrop.png`.
final class BackdropStore: ObservableObject {
    @Published var image: NSImage?

    private var backdropURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Kagami", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("backdrop.png")
    }

    init() {
        reload()
    }

    func reload() {
        if FileManager.default.fileExists(atPath: backdropURL.path),
           let img = NSImage(contentsOf: backdropURL) {
            self.image = img
        } else {
            self.image = nil
        }
    }

    func pickCustomBackdrop() {
        let panel = NSOpenPanel()
        panel.title = "选择 Kagami 二次元背景图"
        panel.allowedContentTypes = [.png, .jpeg, .webP, .heic]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let src = panel.url, let img = NSImage(contentsOf: src) {
            if let tiff = img.tiffRepresentation,
               let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: backdropURL)
                self.image = NSImage(data: png)
            }
        }
    }

    func clearBackdrop() {
        try? FileManager.default.removeItem(at: backdropURL)
        self.image = nil
    }
}

/// Procedural anime twilight sky with soft sakura-moon glow and gently drifting cherry blossom petals.
struct SakuraAtmosphereView: View {
    var paused: Bool = false

    private struct Petal {
        let xPhase: Double
        let yPhase: Double
        let speed: Double
        let size: CGFloat
        let sway: Double
        let opacity: Double
        let isPink: Bool
    }

    private let petals: [Petal] = (0..<18).map { i in
        let d = Double(i)
        return Petal(
            xPhase: (d * 0.173).truncatingRemainder(dividingBy: 1.0),
            yPhase: (d * 0.291).truncatingRemainder(dividingBy: 1.0),
            speed: 0.018 + Double(i % 5) * 0.005,
            size: CGFloat(5 + (i % 4) * 2),
            sway: 14.0 + Double(i % 3) * 8.0,
            opacity: 0.16 + Double(i % 4) * 0.07,
            isPink: i % 3 != 0
        )
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [KagamiTheme.bgTop, KagamiTheme.bgMid, KagamiTheme.bgBottom],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // Soft moonlight & sakura radial halos
            RadialGradient(
                colors: [KagamiTheme.sakura.opacity(0.16), .clear],
                center: .topTrailing,
                startRadius: 20,
                endRadius: 420
            )
            RadialGradient(
                colors: [KagamiTheme.lavender.opacity(0.14), .clear],
                center: .bottomLeading,
                startRadius: 20,
                endRadius: 460
            )

            if !paused {
                TimelineView(.animation(minimumInterval: 1.0 / 20.0)) { timeline in
                    let t = timeline.date.timeIntervalSinceReferenceDate
                    Canvas { ctx, size in
                        for p in petals {
                            let progress = (p.yPhase + t * p.speed).truncatingRemainder(dividingBy: 1.0)
                            let y = progress * Double(size.height + 30) - 15
                            let x = p.xPhase * Double(size.width) + sin(t * 0.9 + p.xPhase * 12) * p.sway
                            let rect = CGRect(x: x, y: y, width: Double(p.size * 1.45), height: Double(p.size * 0.85))
                            var path = Path(ellipseIn: rect)
                            let angle = Angle(radians: sin(t + p.yPhase * 8) * 0.7 + 0.5)
                            let center = CGPoint(x: rect.midX, y: rect.midY)
                            let transform = CGAffineTransform(translationX: center.x, y: center.y)
                                .rotated(by: CGFloat(angle.radians))
                                .translatedBy(x: -center.x, y: -center.y)
                            path = path.applying(transform)
                            let col = p.isPink
                                ? KagamiTheme.sakura.opacity(p.opacity)
                                : KagamiTheme.lavender.opacity(p.opacity)
                            ctx.fill(path, with: .color(col))
                        }
                    }
                }
                .allowsHitTesting(false)
            }
        }
    }
}
