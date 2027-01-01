import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Sound Analysis can report a one-second window after its midpoint. Retain
/// at most five preview frames and use only frames inside that audio window.
struct BarkCapture {
    let id = UUID()
    private var frames: [Frame] = []
    private var lastAttempt: Date?
    private var busy = false

    mutating func remember(_ frame: Frame) {
        if let last = frames.last, frame.time.timeIntervalSince(last.time) < 0.25 {
            guard frame.detection?.box != nil else { return }
            frames.removeLast()
        }
        if frames.count == 5 { frames.removeFirst() }
        frames.append(frame)
    }

    mutating func begin(at midpoint: Date) -> Frame? {
        guard !busy, lastAttempt.map({ midpoint.timeIntervalSince($0) >= 1 }) ?? true else { return nil }
        let candidates = frames.filter { abs($0.time.timeIntervalSince(midpoint)) <= 0.5 }
        guard let frame = candidates.first(where: { $0.detection?.box != nil }) ??
                candidates.min(by: { abs($0.time.timeIntervalSince(midpoint)) < abs($1.time.timeIntervalSince(midpoint)) })
        else { return nil }
        busy = true
        lastAttempt = midpoint
        return frame
    }

    mutating func finish() { busy = false }

    /// Reuse a scheduled detection only when it belongs to this exact frame.
    /// Extra Vision passes never feed the visit tracker or change its schedule.
    static func jpeg(_ frame: Frame, petFilter: PetFilter = PetFilter()) -> Data? {
        let result = frame.detection ?? DogDetector(filter: petFilter).check(frame.image)
        guard !result.failed, result.box != nil else { return nil }
        let width = min(frame.image.width, 768)
        let height = max(1, frame.image.height * width / frame.image.width)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(frame.image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        guard let scaled = context.makeImage(),
              let output = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(output, scaled, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        return CGImageDestinationFinalize(output) ? data as Data : nil
    }
}
