import SwiftUI

enum PlanHeightSelection: Equatable {
    case wall(String)
    case floor(Int, CGPoint)
    case inferredFloor
    case inferredCeiling

    init?(nodeName: String, point: CGPoint) {
        if nodeName.hasPrefix("wall/") { self = .wall(String(nodeName.dropFirst(5))) }
        else if nodeName.hasPrefix("floor/"), let index = Int(nodeName.dropFirst(6)), RoomGeometry.isFinite(point) {
            self = .floor(index, point)
        } else if nodeName == "inferred-ceiling" { self = .inferredCeiling }
        else if nodeName == "inferred-floor" { self = .inferredFloor }
        else { return nil }
    }
}

struct PlanHeightContext {
    let visiblePlan: FloorPlan
    let measuredPlan: FloorPlan?
    let raw: URL?
    let uncertainWalls: Set<String>

    static func length(_ meters: Double) -> String {
        let metric = FloorPlan.metric(CGFloat(meters))
        guard meters.isFinite, (0..<100_000).contains(meters) else { return metric }
        let inches = Int((meters / 0.0254).rounded())
        return "\(metric) (\(inches / 12) ft \(inches % 12) in)"
    }
}

struct PlanHeightInspector: View {
    let context: PlanHeightContext
    @Binding var selection: PlanHeightSelection?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            let walls = zip(context.visiblePlan.features, context.visiblePlan.referenceIDs).compactMap { feature, id in
                feature.kind == .wall ? id : nil
            }
            if !walls.isEmpty {
                Menu {
                    ForEach(walls, id: \.self) { id in
                        Button("Wall \(id)") { selection = .wall(id) }
                    }
                } label: {
                    Label("Choose a wall", systemImage: "ruler").font(.subheadline)
                }.tint(.cyan)
            }
            switch selection {
            case .wall(let id):
                if let index = context.visiblePlan.referenceIDs.firstIndex(of: id) {
                    let feature = context.visiblePlan.features[index]
                    if let bottom = feature.bottomY, let top = feature.topY,
                       bottom.isFinite, top.isFinite, top > bottom, (top - bottom).isFinite {
                        // Polygon bounds describe the whole wall. A sloped wall can be shorter at the tap.
                        let title = feature.wallTopIsLevel == true ? "Recorded wall height" : "Recorded vertical span"
                        Text("\(id) · \(title) \(PlanHeightContext.length(top - bottom))").bold()
                    } else {
                        Text("\(id) · Wall height unavailable")
                    }
                    if context.uncertainWalls.contains(id) {
                        Label("Wall flagged for rescan. Verify before using this dimension.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.yellow)
                    }
                }
            case let .floor(index, point):
                if context.visiblePlan.floorPolygons.indices.contains(index),
                   let measuredPlan = context.measuredPlan, let raw = context.raw {
                    FloorClearanceReadout(point: point, floor: context.visiblePlan.floorPolygons[index], plan: measuredPlan, raw: raw)
                        .id(FloorQueryID(index: index, point: point))
                } else {
                    Text("Clearance unavailable in this plan version. Use the measured plan and its depth recording.")
                }
            case .inferredFloor:
                Text("Inferred floor outline. Clearance needs a recorded floor surface.")
            case .inferredCeiling:
                let geometry = context.visiblePlan.roomGeometry
                if let top = geometry.ceilingY, let base = geometry.floorY, top > base {
                    Text("Estimated ceiling height \(PlanHeightContext.length(top - base)) from boundary wall tops.")
                }
            case nil:
                Text("Tap a wall for its height, or tap the floor to measure the surface overhead.")
            }
        }
        .font(.footnote)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private struct FloorQueryID: Hashable {
        let index: Int
        let point: CGPoint
    }
}

private struct FloorClearanceReadout: View {
    let point: CGPoint
    let floor: FloorPlan.FloorPolygon
    let plan: FloorPlan
    let raw: URL
    @State private var message: String?

    var body: some View {
        Group {
            if let message { Text(message) }
            else { ProgressView("Checking recorded depth…").tint(.white) }
        }.task {
            // A drawing edit may move a floor independently of the cameras. Query measured footprints only.
            guard plan.floorPolygons.contains(where: { $0.elevation == floor.elevation && $0.outline == floor.outline }) else {
                message = "This floor differs from the measured plan. Open the measured version to check clearance."
                return
            }
            let work = Task.detached(priority: .userInitiated) { [point, floor, plan, raw] in
                try PlanCeilingMeasurements.clearance(at: point, floor: floor, plan: plan, raw: raw)
            }
            do {
                let value = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                try Task.checkCancellation()
                if let value {
                    let title = value.isClassifiedCeiling ? "Floor to ceiling" : "Floor to overhead surface"
                    message = "\(title) \(PlanHeightContext.length(value.heightMeters)) · \(value.supportingViews) supporting depth views"
                } else {
                    message = "Insufficient depth coverage to measure clearance at this point."
                }
            } catch {
                if !Task.isCancelled { message = "Couldn’t verify the saved depth and alignment at this point." }
            }
        }
    }
}
