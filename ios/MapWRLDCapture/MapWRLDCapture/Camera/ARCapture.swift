import ARKit
import CoreImage
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Facade photos with ARKit: camera pose + tracking quality, intrinsics, EXIF exposure data and
/// (on LiDAR phones) scene depth with per-pixel confidence.
///
/// ARKit owns the camera while this session runs. It must be paused before the AVFoundation still
/// camera starts, and vice versa: the app never runs both (see CameraScreen). Whether the two can be
/// switched quickly and reliably on an iPhone 15 Pro is hardware-dependent and not yet tested.
///
/// Coordinate frames: `pose` is in this AR session's world frame (gravity-aligned, arbitrary origin
/// and heading). It is NOT the building frame; capture.json leaves `arToBuilding` empty until an
/// explicit alignment step computes it. Wall alignment in milestone 1 uses the manual corners.
@MainActor
final class ARCapture: NSObject, ObservableObject, ARSessionDelegate {
    let session = ARSession()
    let sessionId = UUID().uuidString
    @Published private(set) var tracking = "not started"
    @Published private(set) var depthAvailable = false
    private let context = CIContext()

    static var isSupported: Bool { ARWorldTrackingConfiguration.isSupported }

    func start() {
        let config = ARWorldTrackingConfiguration()
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        // a video format that supports captureHighResolutionFrame (full-resolution stills)
        if let format = ARWorldTrackingConfiguration.recommendedVideoFormatForHighResolutionFrameCapturing {
            config.videoFormat = format
        }
        session.delegate = self
        session.run(config, options: [.resetTracking, .removeExistingAnchors])
    }

    func pause() { session.pause() }

    nonisolated func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        let label = Self.describe(camera.trackingState).state
        Task { @MainActor in self.tracking = label }
    }

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let hasDepth = frame.sceneDepth != nil
        Task { @MainActor in if self.depthAvailable != hasDepth { self.depthAvailable = hasDepth } }
    }

    struct Shot {
        let jpeg: Data
        let width: Int
        let height: Int
        let exifOrientation: UInt32
        let camera: CaptureDocument.Camera
        let pose: CaptureDocument.Pose
        let depth: ShotDepth?
    }

    /// One full-resolution still plus the most recent scene depth (taken from the live frame stream:
    /// high-resolution frames do not carry their own depth). The depth's timestamp is recorded so the
    /// pipeline can bound motion between them.
    func capture(orientation: UInt32, location: CaptureDocument.Location? = nil) async throws -> Shot {
        let depthFrame = session.currentFrame
        let frame: ARFrame = try await withCheckedThrowingContinuation { continuation in
            session.captureHighResolutionFrame { frame, error in
                if let frame { continuation.resume(returning: frame) } else { continuation.resume(throwing: error ?? CameraError.noPhotoData) }
            }
        }
        let buffer = frame.capturedImage
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let image = CIImage(cvPixelBuffer: buffer)
        guard let cg = context.createCGImage(image, from: image.extent) else { throw CameraError.noPhotoData }
        let exif = frame.exifData
        let jpeg = try Self.jpeg(cg, orientation: orientation, exif: exif, gps: location.map(LocationService.exifGPS))

        let k = frame.camera.intrinsics // column-major; values are in capturedImage pixels
        let reference = frame.camera.imageResolution
        let intrinsics = CaptureDocument.Intrinsics(fx: Double(k[0][0]), fy: Double(k[1][1]), cx: Double(k[2][0]), cy: Double(k[2][1]),
                                                    referenceWidth: Double(reference.width), referenceHeight: Double(reference.height))
        let t = frame.camera.transform
        let pose = CaptureDocument.Pose(
            frame: "arkit-session:\(sessionId)",
            cameraToWorldRowMajor: (0..<4).map { r in (0..<4).map { c in Double(t[c][r]) } },
            trackingState: Self.describe(frame.camera.trackingState).state,
            trackingReason: Self.describe(frame.camera.trackingState).reason,
            timestampS: frame.timestamp)
        let camera = CaptureDocument.Camera(
            source: "arkit", intrinsics: intrinsics, distortion: nil,
            exposureDurationS: (exif[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue ?? frame.camera.exposureDuration,
            iso: ((exif[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first)?.doubleValue,
            focalLengthMm: (exif[kCGImagePropertyExifFocalLength as String] as? NSNumber)?.doubleValue,
            fNumber: (exif[kCGImagePropertyExifFNumber as String] as? NSNumber)?.doubleValue,
            lensPosition: nil,
            exif: exif.reduce(into: [String: String]()) { $0[$1.key] = String(describing: $1.value).prefix(200).description })

        var depth: ShotDepth?
        if let scene = depthFrame?.sceneDepth {
            depth = (Self.bytes(scene.depthMap, bytesPerPixel: 4), scene.confidenceMap.map { Self.bytes($0, bytesPerPixel: 1) },
                     CVPixelBufferGetWidth(scene.depthMap), CVPixelBufferGetHeight(scene.depthMap), depthFrame!.timestamp)
        }
        return Shot(jpeg: jpeg, width: width, height: height, exifOrientation: orientation, camera: camera, pose: pose, depth: depth)
    }

    typealias ShotDepth = (values: Data, confidence: Data?, width: Int, height: Int, timestamp: Double)

    /// JPEG in the sensor's native orientation with an EXIF orientation tag (pixels are not rotated).
    nonisolated static func jpeg(_ image: CGImage, orientation: UInt32, exif: [String: Any], gps: [String: Any]? = nil) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { throw CameraError.noPhotoData }
        var properties: [CFString: Any] = [
            kCGImagePropertyOrientation: orientation,
            kCGImageDestinationLossyCompressionQuality: 0.92,
            kCGImagePropertyExifDictionary: exif,
        ]
        if let gps { properties[kCGImagePropertyGPSDictionary] = gps }   // where the photo was taken, in the file itself
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CameraError.noPhotoData }
        return data as Data
    }

    /// Row-major little-endian copy of a pixel buffer, dropping row padding.
    nonisolated static func bytes(_ buffer: CVPixelBuffer, bytesPerPixel: Int) -> Data {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return Data() }
        var out = Data(capacity: width * height * bytesPerPixel)
        for row in 0..<height {
            out.append(base.advanced(by: row * stride).assumingMemoryBound(to: UInt8.self), count: width * bytesPerPixel)
        }
        return out
    }

    nonisolated static func describe(_ state: ARCamera.TrackingState) -> (state: String, reason: String?) {
        switch state {
        case .normal: return ("normal", nil)
        case .notAvailable: return ("not-available", nil)
        case .limited(let reason):
            switch reason {
            case .excessiveMotion: return ("limited", "excessive-motion")
            case .insufficientFeatures: return ("limited", "insufficient-features")
            case .initializing: return ("limited", "initializing")
            case .relocalizing: return ("limited", "relocalizing")
            @unknown default: return ("limited", "unknown")
            }
        }
    }
}
