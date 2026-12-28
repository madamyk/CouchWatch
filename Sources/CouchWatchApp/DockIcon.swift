import AppKit

enum DockIcon {
    // The bundled artwork has a mint paw and teal surround. Use the green
    // channel for shading, retaining the blue camera glass and white highlights.
    static func tinted(_ icon: NSImage, rgb: Int) -> NSImage? {
        let size = 512
        var rect = CGRect(x: 0, y: 0, width: size, height: size)
        guard let source = icon.cgImage(forProposedRect: &rect, context: nil, hints: nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                  bytesPerRow: size * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { return nil }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: size, height: size))
        let base = Accent(0x0F1419)
        let tint = Accent(rgb)
        let paw = tint.luminance < 0.18 ? tint.mixed(with: Accent(0xFFFFFF), amount: 0.32) : tint
        let shades = (0...255).map { green -> Accent in
            let level = Double(green) / 255
            return base.mixed(with: paw, amount: level * level)
        }
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        for i in stride(from: 0, to: size * size * 4, by: 4) {
            let alpha = Int(bytes[i + 3])
            let green = Int(bytes[i + 1])
            guard alpha > 0 else { continue }
            // Keep the glass at the center of the paw blue. The outer rim
            // also has blue reflections, but should follow the accent.
            let x = i / 4 % size - 251
            let y = i / 4 / size - 329
            if x * x + y * y < 51 * 51 { continue }
            let shade = shades[min(255, green * 255 / alpha)]
            let shine = max(0, Double(bytes[i]) / Double(alpha) - 0.52) * 2
            func channel(_ component: Double) -> UInt8 {
                UInt8((Double(alpha) * (component + (1 - component) * shine)).rounded())
            }
            bytes[i] = channel(shade.r)
            bytes[i + 1] = channel(shade.g)
            bytes[i + 2] = channel(shade.b)
        }
        guard let result = context.makeImage() else { return nil }
        return NSImage(cgImage: result, size: icon.size)
    }
}

// iOS supplies the mask. Fill a square with the Dock artwork, trimming its
// macOS padding and keeping the camera glass and accent treatment identical.
@MainActor struct HomeScreenIcon {
    static let path = "/apple-touch-icon.png"
    private var cached: (rgb: Int, png: Data)?

    static func url(for rgb: Int) -> String {
        path + String(format: "?v=%06X", rgb)
    }

    static func page(_ html: Data, rgb: Int) -> Data {
        Data(String(decoding: html, as: UTF8.self).replacingOccurrences(of: path, with: url(for: rgb)).utf8)
    }

    mutating func png(resources: URL, rgb: Int) -> Data? {
        if let cached, cached.rgb == rgb { return cached.png }
        guard let icon = NSImage(contentsOf: resources.appendingPathComponent("CouchWatch.icns")),
              let tinted = DockIcon.tinted(icon, rgb: rgb),
              let image = tinted.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: 180, height: 180, bitsPerComponent: 8,
                  bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.setFillColor(red: 0.06, green: 0.08, blue: 0.10, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 180, height: 180))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: -20, y: -20, width: 220, height: 220))
        guard let output = context.makeImage(),
              let png = NSBitmapImageRep(cgImage: output).representation(using: .png, properties: [:])
        else { return nil }
        cached = (rgb, png)
        return png
    }
}
