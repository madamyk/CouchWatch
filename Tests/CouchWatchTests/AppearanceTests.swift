import SwiftUI
import XCTest
@testable import CouchWatchApp

final class AppearanceTests: XCTestCase {
    func testPawProgressTimingAndReducedMotion() {
        for part in 0...4 {
            let peak = 1.4 * 0.28 + Double(part) * 0.14
            XCTAssertEqual(PawProgressStyle.opacity(part: part, time: nil), 1)
            XCTAssertEqual(PawProgressStyle.opacity(part: part, time: peak), 1, accuracy: 0.001)
            XCTAssertEqual(PawProgressStyle.opacity(part: part, time: peak + 1.4), 1, accuracy: 0.001)
            XCTAssertEqual(PawProgressStyle.opacity(part: part, time: peak + 0.7),
                           part == 4 ? 0.75 : 0.35, accuracy: 0.001)
        }
    }

    func testCustomAccentAndContrast() throws {
        for value in [0x000000, 0xFFFFFF, 0xFFEAC1, 0xA65936, 0x777777, 0x2F5180, Accent.original] {
            let accent = Accent(value)
            XCTAssertEqual(Accent(accent.color)?.value, value)
            XCTAssertGreaterThanOrEqual(accent.readable(dark: true).luminance, 0.42)
            XCTAssertLessThanOrEqual(accent.readable(dark: false).luminance, 0.105)
            let foreground = try XCTUnwrap(Accent(accent.foreground))
            let light = max(foreground.luminance, accent.luminance)
            let dark = min(foreground.luminance, accent.luminance)
            XCTAssertGreaterThanOrEqual((light + 0.05) / (dark + 0.05), 4.5)
        }
    }

    @MainActor func testNativeTitleBarFollowsSavedAppearance() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for custom in [nil, 0x203664, 0xFFEAC1] as [Int?] {
            defaults.set(custom, forKey: "titleBarRGB")
            for mode in CameraAppearance.allCases {
                let system: ColorScheme = .light
                let rgb = 0xA65936
                defaults.set(mode.rawValue, forKey: "appearance")
                defaults.set(rgb, forKey: "accentRGB")
                let root = Color.clear.modifier(CameraWindowStyle())
                    .defaultAppStorage(defaults).environment(\.colorScheme, system)
                let host = NSHostingView(rootView: root)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
                                      styleMask: [.titled, .closable], backing: .buffered, defer: true)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                XCTAssertTrue(window.titlebarAppearsTransparent)
                let palette = DogPalette(scheme: mode.scheme ?? system, rgb: rgb)
                XCTAssertEqual(Accent(Color(nsColor: window.backgroundColor))?.value, custom ?? Accent(palette.chrome)?.value)
            }
        }
    }
}
