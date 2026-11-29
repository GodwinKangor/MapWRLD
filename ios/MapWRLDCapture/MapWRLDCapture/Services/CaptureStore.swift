import CryptoKit
import Foundation

/// Local-first storage. Every capture is a folder under Application Support/Captures/<captureId>/
/// holding the original image, depth files and capture.json (same layout the Mac worker reads).
/// The queue index is a JSON file written atomically, so state survives app restarts and crashes.
/// Folders are excluded from iCloud backup; they are deleted only after the user confirms upload.
@MainActor
final class CaptureStore: ObservableObject {
    @Published private(set) var captures: [LocalCapture] = []
    @Published private(set) var packages: [String: BuildingPackage] = [:]

    let root: URL
    private var indexURL: URL { root.appendingPathComponent("queue.json") }
    private var packagesDir: URL { root.appendingPathComponent("Packages", isDirectory: true) }
    var capturesDir: URL { root.appendingPathComponent("Captures", isDirectory: true) }

    init(root: URL? = nil) {
        let base = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MapWRLDCapture", isDirectory: true)
        self.root = base
        for dir in [base, capturesDir, packagesDir] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = base
        try? mutable.setResourceValues(values)
        load()
    }

    private func load() {
        if let data = try? Data(contentsOf: indexURL),
           let list = try? JSONDecoder.field.decode([LocalCapture].self, from: data) {
            // an upload interrupted by a crash or kill resumes from the start of its step
            captures = list.map { var c = $0; if c.state == .uploading { c.state = .captured }; return c }
        }
        for file in (try? FileManager.default.contentsOfDirectory(at: packagesDir, includingPropertiesForKeys: nil)) ?? [] {
            if let data = try? Data(contentsOf: file), let pkg = try? JSONDecoder().decode(BuildingPackage.self, from: data) {
                packages[pkg.buildingId] = pkg
            }
        }
    }

    private func persist() {
        do {
            try JSONEncoder.field.encode(captures).write(to: indexURL, options: [.atomic])
        } catch {
            assertionFailure("queue index write failed: \(error)")
        }
    }

    // MARK: packages (offline building data)

    func savePackage(_ package: BuildingPackage, raw: Data) throws {
        try raw.write(to: packagesDir.appendingPathComponent("\(package.buildingId).json"), options: [.atomic])
        packages[package.buildingId] = package
    }

    // MARK: captures

    func folder(for id: String) -> URL { capturesDir.appendingPathComponent(id, isDirectory: true) }

    /// Writes files first, capture.json last, then indexes the capture: a crash mid-save leaves
    /// an unindexed folder (ignored), never an indexed capture with missing files.
    func save(document: CaptureDocument, files: [String: Data]) throws -> LocalCapture {
        let dir = folder(for: document.captureId)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, data) in files {
            try data.write(to: dir.appendingPathComponent(name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        try writeDocument(document)
        let record = LocalCapture(id: document.captureId, buildingId: document.buildingId, surfaceIds: document.surfaceIds,
                                  kind: document.kind, createdAt: Date(), state: .captured)
        captures.append(record)
        persist()
        return record
    }

    func document(for id: String) throws -> CaptureDocument {
        try JSONDecoder().decode(CaptureDocument.self, from: Data(contentsOf: folder(for: id).appendingPathComponent("capture.json")))
    }

    /// Annotation/corner edits rewrite capture.json; allowed only before upload so the server copy matches.
    func writeDocument(_ document: CaptureDocument) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(document).write(to: folder(for: document.captureId).appendingPathComponent("capture.json"), options: [.atomic])
    }

    func update(_ id: String, _ change: (inout LocalCapture) -> Void) {
        guard let index = captures.firstIndex(where: { $0.id == id }) else { return }
        change(&captures[index])
        persist()
    }

    func captures(for surfaceId: String) -> [LocalCapture] {
        captures.filter { $0.surfaceIds.contains(surfaceId) }.sorted { $0.createdAt > $1.createdAt }
    }

    func deleteLocalFiles(_ id: String) {
        try? FileManager.default.removeItem(at: folder(for: id))
        captures.removeAll { $0.id == id }
        persist()
    }

    nonisolated static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func sha256(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

extension JSONEncoder {
    static let field: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()
}

extension JSONDecoder {
    static let field: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
