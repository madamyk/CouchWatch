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

    fileprivate func value(_ x: CGFloat, _ y: CGFloat) -> Int {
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
            // Match in either orientation. A dog can turn around while
            // lying down. Evaluate each orientation as a whole so unrelated
            // pixels on the two sides cannot add up to a match.
            func consistent(mirrored: Bool) -> Bool {
                var count = 0
                for i in foreground {
                    let j = mirrored ? i + 19 - 2 * (i % 20) : i
                    let contrast = original[i] - (background?[i] ?? ring)
                    guard abs(patch[j] - light - original[i]) <= max(18, abs(contrast) / 3) else { continue }
                    // Beyond the recognized dog, unchanged furniture cannot
                    // support a match even if it has exactly the right color.
                    if let previous, !box.contains(VisitImage.patchPoint(j, in: position)) {
                        guard abs(patch[j] - light - previous[j]) >= 16 else { continue }
                    } else {
                        let behind = backdrop.map { $0[j] + light } ?? border
                        guard abs(patch[j] - behind) >= 16 else { continue }
                    }
                    count += 1
                }
                // The torso may remain visible as the head and legs fold in.
                return count * 100 >= foreground.count * 45
            }
            return consistent(mirrored: false) || (frame.trackedBox == position && consistent(mirrored: true))
        }

        if let moved = frame.trackedBox, moved.width >= box.width * 0.4, moved.height >= box.height * 0.3,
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

extension VisitImage {
    /// Compare to the last significant change, so a series of small shifts
    /// also wakes the tracker. Include the edges of the original rectangle.
    func changed(in box: CGRect, comparedTo other: Self) -> Bool {
        guard size == other.size else { return true }
        let region = box.insetBy(dx: -box.width * 0.2, dy: -box.height * 0.2)
        var changed = 0
        for i in 0..<400 {
            let p = Self.patchPoint(i, in: region)
            if abs(value(p.x, p.y) - other.value(p.x, p.y)) > 22 { changed += 1 }
            if changed >= 40 { return true }
        }
        return false
    }
}

/// A local shape proposal, never a replacement for the visit's appearance
/// check. The coat and the scene stay anchored to a real recognition while
/// the search window follows the preceding preview frame.
struct DogShape {
    private let image: VisitImage
    private let box: CGRect
    private let coat: Int
    private let tolerance: Int

    init?(image: VisitImage, box: CGRect) {
        guard box.width >= 0.04, box.height >= 0.065 else { return nil }
        let ring = image.surround(box)
        let foreground = image.patch(box).filter { abs($0 - ring) >= 24 }.sorted()
        guard foreground.count >= 80 else { return nil }
        self.image = image
        self.box = box
        coat = foreground[foreground.count / 2]
        tolerance = min(40, max(18, abs(coat - ring) / 3))
    }

    func fit(_ current: VisitImage, near last: CGRect, prediction: CGRect?) -> CGRect? {
        let window = last.insetBy(dx: -0.5 * box.width, dy: -0.5 * box.height)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !window.isEmpty, let light = current.exposure(from: image, excluding: box.union(last)) else { return nil }
        // Robust bounds from the marginal distributions of coat pixels.
        // Ignore nearby matching furniture already visible in the seed.
        let n = 40
        var columns = [Int](repeating: 0, count: n), rows = columns, count = 0
        let dx = window.width / CGFloat(n), dy = window.height / CGFloat(n)
        for y in 0..<n {
            for x in 0..<n {
                let p = CGPoint(x: window.minX + (CGFloat(x) + 0.5) * dx,
                                y: window.minY + (CGFloat(y) + 0.5) * dy)
                let value = current.value(p.x, p.y) - light
                guard abs(value - coat) <= tolerance,
                      box.contains(p) || abs(image.value(p.x, p.y) - value) >= 16 else { continue }
                columns[x] += 1
                rows[y] += 1
                count += 1
            }
        }
        guard count >= 24 else { return nil }
        func bounds(_ histogram: [Int]) -> (Int, Int) {
            var low = 0, high = n, left = 0, right = 0
            let trim = count / 25
            while left + histogram[low] <= trim { left += histogram[low]; low += 1 }
            while right + histogram[high - 1] <= trim { high -= 1; right += histogram[high] }
            return (low, high)
        }
        let (x0, x1) = bounds(columns), (y0, y1) = bounds(rows)
        let body = CGRect(x: window.minX + CGFloat(x0) * dx, y: window.minY + CGFloat(y0) * dy,
                          width: CGFloat(x1 - x0) * dx, height: CGFloat(y1 - y0) * dy)
        // Reject sparse patches, implausible scale changes and jumps to a
        // different object. Small padding restores the trimmed coat edges.
        let fit = body.insetBy(dx: -body.width * 0.09, dy: -body.height * 0.09)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard count * 2 >= (x1 - x0) * (y1 - y0),
              (0.4...2).contains(fit.width / box.width), (0.3...2).contains(fit.height / box.height),
              fit.intersects(last), prediction?.intersects(fit) != false else { return nil }
        return fit
    }
}
