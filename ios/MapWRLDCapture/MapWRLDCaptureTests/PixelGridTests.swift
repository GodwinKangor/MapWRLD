import XCTest
@testable import MapWRLDCapture

final class PixelGridTests: XCTestCase {
    func testRoundTripEveryOrientation() {
        for orientation in UInt32(1)...8 {
            let grid = PixelGrid(width: 4032, height: 3024, orientation: orientation)
            for p in [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 2900), CGPoint(x: 4000, y: 17)] {
                let display = grid.display(fromNative: p)
                let back = grid.native(fromDisplay: display)
                XCTAssertEqual(back.x, p.x, accuracy: 1e-9, "orientation \(orientation)")
                XCTAssertEqual(back.y, p.y, accuracy: 1e-9, "orientation \(orientation)")
                XCTAssert(display.x >= 0 && display.x <= grid.displaySize.width && display.y >= 0 && display.y <= grid.displaySize.height)
            }
        }
    }

    /// EXIF 6 (portrait, back camera): the sensor's top-left pixel appears at the display's top-right,
    /// and the display is taller than wide.
    func testPortraitSemantics() {
        let grid = PixelGrid(width: 4032, height: 3024, orientation: 6)
        XCTAssertEqual(grid.displaySize, CGSize(width: 3024, height: 4032))
        let topLeftNative = grid.display(fromNative: .zero)
        XCTAssertEqual(topLeftNative, CGPoint(x: 3024, y: 0))
        // a tap at the display's top-left lands on the sensor's bottom-left
        XCTAssertEqual(grid.native(fromDisplay: .zero), CGPoint(x: 0, y: 3024))
    }

    func testLandscapeIsIdentity() {
        let grid = PixelGrid(width: 4032, height: 3024, orientation: 1)
        XCTAssertEqual(grid.native(fromDisplay: CGPoint(x: 12, y: 34)), CGPoint(x: 12, y: 34))
    }
}
