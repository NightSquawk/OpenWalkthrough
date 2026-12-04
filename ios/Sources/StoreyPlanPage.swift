import Foundation

struct StoreyPlanPage: Identifiable {
    let index: Int
    let title: String
    let detail: String
    let plan: FloorPlan
    let stairs: [PlanStairSymbol]
    let frame: PlanMapFrame
    var id: Int { index }

    static func pages(plan: FloorPlan, map: StairEvidence.Map) -> [Self] {
        let stairIDs = Set(map.links.map(\.stair.id))
        var visibleStairs = [UUID: FloorPlan.Feature]()
        let references = plan.referenceIDs
        var stairReferences = [UUID: String]()
        for (feature, reference) in zip(plan.features, references) where feature.kind == .object {
            if let id = feature.identifier, stairIDs.contains(id), feature.drawableLength != nil {
                visibleStairs[id] = feature
                stairReferences[id] = reference
            }
        }
        let links = map.links.filter { visibleStairs[$0.stair.id] != nil }
        let levels = map.levels.filter { level in
            level.status != .suggested || links.contains { $0.lower == level.index || $0.upper == level.index }
        }
        guard levels.count > 1 || !links.isEmpty else { return [] }
        let observed = levels.filter { $0.status != .suggested && $0.elevation?.isFinite == true }
        let unknown = (map.levels.map(\.index).max() ?? -1) + 1
        let referenceElevation = observed.compactMap(\.elevation).min()
        var featuresByPage = [Int: [FloorPlan.Feature]](), idsByPage = [Int: [String?]]()
        var parentWallLevel = [UUID: Int]()
        for wall in plan.features where wall.kind == .wall {
            if let id = wall.identifier, let level = floorForFeature(wall, observed: observed) {
                parentWallLevel[id] = level
            }
        }
        for (i, feature) in plan.features.enumerated() where feature.drawableLength != nil {
            if let id = feature.identifier, visibleStairs[id] != nil { continue }
            let parent = feature.parentIdentifier.flatMap { parentWallLevel[$0] }
            let level = parent ?? floorForFeature(feature, observed: observed) ?? unknown
            featuresByPage[level, default: []].append(feature)
            idsByPage[level, default: []].append(references[i])
        }
        var symbols = [Int: [PlanStairSymbol]]()
        for link in links {
            let id = link.stair.id
            guard let stair = visibleStairs[id] else { continue }
            func symbol(_ label: String) -> PlanStairSymbol {
                .init(id: id, outline: stair.outline, label: label, reference: stairReferences[id])
            }
            if let index = link.lower {
                let label = link.isConfirmed ? "Stairs up" : "Stairs · possibly up"
                symbols[index, default: []].append(symbol(label))
            }
            if let index = link.upper, link.upper != link.lower {
                let label = link.isConfirmed ? "Stairs down" : "Stairs · possibly down"
                symbols[index, default: []].append(symbol(label))
            }
            if link.lower == nil && link.upper == nil {
                symbols[unknown, default: []].append(symbol("Stairs · level unknown"))
            }
        }
        let points = plan.features.flatMap(\.outline) + levels.flatMap { $0.floors.flatMap(\.outline) }
        let arcs = plan.features.compactMap { $0.doorSwing?.sector($0.outline)?.arc }.flatMap { $0 }
        guard let frame = PlanMapFrame(points: points + arcs, angle: plan.roomGeometry.drawingAngle) else { return [] }
        func page(_ index: Int, _ title: String, _ detail: String, floors: [StairEvidence.Floor] = []) -> Self {
            let floorPlan = FloorPlan(features: featuresByPage[index] ?? [],
                                      floorPolygons: floors.map { .init(outline: $0.outline, elevation: $0.elevation) },
                                      referenceIDs: idsByPage[index])
            return Self(index: index, title: title, detail: detail, plan: floorPlan, stairs: symbols[index] ?? [], frame: frame)
        }
        var pages = levels.map { level in
            page(level.index, "Level \(level.index + 1)", description(of: level, relativeTo: referenceElevation), floors: level.floors)
        }
        if featuresByPage[unknown] != nil || symbols[unknown] != nil {
            pages.append(page(unknown, "Unassigned", "Scan these features from a nearby landing to establish their level."))
        }
        return pages
    }

    private static func floorForFeature(_ feature: FloorPlan.Feature, observed: [StairEvidence.Level]) -> Int? {
        guard let bottom = feature.bottomY, bottom.isFinite else { return nil }
        // RoomPlan's gravity-aligned wall bases and door thresholds normally start at the floor.
        // An unparented window or a wall-mounted fixture may start well above its floor.
        let maxOffset: Double = switch feature.kind {
        case .wall, .door, .opening: 0.85
        case .window, .object: 2.4
        }
        return observed.compactMap { level -> (index: Int, height: Double)? in
            guard let height = level.elevation, (-0.4...maxOffset).contains(bottom - height) else { return nil }
            if let top = feature.topY, top.isFinite, top <= height { return nil }
            return (level.index, height)
        }.min { abs(bottom - $0.height) < abs(bottom - $1.height) }?.index
    }

    private static func description(of level: StairEvidence.Level, relativeTo base: Double?) -> String {
        let source: String
        switch level.status {
        case .suggested: return "Possible level · Scan the landing to map this floor."
        case .measured: source = "Measured floor"
        case .traversed: source = "Floor elevation estimated from stair traversal"
        }
        guard let base, let elevation = level.elevation else { return source }
        if abs(elevation - base) < 0.01 { return "\(source) · Elevation reference (0 m)" }
        return "\(source) · \(FloorPlan.metric(CGFloat(elevation - base))) above the reference floor"
    }
}

@MainActor
func writeStoreyPDF(_ pages: [StoreyPlanPage], to url: URL, showFurniture: Bool, edited: Bool = false,
                    rescanWallIDs: Set<String> = [], alignmentNote: String? = nil) throws {
    let sections = pages.map {
        PlanPDFSection(plan: $0.plan, levelTitle: $0.title, detail: $0.detail, stairs: $0.stairs, mapFrame: $0.frame)
    }
    try writePlanPDF(sections, to: url, showFurniture: showFurniture, edited: edited, rescanWallIDs: rescanWallIDs, alignmentNote: alignmentNote)
}
