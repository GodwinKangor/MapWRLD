import XCTest
@testable import MapWRLDCapture

/// Local-first persistence: captures must survive an app restart (a new store over the same folder),
/// and an upload interrupted mid-flight must be retried rather than lost or shown as uploaded.
@MainActor
final class CaptureStoreTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func document(_ id: String) -> CaptureDocument {
        CaptureDocument(captureId: id, sessionId: "", buildingId: "b", surfaceIds: ["s"], primarySurfaceId: "s", kind: "overview",
                        createdAt: "2026-11-26T12:00:00Z", device: .init(model: "t", os: "t", app: "t"),
                        image: .init(file: "image.jpg", sha256: CaptureStore.sha256(of: Data("img".utf8)), width: 2, height: 1, exifOrientation: 1, format: "jpeg"),
                        camera: .init(source: "test"), pose: nil, depth: nil)
    }

    func testCapturesSurviveRestartAndInterruptedUploadsResume() throws {
        let first = CaptureStore(root: root)
        _ = try first.save(document: document("A"), files: ["image.jpg": Data("img".utf8)])
        _ = try first.save(document: document("B"), files: ["image.jpg": Data("img".utf8)])
        first.update("A") { $0.state = .uploading }   // app killed while uploading A
        first.update("B") { $0.state = .processed }

        let relaunched = CaptureStore(root: root)
        XCTAssertEqual(relaunched.captures.count, 2)
        XCTAssertEqual(relaunched.captures.first { $0.id == "A" }?.state, .captured)
        XCTAssertEqual(relaunched.captures.first { $0.id == "B" }?.state, .processed)
        XCTAssertEqual(try relaunched.document(for: "A").captureId, "A")
        let image = relaunched.folder(for: "A").appendingPathComponent("image.jpg")
        XCTAssertEqual(try CaptureStore.sha256(of: image), CaptureStore.sha256(of: Data("img".utf8)))
    }
}
