import CoreGraphics
import ImageIO
import XCTest
@testable import MapWRLDCapture

/// The photo file itself must say where it was taken, readable by any EXIF tool.
final class LocationTests: XCTestCase {
    private let mcnutt = CaptureDocument.Location(
        latitude: 43.703412, longitude: -72.290345, horizontalAccuracyM: 4.7, altitudeMslM: 160.2, ellipsoidalAltitudeM: 131.9,
        verticalAccuracyM: 3.1, fixTimestamp: "2026-11-26T17:04:05.250Z", fixAgeS: 0.4, speedMps: 0, trueHeadingDeg: 92.5,
        magneticHeadingDeg: 107.1, headingAccuracyDeg: 8, headingReference: "test", interfaceOrientation: "portrait", precise: true, source: "test")

    private func image() -> CGImage {
        let ctx = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.6, green: 0.3, blue: 0.2, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        return ctx.makeImage()!
    }

    func testJPEGCarriesGPSWithCorrectHemispheres() throws {
        let data = try ARCapture.jpeg(image(), orientation: 6, exif: [:], gps: LocationService.exifGPS(mcnutt))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let gps = try XCTUnwrap(props[kCGImagePropertyGPSDictionary] as? [CFString: Any])
        XCTAssertEqual(gps[kCGImagePropertyGPSLatitude] as? Double ?? 0, 43.703412, accuracy: 1e-6)
        XCTAssertEqual(gps[kCGImagePropertyGPSLatitudeRef] as? String, "N")
        XCTAssertEqual(gps[kCGImagePropertyGPSLongitude] as? Double ?? 0, 72.290345, accuracy: 1e-6)
        XCTAssertEqual(gps[kCGImagePropertyGPSLongitudeRef] as? String, "W")     // Hanover is west of Greenwich
        XCTAssertEqual(gps[kCGImagePropertyGPSHPositioningError] as? Double ?? 0, 4.7, accuracy: 1e-6)
        XCTAssertEqual(gps[kCGImagePropertyGPSImgDirection] as? Double ?? 0, 92.5, accuracy: 1e-6)
        XCTAssertEqual(gps[kCGImagePropertyGPSDateStamp] as? String, "2026:11:26")
        // pixels stay in the native grid; the tag only says how to display them
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 64)
        XCTAssertEqual(props[kCGImagePropertyOrientation] as? Int, 6)
    }

    func testLocationIsInCaptureJSON() throws {
        var doc = CaptureDocument(captureId: "C", sessionId: "", buildingId: "b", surfaceIds: ["s"], primarySurfaceId: "s", kind: "overview",
                                  createdAt: "x", device: .init(model: "t", os: "t", app: "t"),
                                  image: .init(file: "image.jpg", sha256: "", width: 1, height: 1, exifOrientation: 1, format: "jpeg"),
                                  camera: .init(source: "t"), pose: nil, depth: nil)
        doc.location = mcnutt
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(doc)) as! [String: Any]
        let location = try XCTUnwrap(json["location"] as? [String: Any])
        XCTAssertEqual(location["longitude"] as? Double, -72.290345)
        XCTAssertEqual(location["horizontalAccuracyM"] as? Double, 4.7)
    }
}
