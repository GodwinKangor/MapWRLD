import SwiftUI

/// Plan of the building's footprint with every surface selectable: walls as thick edges (outward
/// normal shown), the roof as the filled footprint. Selection uses persistent surface IDs.
struct BuildingView: View {
    let package: BuildingPackage
    @EnvironmentObject private var store: CaptureStore
    @State private var selected: String?

    var body: some View {
        List {
            Section {
                PlanView(package: package, selected: $selected)
                    .frame(height: 320)
                    .listRowInsets(EdgeInsets())
            } footer: { Text("Tap a wall edge or the roof. North is up; the arrow on a wall points outward.") }
            Section("Surfaces") {
                ForEach(package.surfaces) { surface in
                    NavigationLink {
                        SurfaceView(package: package, surface: surface)
                    } label: {
                        HStack {
                            Circle().fill(surface.surfaceId == selected ? Color.yellow : Color.secondary.opacity(0.3)).frame(width: 10)
                            VStack(alignment: .leading) {
                                Text(surface.shortLabel)
                                Text(surface.blender?.panelIds?.joined(separator: ", ") ?? surface.surfaceId)
                                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            let count = store.captures(for: surface.surfaceId).count
                            if count > 0 { Text("\(count)").font(.caption).padding(4).background(.thinMaterial, in: Capsule()) }
                        }
                    }
                }
            }
        }
        .navigationTitle(package.displayName)
    }
}

struct PlanView: View {
    let package: BuildingPackage
    @Binding var selected: String?

    private var walls: [(BuildingPackage.Surface, CGPoint, CGPoint)] {
        package.surfaces.compactMap { s in s.planSegment.map { (s, $0.0, $0.1) } }
    }

    private func transform(in size: CGSize) -> (CGPoint) -> CGPoint {
        let points = walls.flatMap { [$0.1, $0.2] }
        guard let minX = points.map(\.x).min(), let maxX = points.map(\.x).max(),
              let minY = points.map(\.y).min(), let maxY = points.map(\.y).max() else { return { $0 } }
        let scale = min((size.width - 60) / max(maxX - minX, 1), (size.height - 60) / max(maxY - minY, 1))
        let ox = (size.width - (maxX - minX) * scale) / 2, oy = (size.height - (maxY - minY) * scale) / 2
        // campus y is north; screen y grows downward
        return { p in CGPoint(x: ox + (p.x - minX) * scale, y: size.height - oy - (p.y - minY) * scale) }
    }

    var body: some View {
        GeometryReader { geo in
            let map = transform(in: geo.size)
            let roof = package.surfaces.first { $0.kind == "roof" }
            Canvas { context, _ in
                if let ring = roof?.footprint, ring.count > 2 {
                    var path = Path()
                    path.addLines(ring.map { map(CGPoint(x: $0[0], y: $0[1])) })
                    path.closeSubpath()
                    context.fill(path, with: .color(roof?.surfaceId == selected ? .yellow.opacity(0.35) : .gray.opacity(0.15)))
                }
                for (surface, a, b) in walls {
                    let (pa, pb) = (map(a), map(b))
                    var edge = Path()
                    edge.move(to: pa)
                    edge.addLine(to: pb)
                    let isSelected = surface.surfaceId == selected
                    context.stroke(edge, with: .color(isSelected ? .yellow : .primary.opacity(0.7)), lineWidth: isSelected ? 7 : 3)
                    // outward normal arrow from the wall's midpoint
                    let mid = CGPoint(x: (pa.x + pb.x) / 2, y: (pa.y + pb.y) / 2)
                    let n = surface.frame.normal
                    var arrow = Path()
                    arrow.move(to: mid)
                    arrow.addLine(to: CGPoint(x: mid.x + n[0] * 16, y: mid.y - n[1] * 16))
                    context.stroke(arrow, with: .color(isSelected ? .yellow : .secondary), lineWidth: 1.5)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { location in
                // nearest wall within 24 pt, else the roof if inside the footprint bounds
                let hit = walls.map { ($0.0.surfaceId, distance(location, map($0.1), map($0.2))) }.min { $0.1 < $1.1 }
                if let hit, hit.1 < 24 { selected = hit.0 } else if let roof { selected = roof.surfaceId }
            }
            .overlay(alignment: .topTrailing) { Text("N ↑").font(.caption.bold()).padding(8) }
        }
    }

    private func distance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / max(dx * dx + dy * dy, 1e-6)))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }
}
