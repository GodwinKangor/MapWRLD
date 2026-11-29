import Foundation
import Network
import UIKit

/// Drains saved captures to the server whenever the network allows. Every step is idempotent on the
/// server (the capture UUID is the key), so a step interrupted by a crash, kill, or lost signal is
/// simply repeated. Backs off exponentially per capture; resumes on launch and on reconnect.
///
/// Limitation: uploads run while the app is active, plus the extra time iOS grants via
/// beginBackgroundTask. They do not continue after iOS suspends the app (no background URLSession yet);
/// they resume on next launch.
@MainActor
final class UploadQueue: ObservableObject {
    @Published private(set) var online = true
    @Published private(set) var running = false
    @Published var lastMessage: String?

    private let store: CaptureStore
    private let monitor = NWPathMonitor()
    private var sessions: [String: SessionDTO] = [:]  // per building, cached for this launch

    init(store: CaptureStore) {
        self.store = store
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                self?.online = path.status == .satisfied
                if path.status == .satisfied { self?.kick() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "mapwrld.network"))
    }

    func kick() {
        guard !running else { return }
        Task { await drain() }
    }

    private func drain() async {
        guard let api = APIClient.fromSettings() else { lastMessage = APIError.notPaired.localizedDescription; return }
        running = true
        let background = UIApplication.shared.beginBackgroundTask(withName: "mapwrld-upload")
        defer {
            running = false
            UIApplication.shared.endBackgroundTask(background)
        }
        while online {
            let now = Date()
            guard let next = store.captures.first(where: { [.captured, .uploading].contains($0.state) && ($0.nextAttemptAt ?? .distantPast) <= now }) else { break }
            do {
                try await upload(next, api: api)
                lastMessage = nil
            } catch let error as APIError {
                store.update(next.id) { c in
                    c.attempts += 1
                    c.lastError = error.localizedDescription
                    if error.isTransient {
                        c.state = .captured
                        c.nextAttemptAt = Date().addingTimeInterval(min(600, pow(2, Double(c.attempts)) * 5))
                    } else {
                        c.state = .failed   // rejected by the server: needs a person, not a retry loop
                    }
                }
                lastMessage = error.localizedDescription
                if case .offline = error { break }
            } catch {
                store.update(next.id) { $0.state = .failed; $0.lastError = error.localizedDescription }
            }
        }
    }

    private func session(for buildingId: String, api: APIClient, renew: Bool = false) async throws -> SessionDTO {
        if renew, let old = sessions[buildingId] {
            let fresh = try await api.renewSession(old.id)
            sessions[buildingId] = fresh
            return fresh
        }
        if let cached = sessions[buildingId], !renew { return cached }
        // one session per building per day per phone; the server returns the same one on retry
        let day = ISO8601DateFormatter().string(from: Date()).prefix(10)
        let client = "\(UIDevice.current.identifierForVendor?.uuidString ?? "device")-\(buildingId)-\(day)"
        let created = try await api.openSession(buildingId: buildingId, clientSessionId: client)
        sessions[buildingId] = created
        return created
    }

    private func upload(_ capture: LocalCapture, api: APIClient) async throws {
        store.update(capture.id) { $0.state = .uploading }
        var document = try store.document(for: capture.id)
        var session = try await session(for: capture.buildingId, api: api)
        document.sessionId = session.id
        try store.writeDocument(document)  // the server and the worker must see the same capture.json

        let folder = store.folder(for: capture.id)
        var names = [document.image.file, "capture.json"]
        if let depth = document.depth {
            names.append(depth.file)
            if let confidence = depth.confidenceFile { names.append(confidence) }
        }
        let files = try names.map { name -> RegisterPayload.File in
            let url = folder.appendingPathComponent(name)
            let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
            return .init(name: name, sha256: try CaptureStore.sha256(of: url), bytes: size, contentType: Self.contentType(name))
        }
        var payload = RegisterPayload(captureId: document.captureId, sessionId: session.id, surfaceIds: document.surfaceIds,
                                      imageSha256: document.image.sha256, files: files, metadata: document)
        let reply: RegisterReply
        do {
            reply = try await api.register(payload)
        } catch APIError.sessionExpired {
            session = try await self.session(for: capture.buildingId, api: api, renew: true)
            payload.sessionId = session.id
            reply = try await api.register(payload)
        }
        for target in reply.uploads {
            try await api.put(file: folder.appendingPathComponent(target.name), to: target)
        }
        let done = try await api.complete(captureId: capture.id)
        if !done.missing.isEmpty { throw APIError.offline("server is missing \(done.missing.joined(separator: ", ")); will retry") }
        store.update(capture.id) {
            $0.state = LocalState(server: done.capture.state)
            $0.lastError = done.capture.duplicateOf.map { "Identical to capture \($0.prefix(8)); kept, not reprocessed" }
            $0.nextAttemptAt = nil
        }
    }

    /// Pull server-side states (processing / processed / failed / reviewed) into the local list.
    func refresh(status: SurfaceStatus) {
        for remote in status.captures {
            store.update(remote.id) { c in
                guard ![.captured, .uploading].contains(c.state) else { return }
                c.state = LocalState(server: remote.state)
                if let error = remote.error { c.lastError = error }
            }
        }
    }

    static func contentType(_ name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg": "image/jpeg"
        case "heic": "image/heic"
        case "json": "application/json"
        default: "application/octet-stream"
        }
    }
}
