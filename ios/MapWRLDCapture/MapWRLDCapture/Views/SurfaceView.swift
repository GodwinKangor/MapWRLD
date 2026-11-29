import SwiftUI

/// One surface: what it is, reference photos to confirm it, its captures with their states, and the
/// latest result from the Mac (coverage preview with missing areas hatched in magenta) so gaps are
/// found before leaving the building.
struct SurfaceView: View {
    let package: BuildingPackage
    let surface: BuildingPackage.Surface
    @EnvironmentObject private var store: CaptureStore
    @EnvironmentObject private var queue: UploadQueue
    @AppStorage("serverURL") private var serverURL = ""
    @State private var status: SurfaceStatus?
    @State private var statusError: String?
    @State private var camera: CameraScreen.Mode?
    @State private var annotate: String?

    var body: some View {
        List {
            Section("Surface") {
                LabeledContent("Kind", value: surface.kind == "roof" ? "Roof" : "Wall facing \(surface.facing ?? "?")")
                LabeledContent("Size", value: String(format: "%.2f m × %.2f m", surface.widthM, surface.heightM))
                LabeledContent("Blender", value: surface.blender?.panelIds?.joined(separator: ", ") ?? "—")
                Text(surface.surfaceId).font(.caption2.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                if surface.blender?.mappingStatus != "matched" {
                    Label("Model mapping needs review", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }
            if let refs = package.references?[surface.surfaceId], !refs.isEmpty, let base = URL(string: serverURL) {
                Section {
                    ScrollView(.horizontal) {
                        HStack { ForEach(refs, id: \.self) { path in
                            AsyncImage(url: base.appendingPathComponent(path)) { $0.resizable().scaledToFit() } placeholder: { ProgressView() }
                                .frame(height: 140).clipShape(RoundedRectangle(cornerRadius: 8))
                        } }
                    }
                } header: { Text("Is this the wall in front of you?") } footer: {
                    Text("Reference photos for this wall. Confirm it on each overview by placing its four corners (or known landmarks).")
                }
            }
            Section("Capture") {
                if surface.kind == "wall" {
                    Button { camera = .arOverview } label: { Label("Overview (whole wall, then confirm corners)", systemImage: "rectangle.dashed") }
                    Button { camera = .arDetail } label: { Label("Overlapping detail (AR + LiDAR depth)", systemImage: "square.grid.3x3") }
                    Button { camera = .still } label: { Label("Still photo with lens calibration", systemImage: "camera.aperture") }
                } else {
                    Text("Roof capture is not in milestone 1: surfaces are registered, processing is walls only.").foregroundStyle(.secondary)
                }
            }
            Section("Captures") {
                let items = store.captures(for: surface.surfaceId)
                if items.isEmpty { Text("No photos yet").foregroundStyle(.secondary) }
                ForEach(items) { item in
                    HStack {
                        VStack(alignment: .leading) {
                            Text("\(item.kind.capitalized) · \(item.createdAt.formatted(date: .omitted, time: .shortened))")
                            if let error = item.lastError { Text(error).font(.caption).foregroundStyle(.orange).lineLimit(2) }
                        }
                        Spacer()
                        StateChip(state: item.state)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { if [.captured].contains(item.state) { annotate = item.id } }
                }
            }
            Section("Processing on the Mac") { statusBody }
        }
        .navigationTitle(surface.shortLabel)
        .refreshable { await poll() }
        .task {
            while !Task.isCancelled {   // light polling while visible: progressive updates, not video rate
                await poll()
                try? await Task.sleep(for: .seconds(4))
            }
        }
        .fullScreenCover(item: $camera) { mode in
            CameraScreen(mode: mode, package: package, surface: surface) { id in
                camera = nil
                if let id, mode == .arOverview || mode == .still { annotate = id } else { queue.kick() }
            }
        }
        .sheet(item: Binding(get: { annotate.map(IdentifiedString.init) }, set: { annotate = $0?.id })) { item in
            AnnotateView(captureId: item.id, surface: surface) { annotate = nil; queue.kick() }
        }
    }

    @ViewBuilder private var statusBody: some View {
        if let job = status?.job {
            LabeledContent("Job", value: job.state + (job.progress.map { " · \($0.stage)" } ?? ""))
            if let p = job.progress, job.state == "leased" { ProgressView(value: p.fraction) }
            if let e = job.error { Text(e).font(.caption).foregroundStyle(.red) }
        }
        if status?.rerunRequested == true { Text("New photos arrived; another update will follow.").font(.caption) }
        if let latest = status?.latest {
            let p = latest.coverage.percent
            Grid(alignment: .leading) {
                GridRow { Text("Photographed"); Text(pct(p["photographed"])) }
                GridRow { Text("Usable"); Text(pct(p["usable"])) }
                GridRow { Text("Reviewed"); Text(pct(p["reviewed"])) }
                GridRow { Text("Behind obstructions").foregroundStyle(.orange); Text(pct(p["obstructedOnly"])) }
                GridRow { Text("Missing").foregroundStyle(.pink); Text(pct(p["missing"])) }
            }.font(.callout)
            Text("Percent of the wall's texels. Magenta hatch = never photographed; orange = only seen through a marked obstruction.")
                .font(.caption2).foregroundStyle(.secondary)
            ForEach(["preview", "blenderPreview", "reliefPreview"], id: \.self) { key in
                if let link = latest.links[key], let url = URL(string: link) {
                    AsyncImage(url: url) { $0.resizable().scaledToFit() } placeholder: { ProgressView() }
                        .frame(maxHeight: 260)
                }
            }
        } else if statusError == nil {
            Text("No result yet").foregroundStyle(.secondary)
        }
        if let statusError { Text(statusError).font(.caption).foregroundStyle(.secondary) }
    }

    private func pct(_ value: Double?) -> String { value.map { String(format: "%.1f %%", $0) } ?? "—" }

    private func poll() async {
        guard let api = APIClient.fromSettings() else { statusError = "Not paired"; return }
        do {
            let fresh = try await api.status(buildingId: package.buildingId, surfaceId: surface.surfaceId)
            status = fresh
            statusError = nil
            queue.refresh(status: fresh)
        } catch {
            statusError = "Offline: showing the last known state"
        }
    }
}

struct IdentifiedString: Identifiable { let id: String }

struct StateChip: View {
    let state: LocalState
    var body: some View {
        Text(state.label).font(.caption.bold()).padding(.horizontal, 8).padding(.vertical, 3)
            .background(color.opacity(0.2), in: Capsule()).foregroundStyle(color)
    }
    private var color: Color {
        switch state {
        case .captured: .gray
        case .uploading: .blue
        case .uploaded: .teal
        case .processing: .purple
        case .processed: .green
        case .failed: .red
        case .reviewed: .mint
        }
    }
}
