import CoreGraphics
import Foundation
import CouchWatch

/// Small grayscale copies live only for this run of the camera. Coordinates
/// use the same normalized, top-left system as WatchArea and DogDetection.
struct VisitImage {
    private static let width = 192, height = 108
    private let pixels: [UInt8]
    let size: CGSize

    init?(_ image: CGImage) {
        size = CGSize(width: image.width, height: image.height)
        let w = Self.width, h = Self.height
        var bytes = [UInt8](repeating: 0, count: w * h)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: w, height: h,
                    bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        pixels = bytes
    }

    private func value(_ x: CGFloat, _ y: CGFloat) -> Int {
        let column = min(Self.width - 1, max(0, Int(x * CGFloat(Self.width))))
        let row = min(Self.height - 1, max(0, Int(y * CGFloat(Self.height))))
        return Int(pixels[row * Self.width + column])
    }

    /// Compensate for small lighting changes using points outside the animal.
    /// A large, inconsistent scene change invalidates the comparison.
    func exposure(from other: Self, excluding box: CGRect) -> Int? {
        guard size == other.size else { return nil }
        var offsets: [Int] = []
        for y in stride(from: 3, to: Self.height, by: 6) {
            for x in stride(from: 3, to: Self.width, by: 6) {
                if box.contains(CGPoint(x: CGFloat(x) / CGFloat(Self.width), y: CGFloat(y) / CGFloat(Self.height))) { continue }
                let index = y * Self.width + x
                offsets.append(Int(pixels[index]) - Int(other.pixels[index]))
            }
        }
        guard offsets.count >= 64 else { return nil }
        offsets.sort()
        let offset = offsets[offsets.count / 2]
        guard abs(offset) <= 36, offsets.filter({ abs($0 - offset) > 28 }).count * 6 < offsets.count else { return nil }
        return offset
    }

    /// Sample the interior separately from the border so that the couch
    /// showing through the corners of a dog box can't keep a visit alive.
    static func patchPoint(_ index: Int, in box: CGRect) -> CGPoint {
        CGPoint(x: box.minX + box.width * (0.12 + CGFloat(index % 20) * 0.04),
                y: box.minY + box.height * (0.12 + CGFloat(index / 20) * 0.04))
    }

    func patch(_ box: CGRect) -> [Int] {
        (0..<400).map { index in
            let point = Self.patchPoint(index, in: box)
            return value(point.x, point.y)
        }
    }

    func surround(_ box: CGRect) -> Int {
        let ring = box.insetBy(dx: -0.07 * box.width, dy: -0.07 * box.height)
        var values: [Int] = []
        for i in 0..<20 {
            let t = (CGFloat(i) + 0.5) / 20
            let x = ring.minX + t * ring.width, y = ring.minY + t * ring.height
            values += [value(x, ring.minY), value(x, ring.maxY), value(ring.minX, y), value(ring.maxX, y)]
        }
        return values.sorted()[values.count / 2]
    }

    /// The dog may simply have shifted to the other end of the couch.
    /// Sample the entire quadrilateral before treating the original spot as vacant.
    func looksEmpty(comparedTo clear: Self, shift: Int, seat: Seat, dog: CGRect) -> Bool {
        guard seat.valid else { return false }
        func between(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint {
            CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
        }
        let corners = seat.corners
        var changed = 0, footprint = 0
        for row in 0..<24 {
            let t = (CGFloat(row) + 0.5) / 24
            let left = between(corners[0], corners[3], t), right = between(corners[1], corners[2], t)
            for column in 0..<40 {
                let p = between(left, right, (CGFloat(column) + 0.5) / 40)
                if dog.contains(p) { footprint += 1 }
                if abs(value(p.x, p.y) - clear.value(p.x, p.y) - shift) > 24 { changed += 1 }
            }
        }
        return footprint >= 6 && changed <= footprint / 6
    }
}

struct VisitPresence {
    enum Match: Equatable {
        case occupied(CGRect)
        case empty

        var occupancy: VisitOccupancy {
            switch self {
            case .occupied: return .occupied
            case .empty: return .empty
            }
        }
    }

    private struct Anchor {
        let id: UUID
        let image: VisitImage
        let box: CGRect
    }

    private var anchor: Anchor?
    private var clearViews: [UUID: VisitImage] = [:]
    private var awayChecks: [UUID: Int] = [:]

    /// Only actual recognitions can teach us what the dog or an empty seat
    /// looks like. In particular, a sleeping dog may be present at startup.
    mutating func observe(_ frame: Frame, areas: [WatchArea], matched: WatchArea?, visit: Visit?) {
        if anchor?.id != visit?.id { anchor = nil }
        guard let image = frame.appearance, let result = frame.detection, !result.failed,
              let box = result.box else { awayChecks.removeAll(); return }
        for area in areas {
            // A second dog can occupy an area that isn't driving this visit.
            guard result.dogs.allSatisfy({ area.seat.coverage(of: $0.box) == 0 }) else {
                awayChecks[area.id] = nil
                continue
            }
            awayChecks[area.id, default: 0] += 1
            if awayChecks[area.id, default: 0] >= Tracker.exitChecksRequired, area.id != visit?.area.id {
                clearViews[area.id] = image
            }
        }
        if let visit, visit.area.id == matched?.id {
            anchor = Anchor(id: visit.id, image: image, box: box)
        }
    }

    func match(_ frame: Frame, visit: Visit?) -> Match? {
        guard let visit, let anchor, anchor.id == visit.id, let image = frame.appearance,
              frame.detection?.needsCloseUp == true else { return nil }
        let box = anchor.box
        guard box.width >= 0.04, box.height >= 0.065,
              let light = image.exposure(from: anchor.image, excluding: box) else { return nil }
        let original = anchor.image.patch(box)
        let current = image.patch(box)
        let ring = anchor.image.surround(box)
        let clear = clearViews[visit.area.id]
        let shift = clear.flatMap { anchor.image.exposure(from: $0, excluding: box) }
        func backgroundAt(_ position: CGRect) -> [Int]? {
            guard let clear, let shift else { return nil }
            return clear.patch(position).map { $0 + shift }
        }
        let background = backgroundAt(box)
        // Ignore pixels that already looked like the background. Without a
        // clear view we can still follow a high-contrast coat, never certify an exit.
        let foreground = original.indices.filter { abs(original[$0] - (background?[$0] ?? ring)) >= 24 }
        guard foreground.count >= original.count / 5 else { return nil }

        func matches(_ patch: [Int], at position: CGRect) -> Bool {
            let border = image.surround(position)
            let backdrop = position == box ? background : backgroundAt(position)
            let previous = position == box ? nil : anchor.image.patch(position)
            let matching = foreground.filter { i in
                let contrast = original[i] - (background?[i] ?? ring)
                let close = abs(patch[i] - light - original[i]) <= max(18, abs(contrast) / 3)
                guard close else { return false }
                // Outside the original box we saw the background at the last
                // sighting. It must have changed, even for a partly overlapping move.
                if let previous, !box.contains(VisitImage.patchPoint(i, in: position)) {
                    return abs(patch[i] - light - previous[i]) >= 16
                }
                let behind = backdrop.map { $0[i] + light } ?? border
                return abs(patch[i] - behind) >= 16
            }
            // Allow the head and legs to fold in while the torso stays visible.
            return matching.count * 100 >= foreground.count * 45
        }

        if let moved = frame.trackedBox, moved.width >= box.width * 0.4, moved.height >= box.height * 0.4,
           CGRect(x: 0, y: 0, width: 1, height: 1).contains(moved),
           visit.area.seat.classify(moved) == .on, matches(image.patch(moved), at: moved) {
            return .occupied(moved)
        }
        if matches(current, at: box) { return .occupied(box) }
        if let background, let clear, let shift {
            let restored = foreground.filter { abs(current[$0] - light - background[$0]) <= 14 }
            if restored.count * 10 >= foreground.count * 9,
               image.looksEmpty(comparedTo: clear, shift: shift + light, seat: visit.area.seat, dog: box) {
                return .empty
            }
        }
        return nil
    }
}
