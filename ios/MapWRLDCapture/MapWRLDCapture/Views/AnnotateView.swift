import SwiftUI

/// Confirm the wall on a photo and annotate it before upload.
/// - Control points: four handles, default the wall's corners (seen from outside). Any point can be
///   switched to a landmark by editing its surface position (metres from the wall's bottom-left).
/// - Obstruction / window / door / trim: drag a rectangle.
/// - Measure: tap two points, then enter the tape/laser value and its uncertainty.
/// Everything is converted to native pixel coordinates (PixelGrid) before saving.
struct AnnotateView: View {
    let captureId: String
    let surface: BuildingPackage.Surface
    let finished: () -> Void

    enum Tool: String, CaseIterable, Identifiable { case corners, obstruction, window, door, trim, measure; var id: String { rawValue } }

    @EnvironmentObject private var store: CaptureStore
    @State private var document: CaptureDocument?
    @State private var image: UIImage?
    @State private var grid: PixelGrid?
    @State private var tool: Tool = .corners
    @State private var points: [CaptureDocument.ControlPoint] = []   // image = native px
    @State private var dragStart: CGPoint?
    @State private var dragNow: CGPoint?
    @State private var measureEnds: [CGPoint] = []                     // native px
    @State private var measureValue = ""
    @State private var measureSigma = "0.01"
    @State private var error: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 8) {
                Picker("Tool", selection: $tool) { ForEach(Tool.allCases) { Text($0.rawValue.capitalized).tag($0) } }
                    .pickerStyle(.segmented).padding(.horizontal)
                if let image, let grid {
                    GeometryReader { geo in
                        let fit = Fit(display: grid.displaySize, in: geo.size)
                        ZStack(alignment: .topLeading) {
                            Image(uiImage: image).resizable().scaledToFit().frame(width: geo.size.width, height: geo.size.height)
                            overlay(fit: fit, grid: grid)
                        }
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0)
                            .onChanged { value in dragChanged(value, fit: fit, grid: grid) }
                            .onEnded { value in dragEnded(value, fit: fit, grid: grid) })
                    }
                } else {
                    ProgressView()
                }
                controls
            }
            .navigationTitle("Confirm & annotate")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Later") { finished() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(points.count != 4) }
            }
            .task { load() }
        }
    }

    // MARK: drawing

    @ViewBuilder private func overlay(fit: Fit, grid: PixelGrid) -> some View {
        let toView = { (native: [Double]) in fit.view(grid.display(fromNative: CGPoint(x: native[0], y: native[1]))) }
        Path { path in
            let corners = points.map { toView($0.image) }
            if corners.count == 4 { path.addLines(corners); path.closeSubpath() }
        }.stroke(.yellow, lineWidth: 2)
        ForEach(Array(points.enumerated()), id: \.offset) { _, point in
            let p = toView(point.image)
            Circle().stroke(.yellow, lineWidth: 3).frame(width: 34, height: 34).position(p)
            Text(point.label).font(.caption2.bold()).padding(2).background(.black.opacity(0.6)).foregroundStyle(.yellow)
                .position(x: p.x, y: p.y - 26)
        }
        ForEach(document?.annotations ?? []) { a in
            Path { path in path.addLines(a.polygon.map(toView)); path.closeSubpath() }
                .stroke(color(a.kind), style: StrokeStyle(lineWidth: 2, dash: a.kind == "obstruction" ? [6, 4] : []))
        }
        ForEach(Array(measureEnds.enumerated()), id: \.offset) { _, end in
            Circle().fill(.cyan).frame(width: 10, height: 10).position(fit.view(grid.display(fromNative: end)))
        }
        if let s = dragStart, let n = dragNow, tool != .corners, tool != .measure {
            Path { $0.addRect(CGRect(x: min(s.x, n.x), y: min(s.y, n.y), width: abs(n.x - s.x), height: abs(n.y - s.y))) }
                .stroke(color(tool.rawValue), lineWidth: 2)
        }
    }

    @ViewBuilder private var controls: some View {
        switch tool {
        case .corners:
            VStack(alignment: .leading, spacing: 4) {
                Text("Drag each handle onto the wall's corner (as seen from outside). For a landmark instead, set its position on the wall:")
                    .font(.caption)
                ForEach(points.indices, id: \.self) { i in
                    HStack {
                        Text(points[i].label).font(.caption.bold()).frame(width: 90, alignment: .leading)
                        TextField("u m", value: $points[i].surface[0], format: .number).keyboardType(.decimalPad)
                        TextField("v m", value: $points[i].surface[1], format: .number).keyboardType(.decimalPad)
                    }.font(.caption).textFieldStyle(.roundedBorder)
                }
            }.padding(.horizontal)
        case .measure:
            HStack {
                Text(measureEnds.count == 2 ? "2 points set" : "Tap \(2 - measureEnds.count) point(s)").font(.caption)
                TextField("metres", text: $measureValue).keyboardType(.decimalPad)
                TextField("± m", text: $measureSigma).keyboardType(.decimalPad).frame(width: 70)
                Button("Add") { addMeasurement() }.disabled(measureEnds.count != 2 || Double(measureValue) == nil)
            }.textFieldStyle(.roundedBorder).padding(.horizontal)
        default:
            HStack {
                Text("Drag a rectangle around each \(tool.rawValue).").font(.caption)
                Spacer()
                Button("Undo last") { if !(document?.annotations.isEmpty ?? true) { document?.annotations.removeLast() } }
            }.padding(.horizontal)
        }
        if let error { Text(error).font(.caption).foregroundStyle(.red) }
    }

    private func color(_ kind: String) -> Color {
        switch kind { case "obstruction": .orange; case "window": .cyan; case "door": .green; default: .pink }
    }

    // MARK: gestures

    private func dragChanged(_ value: DragGesture.Value, fit: Fit, grid: PixelGrid) {
        switch tool {
        case .corners:
            let native = grid.native(fromDisplay: fit.display(value.location))
            // move the nearest handle (within 60 pt of the finger's start)
            let start = grid.native(fromDisplay: fit.display(value.startLocation))
            if let i = points.indices.min(by: { dist(points[$0].image, start) < dist(points[$1].image, start) }),
               dist(points[i].image, start) * fit.scale < 60 {
                points[i].image = [Double(native.x), Double(native.y)]
            }
        case .measure:
            break
        default:
            dragStart = value.startLocation
            dragNow = value.location
        }
    }

    private func dragEnded(_ value: DragGesture.Value, fit: Fit, grid: PixelGrid) {
        defer { dragStart = nil; dragNow = nil }
        switch tool {
        case .corners:
            break
        case .measure:
            if measureEnds.count == 2 { measureEnds = [] }
            measureEnds.append(grid.native(fromDisplay: fit.display(value.location)))
        default:
            let a = value.startLocation, b = value.location
            guard abs(b.x - a.x) > 8, abs(b.y - a.y) > 8 else { return }
            let rect = [CGPoint(x: a.x, y: a.y), CGPoint(x: b.x, y: a.y), CGPoint(x: b.x, y: b.y), CGPoint(x: a.x, y: b.y)]
            let polygon = rect.map { grid.native(fromDisplay: fit.display($0)) }.map { [Double($0.x), Double($0.y)] }
            document?.annotations.append(.init(id: UUID().uuidString, surfaceId: surface.surfaceId, kind: tool.rawValue, label: "", polygon: polygon))
        }
    }

    private func dist(_ a: [Double], _ b: CGPoint) -> Double { hypot(a[0] - Double(b.x), a[1] - Double(b.y)) }

    private func addMeasurement() {
        guard let value = Double(measureValue), let sigma = Double(measureSigma), measureEnds.count == 2 else { return }
        document?.measurements.append(.init(id: UUID().uuidString, surfaceId: surface.surfaceId, valueM: value, uncertaintyM: sigma,
                                            endpoints: measureEnds.map { [Double($0.x), Double($0.y)] }, method: "tape"))
        measureEnds = []
        measureValue = ""
    }

    // MARK: load / save

    private func load() {
        do {
            let doc = try store.document(for: captureId)
            document = doc
            let url = store.folder(for: captureId).appendingPathComponent(doc.image.file)
            image = UIImage(contentsOfFile: url.path)   // UIImage applies the EXIF orientation for display
            let g = PixelGrid(width: Double(doc.image.width), height: Double(doc.image.height), orientation: UInt32(doc.image.exifOrientation))
            grid = g
            if let existing = doc.alignment[surface.surfaceId]?.points, existing.count == 4 {
                points = existing
            } else {
                // default handles: an inset rectangle in DISPLAY space, mapped to native pixels
                let d = g.displaySize
                let corners: [(String, CGPoint, [Double])] = [
                    ("top-left", CGPoint(x: d.width * 0.2, y: d.height * 0.2), [0, surface.heightM]),
                    ("top-right", CGPoint(x: d.width * 0.8, y: d.height * 0.2), [surface.widthM, surface.heightM]),
                    ("bottom-right", CGPoint(x: d.width * 0.8, y: d.height * 0.8), [surface.widthM, 0]),
                    ("bottom-left", CGPoint(x: d.width * 0.2, y: d.height * 0.8), [0, 0]),
                ]
                points = corners.map { label, display, uv in
                    let n = g.native(fromDisplay: display)
                    return .init(label: label, image: [Double(n.x), Double(n.y)], surface: uv)
                }
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func save() {
        guard var doc = document else { return }
        let inside = points.allSatisfy { $0.image[0] >= 0 && $0.image[1] >= 0 && $0.image[0] < Double(doc.image.width) && $0.image[1] < Double(doc.image.height) }
        guard inside else { error = "All four points must be on the photo."; return }
        doc.alignment[surface.surfaceId] = .init(createdAt: ISO8601DateFormatter.field.string(from: Date()), points: points)
        do {
            try store.writeDocument(doc)
            finished()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Aspect-fit mapping between the view and the displayed image's pixels.
struct Fit {
    let scale: CGFloat
    let offset: CGPoint
    init(display: CGSize, in container: CGSize) {
        scale = min(container.width / display.width, container.height / display.height)
        offset = CGPoint(x: (container.width - display.width * scale) / 2, y: (container.height - display.height * scale) / 2)
    }
    func display(_ view: CGPoint) -> CGPoint { CGPoint(x: (view.x - offset.x) / scale, y: (view.y - offset.y) / scale) }
    func view(_ display: CGPoint) -> CGPoint { CGPoint(x: display.x * scale + offset.x, y: display.y * scale + offset.y) }
}
