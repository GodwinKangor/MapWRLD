import CoreGraphics
import ImageIO

/// Converts between what the user sees (the image rotated for display by its EXIF orientation)
/// and the stored image's native pixel grid, which is what capture.json records.
/// Pure and unit-tested (PixelGridTests): a wrong mapping here would rotate or mirror every corner.
struct PixelGrid: Equatable {
    /// Stored (native) pixel size.
    let width: Double
    let height: Double
    /// EXIF orientation 1...8 (CGImagePropertyOrientation raw value).
    let orientation: UInt32

    /// Size of the image as displayed (axes swap for 90-degree orientations).
    var displaySize: CGSize {
        swapsAxes ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    var swapsAxes: Bool { [5, 6, 7, 8].contains(orientation) }

    /// Display pixel (origin top-left of the displayed image) -> native pixel.
    func native(fromDisplay p: CGPoint) -> CGPoint {
        let x = Double(p.x), y = Double(p.y)
        switch orientation {
        case 2: return CGPoint(x: width - x, y: y)                 // mirrored horizontally
        case 3: return CGPoint(x: width - x, y: height - y)        // rotated 180
        case 4: return CGPoint(x: x, y: height - y)                // mirrored vertically
        case 5: return CGPoint(x: y, y: x)                         // transposed
        case 6: return CGPoint(x: y, y: height - x)                // display = native rotated 90 CW
        case 7: return CGPoint(x: width - y, y: height - x)        // transverse
        case 8: return CGPoint(x: width - y, y: x)                 // display = native rotated 90 CCW
        default: return CGPoint(x: x, y: y)
        }
    }

    /// Native pixel -> display pixel (inverse of `native(fromDisplay:)`).
    func display(fromNative p: CGPoint) -> CGPoint {
        let x = Double(p.x), y = Double(p.y)
        switch orientation {
        case 2: return CGPoint(x: width - x, y: y)
        case 3: return CGPoint(x: width - x, y: height - y)
        case 4: return CGPoint(x: x, y: height - y)
        case 5: return CGPoint(x: y, y: x)
        case 6: return CGPoint(x: height - y, y: x)
        case 7: return CGPoint(x: height - y, y: width - x)
        case 8: return CGPoint(x: y, y: width - x)
        default: return CGPoint(x: x, y: y)
        }
    }

    /// EXIF orientation for a photo taken with the back camera, from the interface orientation.
    /// The back sensor's native "up" is the phone's landscape-right edge.
    static func exifOrientation(portrait: Bool, upsideDown: Bool = false, landscapeLeft: Bool = false) -> UInt32 {
        if portrait { return upsideDown ? 8 : 6 }
        return landscapeLeft ? 3 : 1
    }
}
