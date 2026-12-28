import CoreGraphics
import XCTest
import CouchWatch
@testable import CouchWatchApp

final class PreviewTransformTests: XCTestCase {
    let size = CGSize(width: 800, height: 400)
    let mirror = PreviewTransform(mirrored: true)

    func testMirroringAlignsDogAndSeatWithoutChangingCameraCoordinates() {
        let dog = CGRect(x: 0.125, y: 0.25, width: 0.125, height: 0.25)
        let display = mirror.box(dog)
        XCTAssertEqual(display.minX, 0.75)
        XCTAssertEqual(mirror.box(display), dog)
        let seat = Seat.drawing(from: mirror.point(CGPoint(x: 550, y: 150), width: size.width),
                                to: mirror.point(CGPoint(x: 750, y: 250), width: size.width), in: size)
        XCTAssertTrue(seat.valid)
        let displayedSeat = Seat(seat.corners.reversed().map { mirror.point($0) })
        XCTAssertEqual(seat.coverage(of: dog), displayedSeat.coverage(of: display))
        XCTAssertEqual(seat.classify(dog), .on)
        XCTAssertEqual(seat.classify(display), .off)
    }

    func testMirroredDragMoveCornerAndEdge() throws {
        let seat = Seat(rect: CGRect(x: 0.125, y: 0.25, width: 0.25, height: 0.5))
        let drag = CGSize(width: 50, height: 25)
        let delta = mirror.translation(drag)
        let moved = seat.moved(x: delta.width / size.width, y: delta.height / size.height)
        XCTAssertEqual(mirror.point(moved.corners[0]), CGPoint(x: 0.9375, y: 0.3125))
        let edge = try XCTUnwrap(seat.resizing(edge: 3, by: delta, in: size))
        XCTAssertEqual(mirror.point(edge.corners[0]), CGPoint(x: 0.9375, y: 0.25))
        XCTAssertEqual(mirror.point(edge.corners[3]), CGPoint(x: 0.9375, y: 0.75))
        let target = mirror.point(CGPoint(x: 750, y: 125), width: size.width)
        let corner = seat.resizing(corner: 0, to: target, in: size)
        XCTAssertEqual(mirror.point(corner.corners[0]), CGPoint(x: 0.9375, y: 0.3125))
        let normal = PreviewTransform(mirrored: false)
        XCTAssertEqual(normal.translation(drag), drag)
        XCTAssertEqual(normal.point(target, width: size.width), target)
        let box = CGRect(origin: target, size: drag)
        XCTAssertEqual(normal.box(box), box)
    }
}
