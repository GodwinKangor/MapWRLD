import XCTest
@testable import MapWRLDCapture

/// The phone's capture.json must be readable by field-worker/mwrld_field/capture.py, and the phone must
/// read the server's package. These fixtures use the exact key names the Python and TypeScript sides use.
final class SchemaTests: XCTestCase {
    func testCaptureDocumentKeysMatchWorkerSchema() throws {
        let doc = CaptureDocument(
            captureId: "C1", sessionId: "S1", buildingId: "mcnutt-hall-261793901", surfaceIds: ["osm:way/1/wall/1-2"],
            primarySurfaceId: "osm:way/1/wall/1-2", kind: "overview", createdAt: "2026-11-26T12:00:00Z",
            device: .init(model: "iPhone", os: "iOS 26", app: "test"),
            image: .init(file: "image.jpg", sha256: String(repeating: "a", count: 64), width: 4032, height: 3024, exifOrientation: 6, format: "jpeg"),
            camera: .init(source: "arkit", intrinsics: .init(fx: 1, fy: 1, cx: 1, cy: 1, referenceWidth: 4032, referenceHeight: 3024)),
            pose: nil, depth: .init(file: "depth.f32", confidenceFile: "confidence.u8", width: 256, height: 192, source: "arkit-scene-depth"),
            alignment: ["osm:way/1/wall/1-2": .init(createdAt: "x", points: [.init(label: "top-left", image: [1, 2], surface: [0, 14.98])])])
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(doc)) as! [String: Any]
        XCTAssertEqual(json["schema"] as? String, "mwrld.capture/v1")
        for key in ["captureId", "sessionId", "buildingId", "surfaceIds", "kind", "image", "createdAt", "alignment", "annotations", "measurements", "depth"] {
            XCTAssertNotNil(json[key], key)
        }
        let image = json["image"] as! [String: Any]
        XCTAssertEqual(image["exifOrientation"] as? Int, 6)
        XCTAssertEqual(image["pixelGrid"] as? String, "native-sensor")
        let depth = json["depth"] as! [String: Any]
        XCTAssertEqual(depth["confidenceFile"] as? String, "confidence.u8")
        let alignment = (json["alignment"] as! [String: Any])["osm:way/1/wall/1-2"] as! [String: Any]
        let point = (alignment["points"] as! [[String: Any]])[0]
        XCTAssertEqual(point["surface"] as? [Double], [0, 14.98])
    }

    func testDecodesServerPackage() throws {
        let json = """
        {"schema":"mwrld.surfaces/v1","buildingId":"b","osmId":"way/1","displayName":"McNutt Hall","digest":"x",
         "surfaces":[{"surfaceId":"osm:way/1/wall/1-2","kind":"wall","buildingId":"b","osmId":"way/1","facing":"west",
           "frame":{"origin":[0,0,0],"uAxis":[0,-1,0],"vAxis":[0,0,1],"normal":[-1,0,0]},"widthM":19.26,"heightM":14.98,
           "corners":{},"blender":{"object":"o","panelIds":["west-01"],"mappingStatus":"matched","meshNormals":"inward"}},
          {"surfaceId":"osm:way/1/roof/main","kind":"roof","buildingId":"b","osmId":"way/1","frame":{"origin":[0,0,15],"uAxis":[1,0,0],"vAxis":[0,1,0],"normal":[0,0,1]},
           "widthM":30,"heightM":30,"footprint":[[0,0],[1,0],[1,1]]}],
         "references":{"osm:way/1/wall/1-2":["/models/x/wall-01.jpg"]}}
        """
        let pkg = try JSONDecoder().decode(BuildingPackage.self, from: Data(json.utf8))
        XCTAssertEqual(pkg.surfaces.count, 2)
        let wall = pkg.surfaces[0]
        let (a, b) = try XCTUnwrap(wall.planSegment)
        XCTAssertEqual(a, .zero)
        XCTAssertEqual(b.y, -19.26, accuracy: 1e-9)   // u axis points south on this west-facing wall
        XCTAssertNil(pkg.surfaces[1].planSegment)
    }

    func testServerStatesMapToLocal() {
        XCTAssertEqual(LocalState(server: "registered"), .uploading)
        XCTAssertEqual(LocalState(server: "processing"), .processing)
        XCTAssertEqual(LocalState(server: "reviewed"), .reviewed)
    }
}
