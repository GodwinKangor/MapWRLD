// Provenance: adapted from FocusDepth ios/FocusDepth/Camera/CameraSession.swift
// (github.com/GodwinKangor/FocusDepth-w--NeuralNet, commit 57c490f): the LiDAR device selection,
// photo-delegate continuation pattern, CameraError, and the calibration export (intrinsics with
// reference dimensions, lens distortion centre and lookup tables). Changes: photos (not video
// frames) with depth delivery, no focus sweep, output mapped to mwrld.capture/v1.
// FocusDepth's close-range focus calibration and monocular-depth results are NOT reused or relied on.

import AVFoundation
import ImageIO

enum CameraError: LocalizedError {
    case noCamera, cannotAddInput, cannotAddOutput, noPhotoData, permissionDenied

    var errorDescription: String? {
        switch self {
        case .noCamera: "No back LiDAR or wide camera available."
        case .cannotAddInput: "Could not add the camera input."
        case .cannotAddOutput: "Could not add the photo output."
        case .noPhotoData: "The captured photo had no data."
        case .permissionDenied: "Camera access was denied. Enable it in Settings."
        }
    }
}

/// AVFoundation still camera. With the LiDAR depth camera, each photo carries depth and Apple's
/// camera calibration (intrinsics + lens-distortion lookup tables), which the Mac pipeline uses to
/// undo lens distortion. No pose: alignment is by manual corners or feature matching.
final class StillCamera: NSObject, @unchecked Sendable {
    let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "mapwrld.stillcamera")
    private var pending: [Int64: CheckedContinuation<AVCapturePhoto, Error>] = [:]
    private(set) var hasDepth = false

    static func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .video)
        default: false
        }
    }

    func configure() async throws {
        guard await Self.requestPermission() else { throw CameraError.permissionDenied }
        try await onQueue {
            guard self.session.inputs.isEmpty else { return }
            let device = AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
            guard let device else { throw CameraError.noCamera }
            self.session.beginConfiguration()
            defer { self.session.commitConfiguration() }
            self.session.sessionPreset = .photo
            let input = try AVCaptureDeviceInput(device: device)
            guard self.session.canAddInput(input) else { throw CameraError.cannotAddInput }
            self.session.addInput(input)
            guard self.session.canAddOutput(self.output) else { throw CameraError.cannotAddOutput }
            self.session.addOutput(self.output)
            self.output.maxPhotoQualityPrioritization = .quality
            if self.output.isDepthDataDeliverySupported {
                self.output.isDepthDataDeliveryEnabled = true
                self.hasDepth = true
            }
        }
    }

    func start() { queue.async { if !self.session.isRunning { self.session.startRunning() } } }
    func stop() { queue.async { if self.session.isRunning { self.session.stopRunning() } } }

    func capture() async throws -> AVCapturePhoto {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
                settings.flashMode = .off
                settings.photoQualityPrioritization = .quality
                settings.isDepthDataDeliveryEnabled = self.hasDepth
                settings.embedsDepthDataInPhoto = false
                self.pending[settings.uniqueID] = continuation
                self.output.capturePhoto(with: settings, delegate: self)
            }
        }
    }

    /// The photo's file data keeps native sensor pixels plus an EXIF orientation tag, which is
    /// exactly the capture convention. Calibration export follows FocusDepth's pair metadata.
    static func describe(_ photo: AVCapturePhoto) -> (camera: CaptureDocument.Camera, depth: (Data, Int, Int)?) {
        let exif = photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        var intrinsics: CaptureDocument.Intrinsics?
        var distortion: CaptureDocument.Distortion?
        var depthOut: (Data, Int, Int)?
        if let depth = photo.depthData?.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32) {
            if let calibration = depth.cameraCalibrationData {
                let m = calibration.intrinsicMatrix
                let ref = calibration.intrinsicMatrixReferenceDimensions
                intrinsics = .init(fx: Double(m[0][0]), fy: Double(m[1][1]), cx: Double(m[2][0]), cy: Double(m[2][1]),
                                   referenceWidth: Double(ref.width), referenceHeight: Double(ref.height))
                if let forward = calibration.lensDistortionLookupTable, let inverse = calibration.inverseLensDistortionLookupTable {
                    distortion = .init(center: [Double(calibration.lensDistortionCenter.x), Double(calibration.lensDistortionCenter.y)],
                                       referenceWidth: Double(ref.width), referenceHeight: Double(ref.height),
                                       lookupTableBase64: forward.base64EncodedString(), inverseLookupTableBase64: inverse.base64EncodedString())
                }
            }
            let map = depth.depthDataMap
            depthOut = (ARCapture.bytes(map, bytesPerPixel: 4), CVPixelBufferGetWidth(map), CVPixelBufferGetHeight(map))
        }
        let camera = CaptureDocument.Camera(
            source: "avfoundation-lidar", intrinsics: intrinsics, distortion: distortion,
            exposureDurationS: (exif[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue,
            iso: ((exif[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first)?.doubleValue,
            focalLengthMm: (exif[kCGImagePropertyExifFocalLength as String] as? NSNumber)?.doubleValue,
            fNumber: (exif[kCGImagePropertyExifFNumber as String] as? NSNumber)?.doubleValue,
            lensPosition: nil,
            exif: exif.reduce(into: [String: String]()) { $0[$1.key] = String(describing: $1.value).prefix(200).description })
        return (camera, depthOut)
    }

    private func onQueue<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }
}

/// Adds GPS tags to the photo's own metadata when its file data is produced (no re-encoding).
final class GPSMetadataCustomizer: NSObject, AVCapturePhotoFileDataRepresentationCustomizer {
    let gps: [String: Any]
    init(gps: [String: Any]) { self.gps = gps }
    func replacementMetadata(for photo: AVCapturePhoto) -> [String: Any]? {
        var metadata = photo.metadata
        metadata[kCGImagePropertyGPSDictionary as String] = gps
        return metadata
    }
}

extension StillCamera: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        queue.async {
            guard let continuation = self.pending.removeValue(forKey: photo.resolvedSettings.uniqueID) else { return }
            if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: photo) }
        }
    }
}
