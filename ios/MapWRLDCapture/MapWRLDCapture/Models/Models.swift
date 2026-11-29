import Foundation

// MARK: - Building package (GET /api/field/buildings/:id/package), schema mwrld.surfaces/v1

struct BuildingPackage: Codable, Equatable {
    struct Frame: Codable, Equatable {
        var origin: [Double]
        var uAxis: [Double]
        var vAxis: [Double]
        var normal: [Double]
    }
    struct BlenderLink: Codable, Equatable {
        var object: String?
        var panelIds: [String]?
        var mappingStatus: String?
        var facadeObject: String?
        var meshNormals: String?
    }
    struct Surface: Codable, Equatable, Identifiable {
        var surfaceId: String
        var kind: String              // "wall" | "roof"
        var buildingId: String
        var osmId: String
        var facing: String?
        var frame: Frame
        var widthM: Double
        var heightM: Double
        var footprint: [[Double]]?    // roofs only, campus x/y metres
        var blender: BlenderLink?
        var id: String { surfaceId }

        /// Plan-view segment for a wall: origin to origin + u * width (campus x east, y north).
        var planSegment: (CGPoint, CGPoint)? {
            guard kind == "wall", frame.origin.count >= 2, frame.uAxis.count >= 2 else { return nil }
            let a = CGPoint(x: frame.origin[0], y: frame.origin[1])
            return (a, CGPoint(x: a.x + frame.uAxis[0] * widthM, y: a.y + frame.uAxis[1] * widthM))
        }

        var shortLabel: String {
            kind == "roof" ? "Roof" : "\((facing ?? "wall").capitalized) wall · \(String(format: "%.1f", widthM)) m"
        }
    }
    var schema: String
    var buildingId: String
    var osmId: String
    var displayName: String
    var surfaces: [Surface]
    var references: [String: [String]]?
    var digest: String?
    var packagedAt: String?
}

// MARK: - capture.json, schema mwrld.capture/v1 (read by field-worker/mwrld_field/capture.py)
// Every pixel coordinate is in the stored image's NATIVE grid (EXIF orientation not applied).

struct CaptureDocument: Codable, Equatable {
    struct Device: Codable, Equatable { var model: String; var os: String; var app: String }
    struct Image: Codable, Equatable {
        var file: String
        var sha256: String
        var width: Int
        var height: Int
        var exifOrientation: Int
        var format: String
        var pixelGrid: String = "native-sensor"
    }
    struct Intrinsics: Codable, Equatable {
        var fx: Double; var fy: Double; var cx: Double; var cy: Double
        var referenceWidth: Double; var referenceHeight: Double
    }
    struct Distortion: Codable, Equatable {
        var center: [Double]
        var referenceWidth: Double
        var referenceHeight: Double
        var lookupTableBase64: String
        var inverseLookupTableBase64: String
    }
    struct Camera: Codable, Equatable {
        var source: String                    // "arkit" | "avfoundation-lidar"
        var intrinsics: Intrinsics?
        var distortion: Distortion?
        var exposureDurationS: Double?
        var iso: Double?
        var focalLengthMm: Double?
        var fNumber: Double?
        var lensPosition: Double?
        var exif: [String: String]?
    }
    struct Pose: Codable, Equatable {
        /// ARKit world frame of one AR session. NOT the building frame: aligning it needs
        /// `arToBuilding`, which only an explicit alignment step produces.
        var frame: String
        var cameraToWorldRowMajor: [[Double]]
        var trackingState: String
        var trackingReason: String?
        var timestampS: Double
    }
    struct Depth: Codable, Equatable {
        var file: String
        var confidenceFile: String?
        var width: Int
        var height: Int
        var encoding: String = "float32-le row-major"
        var units: String = "m"
        var source: String
        var timestampS: Double?
        var pixelGrid: String = "native-sensor (scaled copy of the image grid)"
    }
    /// Where the photo was taken (Core Location at the shutter). WGS84 degrees. Also embedded in the
    /// image's EXIF GPS tags. Position accuracy is Core Location's estimate, typically metres near buildings.
    struct Location: Codable, Equatable {
        var latitude: Double
        var longitude: Double
        var horizontalAccuracyM: Double
        var altitudeMslM: Double?
        var ellipsoidalAltitudeM: Double?
        var verticalAccuracyM: Double?
        var fixTimestamp: String
        var fixAgeS: Double
        var speedMps: Double?
        var trueHeadingDeg: Double?
        var magneticHeadingDeg: Double?
        var headingAccuracyDeg: Double?
        var headingReference: String
        var interfaceOrientation: String
        var precise: Bool
        var source: String
    }
    struct ControlPoint: Codable, Equatable {
        var label: String
        var image: [Double]       // native pixels
        var surface: [Double]     // S frame (u right, v up) metres
    }
    struct Alignment: Codable, Equatable {
        var method: String = "manual-corners"
        var provenance: String = "user"
        var createdAt: String
        var points: [ControlPoint]
    }
    struct Annotation: Codable, Equatable, Identifiable {
        var id: String
        var surfaceId: String
        var kind: String          // obstruction | window | door | trim | recess | projection | note
        var label: String
        var polygon: [[Double]]   // native pixels
    }
    struct Measurement: Codable, Equatable, Identifiable {
        var id: String
        var surfaceId: String
        var valueM: Double
        var uncertaintyM: Double
        var endpoints: [[Double]] // native pixels
        var method: String        // tape | laser | other
    }

    var schema = "mwrld.capture/v1"
    var captureId: String
    var sessionId: String         // filled at upload time (sessions are server-issued)
    var buildingId: String
    var surfaceIds: [String]
    var primarySurfaceId: String
    var kind: String              // overview | detail | focus-sweep
    var createdAt: String
    var device: Device
    var image: Image
    var camera: Camera
    var pose: Pose?
    var location: Location? = nil
    var depth: Depth?
    var alignment: [String: Alignment] = [:]
    var arToBuilding: [String: String]? = nil
    var annotations: [Annotation] = []
    var measurements: [Measurement] = []
}

// MARK: - Local queue state

enum LocalState: String, Codable {
    case captured, uploading, uploaded, processing, processed, failed, reviewed

    /// Server states map onto the same names; "registered" means bytes are still on their way.
    init(server: String) {
        self = server == "registered" ? .uploading : LocalState(rawValue: server) ?? .uploaded
    }

    var label: String {
        switch self {
        case .captured: "Saved on phone"
        case .uploading: "Uploading"
        case .uploaded: "Uploaded"
        case .processing: "Processing"
        case .processed: "Processed"
        case .failed: "Failed"
        case .reviewed: "Reviewed"
        }
    }
}

struct LocalCapture: Codable, Identifiable, Equatable {
    var id: String               // == captureId
    var buildingId: String
    var surfaceIds: [String]
    var kind: String
    var createdAt: Date
    var state: LocalState
    var attempts: Int = 0
    var lastError: String?
    var nextAttemptAt: Date?
}

// MARK: - API responses

struct SessionDTO: Codable { var id: String; var buildingId: String; var expiresAt: String }
struct SessionReply: Codable { var session: SessionDTO }
struct UploadTarget: Codable { var name: String; var url: String; var method: String; var headers: [String: String] }
struct ServerCapture: Codable { var id: String; var state: String; var duplicateOf: String?; var error: String? }
struct RegisterReply: Codable { var capture: ServerCapture; var status: String; var uploads: [UploadTarget] }
struct CompleteReply: Codable { var capture: ServerCapture; var queuedJobs: [String]; var missing: [String] }

struct SurfaceStatus: Codable {
    struct Job: Codable { var id: String; var state: String; var attempts: Int; var progress: Progress?; var error: String? }
    struct Progress: Codable { var stage: String; var fraction: Double; var message: String }
    struct Latest: Codable {
        var jobId: String
        var finishedAt: String
        var coverage: Coverage
        var links: [String: String]
    }
    struct Coverage: Codable {
        var percent: [String: Double]
        var medianAlignmentSigmaMm: Double?
    }
    var captures: [ServerCapture]
    var job: Job?
    var rerunRequested: Bool
    var latest: Latest?
}

extension ISO8601DateFormatter {
    static let field: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}
