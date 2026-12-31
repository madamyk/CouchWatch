import SwiftUI

enum CameraAppearance: String, CaseIterable {
    case system = "System", light = "Light", dark = "Dark"

    var scheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var symbol: String {
        switch self {
        case .system: return "desktopcomputer"
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        }
    }
}

// Store the user's actual sRGB choice. Only text, thin strokes and controls
// need a contrast-adjusted variant for the current appearance.
struct Accent: Equatable {
    static let original = 0x82EBC4
    let r: Double
    let g: Double
    let b: Double

    init(_ rgb: Int) {
        r = Double((rgb >> 16) & 255) / 255
        g = Double((rgb >> 8) & 255) / 255
        b = Double(rgb & 255) / 255
    }

    init?(_ color: Color) {
        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        r = min(1, max(0, rgb.redComponent))
        g = min(1, max(0, rgb.greenComponent))
        b = min(1, max(0, rgb.blueComponent))
    }

    var value: Int { Int((r * 255).rounded()) << 16 | Int((g * 255).rounded()) << 8 | Int((b * 255).rounded()) }
    var color: Color { Color(red: r, green: g, blue: b) }
    var luminance: Double {
        func linear(_ x: Double) -> Double { x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }
    var foreground: Color { luminance > 0.179 ? .black : .white }

    func mixed(with other: Accent, amount: Double) -> Accent {
        func blend(_ a: Double, _ b: Double) -> Int { Int(((a + (b - a) * amount) * 255).rounded()) }
        return Accent(blend(r, other.r) << 16 | blend(g, other.g) << 8 | blend(b, other.b))
    }

    func readable(dark: Bool) -> Accent {
        var result = self
        let target = Accent(dark ? 0xFFFFFF : 0)
        for step in 1...20 {
            if dark ? result.luminance >= 0.42 : result.luminance <= 0.105 { break }
            result = mixed(with: target, amount: Double(step) / 20)
        }
        return result
    }
}

struct DogPalette {
    let dark: Bool
    let accent: Color
    let fill: Color
    let onFill: Color
    let surface: Color
    let chrome: Color
    let onChrome: Color
    let preview: [Color]
    var subtle: Color { Color.primary.opacity(dark ? 0.075 : 0.06) }
    var inset: Color { dark ? .black.opacity(0.23) : .black.opacity(0.055) }
    var sidebar: Color { dark ? .white.opacity(0.04) : .white.opacity(0.64) }

    init(scheme: ColorScheme, rgb: Int, titleBarRGB: Int? = nil) {
        dark = scheme == .dark
        let tint = Accent(rgb)
        let visible = tint.readable(dark: dark)
        accent = visible.color
        fill = tint.color
        onFill = tint.foreground
        let base = Accent(dark ? 0x0F1419 : 0xFAFAFB)
        surface = base.mixed(with: visible, amount: 0.035).color
        let bar = titleBarRGB.map(Accent.init) ?? base.mixed(with: tint, amount: dark ? 0.22 : 0.25)
        chrome = bar.color
        onChrome = bar.foreground
        preview = [base.mixed(with: visible, amount: dark ? 0.16 : 0.12).color,
                   base.mixed(with: visible, amount: dark ? 0.01 : 0.045).color]
    }
}

private struct PaletteKey: EnvironmentKey {
    static let defaultValue = DogPalette(scheme: .dark, rgb: Accent.original)
}

extension EnvironmentValues {
    var dogPalette: DogPalette {
        get { self[PaletteKey.self] }
        set { self[PaletteKey.self] = newValue }
    }
}

struct CameraWindowStyle: ViewModifier {
    @AppStorage("appearance") private var appearance: CameraAppearance = .dark
    @AppStorage("accentRGB") private var rgb = Accent.original
    @AppStorage("titleBarRGB") private var titleBarRGB: Int?
    @Environment(\.colorScheme) private var system

    func body(content: Content) -> some View {
        let palette = DogPalette(scheme: appearance.scheme ?? system, rgb: rgb, titleBarRGB: titleBarRGB)
        content
            .environment(\.dogPalette, palette)
            .tint(palette.accent)
            .background(TitleBarColor(color: palette.chrome))
            .toolbarBackground(.hidden, for: .windowToolbar)
            .preferredColorScheme(appearance.scheme)
            .onChange(of: rgb) { _, _ in CouchWatchDelegate.scheduleDockIconUpdate() }
    }
}

// Let the native title bar draw over the window background, retaining its
// drag region, standard controls, double-click behavior and accessibility.
private struct TitleBarColor: NSViewRepresentable {
    let color: Color

    final class Host: NSView {
        var tint: NSColor? { didSet { if oldValue != tint { apply() } } }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }
        private func apply() {
            guard let window, let tint else { return }
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            window.titlebarAppearsTransparent = true
            window.backgroundColor = tint
        }
    }

    func makeNSView(context: Context) -> Host { Host() }
    func updateNSView(_ view: Host, context: Context) { view.tint = NSColor(color) }
}

struct AppearanceSettings: View {
    var compact = false
    @AppStorage("appearance") private var appearance: CameraAppearance = .dark
    @AppStorage("accentRGB") private var rgb = Accent.original
    @AppStorage("titleBarRGB") private var titleBarRGB: Int?
    @Environment(\.dogPalette) private var palette
    private let swatches = [
        ("Mint", Accent.original), ("Sky", 0x70B6FF), ("Lilac", 0xBEA1FB),
        ("Honey", 0xEEAF52), ("Chestnut", 0xA65936), ("Cream", 0xFFEAC1)
    ]

    private func sampleWindow(_ scheme: ColorScheme) -> some View {
        let colors = DogPalette(scheme: scheme, rgb: rgb, titleBarRGB: titleBarRGB)
        return VStack(spacing: 0) {
            HStack(spacing: 3) {
                ForEach(0..<3) { _ in
                    Circle().fill(colors.onChrome.opacity(0.55)).frame(width: 4, height: 4)
                }
                Spacer()
            }
            .padding(.horizontal, 7).frame(height: 15).background(colors.chrome, in: Rectangle())
            VStack(spacing: 7) {
                Image(systemName: "pawprint.fill").font(.system(size: 19)).foregroundStyle(colors.accent)
                Capsule().fill(colors.fill).frame(width: 42, height: 5)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(colors.surface, in: Rectangle())
        }
    }

    private func preview(_ mode: CameraAppearance, selected: Bool) -> some View {
        ZStack {
            sampleWindow(mode.scheme ?? .light)
            if mode == .system {
                sampleWindow(.dark).mask {
                    HStack(spacing: 0) { Color.clear; Color.black }
                }
            }
        }
        .frame(height: compact ? 60 : 76)
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(selected ? palette.accent : Color.primary.opacity(0.16), lineWidth: selected ? 2 : 1)
        }
        .accessibilityHidden(true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 7 : 11) {
            Text("Appearance").font(.headline)
            HStack(spacing: 12) {
                ForEach(CameraAppearance.allCases, id: \.self) { mode in
                    let selected = mode == appearance
                    Button { appearance = mode } label: {
                        VStack(spacing: 4) {
                            preview(mode, selected: selected)
                            HStack(spacing: 5) {
                                Image(systemName: mode.symbol)
                                Text(mode.rawValue)
                            }
                            .font(.callout.weight(.medium))
                            .frame(maxWidth: .infinity, minHeight: 24)
                            .foregroundStyle(selected ? palette.accent : .secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            HStack(spacing: 6) {
                Text("Accent").font(.callout.weight(.medium)).fixedSize()
                Spacer(minLength: 0)
                ForEach(swatches, id: \.1) { name, value in
                    let swatch = Accent(value)
                    Button { rgb = value } label: {
                        Circle().fill(swatch.color).frame(width: 22, height: 22)
                            .overlay { Circle().strokeBorder(.primary.opacity(0.16)) }
                            .overlay {
                                if rgb == value {
                                    Image(systemName: "checkmark").font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(swatch.foreground)
                                }
                            }
                    }
                    .buttonStyle(.plain).help(name).accessibilityLabel(name)
                    .accessibilityAddTraits(rgb == value ? .isSelected : [])
                }
                ColorPicker("Custom accent", selection: Binding(
                    get: { Accent(rgb).color },
                    set: { if let selected = Accent($0) { rgb = selected.value } }
                ), supportsOpacity: false)
                .labelsHidden().help("Choose a custom accent")
                .overlay {
                    Image(systemName: "eyedropper").font(.caption.bold()).foregroundStyle(Accent(rgb).foreground)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            HStack(spacing: 8) {
                Text("Title bar").font(.callout.weight(.medium))
                Spacer()
                if titleBarRGB != nil {
                    Button("Use accent") { titleBarRGB = nil }
                        .buttonStyle(.link).font(.callout)
                } else {
                    Text("Matches accent").font(.callout).foregroundStyle(.secondary)
                }
                ColorPicker("Title bar color", selection: Binding(
                    get: { palette.chrome },
                    set: { if let selected = Accent($0) { titleBarRGB = selected.value } }
                ), supportsOpacity: false)
                .labelsHidden().help("Choose a custom title bar color")
            }
        }
    }
}
