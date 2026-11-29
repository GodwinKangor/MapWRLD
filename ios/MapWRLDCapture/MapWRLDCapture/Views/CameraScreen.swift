import ARKit
import AVFoundation
import SceneKit
import SwiftUI

/// Full-screen camera. Exactly one camera owner at a time: AR modes run an ARSession; the still mode
/// runs an AVCaptureSession. Leaving the screen stops whichever was running.
struct CameraScreen: View {
    enum Mode: String, Identifiable { case arOverview, arDetail, still; var id: String { rawValue } }

    let mode: Mode
    let package: BuildingPackage
    let surface: BuildingPackage.Surface
    let done: (String?) -> Void

    @EnvironmentObject private var store: CaptureStore
    @StateObject private var ar = ARCapture()
    @StateObject private var location = LocationService()
    @State private var still = StillCamera()
    @State private var busy = false
    @State private var error: String?
    @State private var shots = 0

    var body: some View {
        ZStack(alignment: .bottom) {
            Group {
                if mode == .still { StillPreview(session: still.session) } else { ARPreview(session: ar.session) }
            }.ignoresSafeArea()
            VStack(spacing: 10) {
                if mode != .still {
                    Text("Tracking: \(ar.tracking)\(ar.depthAvailable ? " · LiDAR depth" : "")")
                        .font(.caption).padding(6).background(.black.opacity(0.5), in: Capsule()).foregroundStyle(.white)
                }
                Text(locationLabel)
                    .font(.caption).padding(6).background(.black.opacity(0.5), in: Capsule())
                    .foregroundStyle(location.latest == nil || !location.authorized ? .orange : .white)
                Text(hint).font(.callout).multilineTextAlignment(.center).padding(8)
                    .background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 8)).foregroundStyle(.white)
                if let error { Text(error).foregroundStyle(.red).padding(6).background(.white, in: Capsule()) }
                HStack {
                    Button("Close") { done(nil) }.foregroundStyle(.white)
                    Spacer()
                    Button { Task { await shoot() } } label: {
                        Circle().fill(.white).frame(width: 72, height: 72).overlay(Circle().stroke(.black, lineWidth: 2).padding(4))
                    }.disabled(busy)
                    Spacer()
                    Text("\(shots)").foregroundStyle(.white).frame(width: 44)
                }.padding(.horizontal, 30)
            }.padding(.bottom, 30)
        }
        .task {
            location.start()
            if mode == .still {
                do { try await still.configure(); still.start() } catch { self.error = error.localizedDescription }
            } else if ARCapture.isSupported {
                ar.start()
            } else {
                error = "ARKit world tracking is not available on this device."
            }
        }
        .onDisappear { ar.pause(); still.stop(); location.stop() }
    }

    private var locationLabel: String {
        guard location.authorized else { return "Location off: photos won't record where they were taken" }
        guard let fix = location.latest else { return "Waiting for GPS…" }
        return String(format: "GPS ±%.0f m", fix.horizontalAccuracy)
    }

    private func orientationName() -> String {
        switch UIDevice.current.orientation {
        case .landscapeLeft: "landscape-left"
        case .landscapeRight: "landscape-right"
        case .portraitUpsideDown: "portrait-upside-down"
        default: "portrait"
        }
    }

    private var hint: String {
        switch mode {
        case .arOverview: "Stand back so all four corners of the wall are in frame. Hold steady."
        case .arDetail: "Overlap each photo ~60% with the last. Get close (< 5 m) for LiDAR relief."
        case .still: "Still photo with lens calibration and LiDAR depth (no AR pose)."
        }
    }

    private func orientation() -> UInt32 {
        switch UIDevice.current.orientation {
        case .landscapeLeft: 1      // home-side right: matches the sensor's native up
        case .landscapeRight: 3
        case .portraitUpsideDown: 8
        default: 6                  // portrait
        }
    }

    private func shoot() async {
        busy = true
        defer { busy = false }
        do {
            let id = UUID().uuidString
            var files: [String: Data] = [:]
            var document: CaptureDocument
            let now = ISO8601DateFormatter.field.string(from: Date())
            let device = CaptureDocument.Device(model: UIDevice.current.model + " " + Self.hardwareModel(),
                                                os: "iOS " + UIDevice.current.systemVersion, app: "MapWRLDCapture 0.1")
            let place = location.snapshot(interfaceOrientation: orientationName())   // sampled at the shutter
            if mode == .still {
                let photo = try await still.capture()
                let data = place.map { photo.fileDataRepresentation(with: GPSMetadataCustomizer(gps: LocationService.exifGPS($0))) }
                    ?? photo.fileDataRepresentation()
                guard let data else { throw CameraError.noPhotoData }
                let described = StillCamera.describe(photo)
                let (w, h, o) = Self.dimensions(data)
                files["image.jpg"] = data
                var depth: CaptureDocument.Depth?
                if let (values, dw, dh) = described.depth {
                    files["depth.f32"] = values
                    depth = .init(file: "depth.f32", confidenceFile: nil, width: dw, height: dh, source: "avfoundation-lidar-photo")
                }
                document = CaptureDocument(captureId: id, sessionId: "", buildingId: package.buildingId, surfaceIds: [surface.surfaceId],
                                           primarySurfaceId: surface.surfaceId, kind: "overview", createdAt: now, device: device,
                                           image: .init(file: "image.jpg", sha256: CaptureStore.sha256(of: data), width: w, height: h, exifOrientation: o, format: "jpeg"),
                                           camera: described.camera, pose: nil, location: place, depth: depth)
            } else {
                let shot = try await ar.capture(orientation: orientation(), location: place)
                files["image.jpg"] = shot.jpeg
                var depth: CaptureDocument.Depth?
                if let d = shot.depth {
                    files["depth.f32"] = d.values
                    if let confidence = d.confidence { files["confidence.u8"] = confidence }
                    depth = .init(file: "depth.f32", confidenceFile: d.confidence == nil ? nil : "confidence.u8", width: d.width, height: d.height,
                                  source: "arkit-scene-depth", timestampS: d.timestamp)
                }
                document = CaptureDocument(captureId: id, sessionId: "", buildingId: package.buildingId, surfaceIds: [surface.surfaceId],
                                           primarySurfaceId: surface.surfaceId, kind: mode == .arOverview ? "overview" : "detail", createdAt: now,
                                           device: device,
                                           image: .init(file: "image.jpg", sha256: CaptureStore.sha256(of: shot.jpeg), width: shot.width, height: shot.height,
                                                        exifOrientation: Int(shot.exifOrientation), format: "jpeg"),
                                           camera: shot.camera, pose: shot.pose, location: place, depth: depth)
            }
            _ = try store.save(document: document, files: files)   // saved locally before anything else
            shots += 1
            if mode != .arDetail { done(id) }                      // overviews go straight to corner confirmation
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Stored pixel size (EXIF orientation NOT applied) and orientation tag of an encoded image.
    static func dimensions(_ data: Data) -> (Int, Int, Int) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return (0, 0, 1) }
        return ((props[kCGImagePropertyPixelWidth] as? Int) ?? 0, (props[kCGImagePropertyPixelHeight] as? Int) ?? 0,
                (props[kCGImagePropertyOrientation] as? Int) ?? 1)
    }

    static func hardwareModel() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}

struct ARPreview: UIViewRepresentable {
    let session: ARSession
    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView()
        view.session = session
        view.automaticallyUpdatesLighting = false
        return view
    }
    func updateUIView(_ view: ARSCNView, context: Context) {}
}

struct StillPreview: UIViewRepresentable {
    let session: AVCaptureSession
    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.layer.session = session
        view.layer.videoGravity = .resizeAspect
        return view
    }
    func updateUIView(_ view: PreviewView, context: Context) {}

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        override var layer: AVCaptureVideoPreviewLayer { super.layer as! AVCaptureVideoPreviewLayer }
    }
}
