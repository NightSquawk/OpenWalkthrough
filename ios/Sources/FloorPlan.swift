import RoomPlan
import SwiftUI
import UIKit
import simd

struct FloorPlan: Codable, Sendable {
    struct Feature: Codable, Sendable {
        let outline: [CGPoint]
        let label: String
        let kind: Kind
        /// Absolute world Y coordinates in meters. Older plans contain only the X/Z outline.
        let bottomY: Double?
        let topY: Double?
        let identifier: UUID?
        let parentIdentifier: UUID?
        let wallTopIsLevel: Bool?
        var verifiedFixture: Fixture?
        var doorSwing: DoorSwing?
        // Recovered from the original RoomPlan archive for older scans. Omit from the edit fingerprint.
        var recoveredStorage: Fixture? = nil
        enum CodingKeys: String, CodingKey {
            case outline, label, kind, bottomY, topY, identifier, parentIdentifier, wallTopIsLevel
            case verifiedFixture, doorSwing
        }

        init(outline: [CGPoint], label: String, kind: Kind, bottomY: Double? = nil, topY: Double? = nil,
             identifier: UUID? = nil, parentIdentifier: UUID? = nil, wallTopIsLevel: Bool? = nil) {
            self.outline = outline
            self.label = label
            self.kind = kind
            self.bottomY = bottomY
            self.topY = topY
            self.identifier = identifier
            self.parentIdentifier = parentIdentifier
            self.wallTopIsLevel = wallTopIsLevel
        }

        var isLowConfidenceObject: Bool { kind == .object && label.hasSuffix("?") }

        var displayLabel: String {
            if let verifiedFixture { return kind == .door ? "Closet entrance" : verifiedFixture.rawValue }
            if let recoveredStorage { return recoveredStorage.rawValue + (isLowConfidenceObject ? "?" : "") }
            return label
        }

        var fixtureSource: String {
            if verifiedFixture != nil { return "Site verified" }
            return isLowConfidenceObject ? "RoomPlan · low confidence" : "RoomPlan"
        }

        var drawableLength: CGFloat? {
            guard outline.count >= (kind == .object ? 3 : 2),
                  outline.allSatisfy(RoomGeometry.isFinite) else { return nil }
            let length = RoomGeometry.length(of: outline)
            return length.isFinite && length >= 0.01 ? length : nil
        }
    }

    enum Kind: String, Codable, Sendable {
        case wall, door, opening, window, object
    }

    enum Fixture: String, Codable, CaseIterable, Sendable {
        case closet = "Closet", cupboard = "Cupboard", shelf = "Shelving"
        case fridge = "Refrigerator", stove = "Stove", oven = "Oven", dishwasher = "Dishwasher", sink = "Sink"
    }

    enum DoorSwing: String, Codable, CaseIterable, Sendable {
        case aClockwise, aCounterclockwise, bClockwise, bCounterclockwise

        var title: String {
            switch self {
            case .aClockwise: "Hinge A · clockwise"
            case .aCounterclockwise: "Hinge A · counterclockwise"
            case .bClockwise: "Hinge B · clockwise"
            case .bCounterclockwise: "Hinge B · counterclockwise"
            }
        }

        // Plan Y points down. Start at the latch on the closed leaf and rotate around the confirmed hinge.
        func sector(_ points: [CGPoint]) -> (hinge: CGPoint, arc: [CGPoint])? {
            guard points.count == 2, points.allSatisfy(RoomGeometry.isFinite),
                  RoomGeometry.distance(points[0], points[1]) > 0.001 else { return nil }
            let atA = self == .aClockwise || self == .aCounterclockwise
            let hinge = points[atA ? 0 : 1], latch = points[atA ? 1 : 0]
            let dx = latch.x - hinge.x, dy = latch.y - hinge.y
            let turn: CGFloat = self == .aClockwise || self == .bClockwise ? .pi / 2 : -.pi / 2
            let arc = (0...24).map { step in
                let angle = CGFloat(step) * turn / 24
                return CGPoint(x: hinge.x + dx * cos(angle) - dy * sin(angle),
                               y: hinge.y + dx * sin(angle) + dy * cos(angle))
            }
            return (hinge, arc)
        }
    }

    struct FloorPolygon: Codable, Sendable {
        let outline: [CGPoint]
        let elevation: Double
    }

    let features: [Feature]
    private let measuredFloors: [FloorPolygon]?
    private let originalReferenceIDs: [String?]?

    var referenceIDs: [String?] {
        if let originalReferenceIDs, originalReferenceIDs.count == features.count { return originalReferenceIDs }
        var counts: [Kind: Int] = [:]
        return features.map { feature in
            guard feature.drawableLength != nil else { return nil }
            counts[feature.kind, default: 0] += 1
            let prefix: String = switch feature.kind {
            case .wall: "W"
            case .door: "D"
            case .opening: "O"
            case .window: "WN"
            case .object: "F"
            }
            return "\(prefix)\(counts[feature.kind, default: 0])"
        }
    }

    var floorPolygons: [FloorPolygon] { measuredFloors ?? [] }
    var roomGeometry: RoomGeometry { RoomGeometry(plan: self) }
    var shellFootprint: [CGPoint] { roomGeometry.footprint }
    var shellFloorY: Double? { roomGeometry.floorY }
    var shellCeilingY: Double? { roomGeometry.ceilingY }
    var shellFloorIsInferred: Bool { roomGeometry.floorIsInferred }

    init(features: [Feature], floorPolygons: [FloorPolygon] = [], referenceIDs: [String?]? = nil) {
        self.features = features
        self.measuredFloors = floorPolygons.isEmpty ? nil : floorPolygons
        self.originalReferenceIDs = referenceIDs
    }

    init(room: CapturedRoom) {
        let surfaces: [(Kind, [CapturedRoom.Surface])] = [
            (.wall, room.walls), (.door, room.doors),
            (.opening, room.openings), (.window, room.windows)
        ]
        var features: [Feature] = surfaces.flatMap { kind, group in
            group.map { surface in
                let halfWidth = surface.dimensions.x / 2
                let halfHeight = surface.dimensions.y / 2
                let polygon = surface.polygonCorners
                let minX = polygon.map(\.x).min() ?? -halfWidth
                let maxX = polygon.map(\.x).max() ?? halfWidth
                let line = Self.curvePoints(surface.curve) ?? [SIMD3(minX, 0, 0), SIMD3(maxX, 0, 0)]
                let outline = line.map { Self.project(Self.world($0, surface.transform)) }
                let corners = polygon.isEmpty ? line.flatMap {
                    [SIMD3($0.x, -halfHeight, $0.z), SIMD3($0.x, halfHeight, $0.z)]
                } : polygon
                let bounds = Self.verticalBounds(corners, surface.transform)
                let length = RoomGeometry.length(of: outline)
                return Feature(outline: outline, label: "\(kind.rawValue.capitalized) \(Self.metric(length))", kind: kind,
                               bottomY: bounds?.lowerBound, topY: bounds?.upperBound,
                               identifier: surface.identifier, parentIdentifier: surface.parentIdentifier,
                               wallTopIsLevel: kind == .wall ? Self.levelWallTop(corners) : nil)
            }
        }
        for object in room.objects {
            features.append(Self.objectFeature(object))
        }
        self.init(features: features.filter { $0.outline.allSatisfy(RoomGeometry.isFinite) },
                  floorPolygons: room.floors.compactMap(Self.floorPolygon))
    }

    static func floorPolygon(_ floor: CapturedRoom.Surface) -> FloorPolygon? {
        // RoomPlan reports a polygon in the surface's local plane, which may be rotated into X/Z.
        let corners = floor.polygonCorners.map { Self.world($0, floor.transform) }
        let heights = corners.map { Double($0.y) }
        guard heights.allSatisfy(\.isFinite), let low = heights.min(), let high = heights.max(),
              high - low <= 0.12, let outline = RoomGeometry.floorOutline(corners.map(Self.project)) else { return nil }
        return FloorPolygon(outline: outline, elevation: heights.reduce(0, +) / Double(heights.count))
    }

    static func objectLabel(_ category: CapturedRoom.Object.Category, attributes: [any CapturedRoomAttribute]) -> String {
        switch category {
        case .storage:
            let types = Set(attributes.compactMap { $0 as? StorageType })
            if types == [.cabinet] { return Fixture.cupboard.rawValue }
            if types == [.shelf] { return Fixture.shelf.rawValue }
            return "Storage"
        case .stairs: return "Stairs"
        case .refrigerator: return Fixture.fridge.rawValue
        case .stove: return Fixture.stove.rawValue
        case .oven: return Fixture.oven.rawValue
        case .dishwasher: return Fixture.dishwasher.rawValue
        case .sink: return Fixture.sink.rawValue
        case .washerDryer: return "Washer/dryer"
        default: return String(describing: category).capitalized
        }
    }

    private static func objectFeature(_ object: CapturedRoom.Object) -> Feature {
        let x = object.dimensions.x / 2, y = object.dimensions.y / 2, z = object.dimensions.z / 2
        let corners: [SIMD3<Float>] = [SIMD3(-x, 0, -z), SIMD3(x, 0, -z), SIMD3(x, 0, z), SIMD3(-x, 0, z)]
        let bounds = verticalBounds(corners.flatMap { [SIMD3($0.x, -y, $0.z), SIMD3($0.x, y, $0.z)] }, object.transform)
        let label = objectLabel(object.category, attributes: object.attributes)
        return Feature(outline: corners.map { project(world($0, object.transform)) },
                       label: object.confidence == .low ? "\(label)?" : label, kind: .object,
                       bottomY: bounds?.lowerBound, topY: bounds?.upperBound, identifier: object.identifier,
                       parentIdentifier: object.parentIdentifier)
    }

    /// Recover omitted storage attributes only when one archived object matches one captured footprint and height.
    func enrichingStorage(from capturedRoomURL: URL) -> Self {
        let generic = features.indices.filter {
            let feature = features[$0]
            return feature.kind == .object && ["Storage", "Storage?"].contains(feature.label)
                && feature.recoveredStorage == nil
        }
        struct Archive: Decodable { let objects: [CapturedRoom.Object] }
        let maximumArchiveBytes = 16 * 1024 * 1024
        guard !generic.isEmpty,
              let file = try? capturedRoomURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              file.isRegularFile == true, file.isSymbolicLink == false,
              let size = file.fileSize, size > 0, size <= maximumArchiveBytes,
              let data = try? Data(contentsOf: capturedRoomURL, options: .mappedIfSafe), data.count <= maximumArchiveBytes,
              let room = try? JSONDecoder().decode(Archive.self, from: data) else { return self }
        let candidates = room.objects.filter { $0.category == .storage }.map(Self.objectFeature)
        var assignments: [Int: [Int]] = [:]
        for index in generic {
            let stored = features[index]
            let matches = candidates.indices.filter { i in
                let candidate = candidates[i]
                if let id = stored.identifier { return candidate.identifier == id }
                guard stored.outline.count == 4, candidate.outline.count == 4,
                      stored.isLowConfidenceObject == candidate.isLowConfidenceObject else { return false }
                if let base = stored.bottomY, let other = candidate.bottomY, abs(base - other) > 0.002 { return false }
                if let top = stored.topY, let other = candidate.topY, abs(top - other) > 0.002 { return false }
                return zip(stored.outline, candidate.outline).allSatisfy { RoomGeometry.distance($0.0, $0.1) <= 0.002 }
            }
            for candidate in matches { assignments[candidate, default: []].append(index) }
        }
        var updated = features
        let uses = Dictionary(grouping: assignments.values.flatMap { $0 }, by: { $0 })
        for (candidate, indices) in assignments where indices.count == 1 && uses[indices[0]]?.count == 1 {
            let label = candidates[candidate].label.trimmingCharacters(in: CharacterSet(charactersIn: "?"))
            updated[indices[0]].recoveredStorage = Fixture(rawValue: label)
        }
        return Self(features: updated, floorPolygons: floorPolygons, referenceIDs: originalReferenceIDs)
    }

    static func metric(_ length: CGFloat, digits: Int = 2) -> String {
        "\(Double(length).formatted(.number.precision(.fractionLength(digits)))) m"
    }

    private static func world(_ point: SIMD3<Float>, _ transform: simd_float4x4) -> SIMD4<Float> {
        transform * SIMD4(point.x, point.y, point.z, 1)
    }

    private static func project(_ point: SIMD4<Float>) -> CGPoint {
        CGPoint(x: CGFloat(point.x), y: CGFloat(point.z))
    }

    private static func verticalBounds(_ corners: [SIMD3<Float>], _ transform: simd_float4x4) -> ClosedRange<Double>? {
        let heights = corners.map { Double(world($0, transform).y) }
        guard heights.allSatisfy(\.isFinite), let low = heights.min(), let high = heights.max(), low < high else { return nil }
        return low...high
    }

    private static func levelWallTop(_ corners: [SIMD3<Float>]) -> Bool {
        guard let low = corners.map(\.y).min(), let high = corners.map(\.y).max(), high > low else { return false }
        let upper = corners.map(\.y).filter { $0 > (high + low) / 2 }
        guard upper.count >= 2, let lowest = upper.min() else { return false }
        return high - lowest <= 0.20
    }

    private static func curvePoints(_ curve: CapturedRoom.Surface.Curve?) -> [SIMD3<Float>]? {
        guard let curve, curve.radius.isFinite, curve.radius > 0 else { return nil }
        let start = curve.startAngle.converted(to: .radians).value
        let sweep = curve.endAngle.converted(to: .radians).value - start
        guard start.isFinite, sweep.isFinite, abs(sweep) > 0.0001, abs(sweep) < 2 * .pi + 0.001 else { return nil }
        let segments = max(2, Int(ceil(abs(sweep) / (.pi / 36))))
        return (0...segments).map { step in
            let angle = start + Double(step) * sweep / Double(segments)
            return SIMD3(curve.center.x + curve.radius * Float(cos(angle)), 0,
                         curve.center.y + curve.radius * Float(sin(angle)))
        }
    }
}

struct PlanStairSymbol: Identifiable {
    let id: UUID
    let outline: [CGPoint]
    let label: String
    let reference: String?

    var choiceTitle: String { reference.map { "\(label) · \($0)" } ?? label }

    /// RoomPlan supplies the staircase box. Conventional crossbars mark its footprint.
    static func crossbars(in points: [CGPoint]) -> [(CGPoint, CGPoint)] {
        guard points.count == 4 else { return [] }
        let i = RoomGeometry.distance(points[0], points[1]) >= RoomGeometry.distance(points[1], points[2]) ? 0 : 1
        func between(_ start: CGPoint, _ end: CGPoint, at t: CGFloat) -> CGPoint {
            CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
        }
        return [0.2, 0.4, 0.6, 0.8].map { t in
            (between(points[i], points[(i + 1) % 4], at: t), between(points[(i + 3) % 4], points[(i + 2) % 4], at: t))
        }
    }
}

struct PlanMapFrame {
    let angle: CGFloat
    let bounds: CGRect

    init?(points: [CGPoint], angle: CGFloat) {
        let rotation = CGAffineTransform(rotationAngle: -angle)
        let rotated = points.filter(RoomGeometry.isFinite).map { $0.applying(rotation) }
        guard let left = rotated.map(\.x).min(), let right = rotated.map(\.x).max(),
              let top = rotated.map(\.y).min(), let bottom = rotated.map(\.y).max() else { return nil }
        self.angle = angle
        self.bounds = CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }
}

struct FloorDrawing: View {
    let plan: FloorPlan
    var showFurniture = true
    var showLowConfidenceFurniture = true
    var dimensionOverflowNote = "More dimensions in PDF"
    var rescanWallIDs: Set<String> = []
    var stairs: [PlanStairSymbol] = []
    var mapFrame: PlanMapFrame?

    var onSelectMeasurement: ((String) -> Void)?
    var onSelectStair: ((UUID) -> Void)?

    var body: some View {
        let drawing = PlanDrawing(plan: plan, showFurniture: showFurniture,
                                  showLowConfidenceFurniture: showLowConfidenceFurniture, rescanWallIDs: rescanWallIDs,
                                  stairs: stairs, mapFrame: mapFrame)
        let rescan = drawing.rescanReferences
        let canvas = Canvas { context, size in
            drawing.draw(in: context, size: size, dimensionOverflowNote: dimensionOverflowNote)
        }
        .background(.white)
        .accessibilityLabel("Floor plan with \(plan.features.filter { $0.kind != .object }.count) structural features")
        .accessibilityValue((stairs.map(\.label) + (rescan.isEmpty ? [] : ["Walls to rescan: \(rescan.joined(separator: ", "))"]))
            .joined(separator: ". "))
        if onSelectMeasurement != nil || onSelectStair != nil {
            GeometryReader { proxy in
                canvas.contentShape(Rectangle()).onTapGesture { point in
                    if let onSelectStair, let id = drawing.stair(at: point, size: proxy.size) { onSelectStair(id) }
                    else if let id = drawing.measurement(at: point, size: proxy.size) { onSelectMeasurement?(id) }
                }
            }
        } else { canvas }
    }
}

struct FloorFixtureInventory: View {
    let plan: FloorPlan

    var body: some View {
        let rows = PlanMark.inventory(for: plan, includeObjects: true)
        if !rows.isEmpty {
            DisclosureGroup("Fixtures and furnishings (\(rows.count))") {
                ForEach(rows, id: \.id) { mark in
                    HStack(alignment: .firstTextBaseline) {
                        Text("\(mark.id) · \(mark.inventoryLabel)")
                        Spacer()
                        Text(mark.inventorySource).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }
}

private struct PlanMark {
    let feature: FloorPlan.Feature
    let id: String
    let width: CGFloat
    var points: [CGPoint]

    static func marks(for plan: FloorPlan) -> [Self] {
        zip(plan.features, plan.referenceIDs).compactMap { feature, id in
            guard let id, let width = feature.drawableLength else { return nil }
            return PlanMark(feature: feature, id: id, width: width, points: feature.outline)
        }
    }

    static func inventory(for plan: FloorPlan, includeObjects: Bool) -> [Self] {
        marks(for: plan).filter {
            ($0.feature.kind == .object && includeObjects) ||
                ($0.feature.kind == .door && ($0.feature.verifiedFixture == .closet || $0.feature.doorSwing != nil))
        }
    }

    var inventoryLabel: String {
        if feature.kind == .door {
            return feature.verifiedFixture == .closet ? "Closet entrance" : "Door"
        }
        return feature.displayLabel.trimmingCharacters(in: CharacterSet(charactersIn: "?"))
    }

    var inventorySource: String {
        if let swing = feature.doorSwing { return "Site verified · \(swing.title)" }
        return feature.fixtureSource
    }
}

private struct PlanLine {
    let points: [CGPoint]
    let distances: [CGFloat]

    init(_ points: [CGPoint]) {
        self.points = points
        var distances: [CGFloat] = [0]
        for (a, b) in zip(points, points.dropFirst()) {
            let last = distances[distances.count - 1]
            distances.append(last + RoomGeometry.distance(a, b))
        }
        self.distances = distances
    }

    var length: CGFloat { distances.last ?? 0 }

    func nearest(to point: CGPoint) -> (offset: CGFloat, distance: CGFloat)? {
        var best: (offset: CGFloat, distance: CGFloat)?
        for i in points.indices.dropLast() {
            let a = points[i]
            let b = points[i + 1]
            let dx = b.x - a.x
            let dy = b.y - a.y
            let span = dx * dx + dy * dy
            guard span > 0 else { continue }
            let t = max(0, min(1, ((point.x - a.x) * dx + (point.y - a.y) * dy) / span))
            let separation = RoomGeometry.distance(point, CGPoint(x: a.x + t * dx, y: a.y + t * dy))
            if best.map({ separation < $0.distance }) ?? true {
                best = (distances[i] + t * (distances[i + 1] - distances[i]), separation)
            }
        }
        return best
    }

    func point(at offset: CGFloat) -> CGPoint {
        for i in points.indices.dropLast() where offset <= distances[i + 1] {
            let a = points[i]
            let b = points[i + 1]
            let span = distances[i + 1] - distances[i]
            guard span > 0 else { continue }
            let t = (offset - distances[i]) / span
            return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
        }
        return points.last ?? .zero
    }

    func portion(from start: CGFloat, to end: CGFloat) -> [CGPoint] {
        [point(at: start)] + points.indices.filter { distances[$0] > start && distances[$0] < end }.map { points[$0] }
            + [point(at: end)]
    }
}

struct PlanDrawing {
    let geometry: RoomGeometry
    private let marks: [PlanMark]
    private let measuredFloors: [[CGPoint]]
    private let wallPieces: [(id: String, points: [CGPoint])]
    private let rescanWallIDs: Set<String>
    private let stairs: [PlanStairSymbol]
    private let mapFrame: PlanMapFrame?
    fileprivate var rescanReferences: [String] {
        marks.filter { $0.feature.kind == .wall && rescanWallIDs.contains($0.id) }.map(\.id)
    }

    private static let ink = Color(red: 0.13, green: 0.19, blue: 0.24)
    private static let detail = Color(red: 0.28, green: 0.36, blue: 0.41)
    private static let window = Color(red: 0.05, green: 0.38, blue: 0.58)
    private static let rescanInk = Color(red: 0.60, green: 0.21, blue: 0.06)

    init(plan: FloorPlan, showFurniture: Bool, showLowConfidenceFurniture: Bool, rescanWallIDs: Set<String> = [],
         stairs: [PlanStairSymbol] = [], mapFrame: PlanMapFrame? = nil) {
        self.rescanWallIDs = rescanWallIDs
        self.stairs = stairs
        self.mapFrame = mapFrame
        geometry = plan.roomGeometry
        measuredFloors = plan.floorPolygons.map(\.outline).filter { $0.count >= 3 && $0.allSatisfy(RoomGeometry.isFinite) }
        var marks = PlanMark.marks(for: plan).filter { mark in
            mark.feature.kind != .object || (showFurniture && (showLowConfidenceFurniture || !mark.feature.isLowConfidenceObject))
        }
        let walls = marks.indices.filter { marks[$0].feature.kind == .wall }
        let paths = Dictionary(uniqueKeysWithValues: walls.map { ($0, PlanLine(marks[$0].points)) })
        var gaps: [Int: [ClosedRange<CGFloat>]] = [:]
        for index in marks.indices {
            let mark = marks[index]
            guard mark.feature.kind != .wall, mark.feature.kind != .object,
                  let first = mark.points.first, let last = mark.points.last else { continue }
            var best: (wall: Int, gap: ClosedRange<CGFloat>, score: CGFloat)?
            for wall in walls {
                guard mark.feature.parentIdentifier == nil || mark.feature.parentIdentifier == marks[wall].feature.identifier,
                      let path = paths[wall], let a = path.nearest(to: first), let b = path.nearest(to: last),
                      let center = path.nearest(to: RoomGeometry.midpoint(of: mark.points)) else { continue }
                let maxDistance: CGFloat = mark.feature.parentIdentifier == nil ? 0.10 : 0.22
                let length = abs(a.offset - b.offset)
                guard max(a.distance, b.distance, center.distance) <= maxDistance,
                      length >= mark.width * 0.75, length <= mark.width * 1.3 else { continue }
                let score = a.distance + b.distance + center.distance
                if best.map({ score < $0.score }) ?? true {
                    best = (wall, min(a.offset, b.offset)...max(a.offset, b.offset), score)
                }
            }
            if let best, let path = paths[best.wall] {
                gaps[best.wall, default: []].append(best.gap)
                let snap = path.portion(from: best.gap.lowerBound, to: best.gap.upperBound)
                // Keep the captured A/B order even when the wall runs in the opposite direction.
                marks[index].points = RoomGeometry.distance(first, snap[0]) <= RoomGeometry.distance(last, snap[0])
                    ? snap : Array(snap.reversed())
            }
        }
        self.marks = marks
        wallPieces = walls.flatMap { index -> [(String, [CGPoint])] in
            guard let path = paths[index] else { return [] }
            var pieces: [[CGPoint]] = []
            var start: CGFloat = 0
            for gap in (gaps[index] ?? []).sorted(by: { $0.lowerBound < $1.lowerBound }) {
                if gap.lowerBound > start { pieces.append(path.portion(from: start, to: gap.lowerBound)) }
                start = max(start, gap.upperBound)
            }
            if start < path.length { pieces.append(path.portion(from: start, to: path.length)) }
            return pieces.map { (marks[index].id, $0) }
        }
    }

    private func layout(for size: CGSize, compact: Bool = false) -> (area: CGRect, plot: CGRect, scale: CGFloat, transform: CGAffineTransform)? {
        guard size.width >= 96, size.height >= 96 else { return nil }
        func localFrame() -> PlanMapFrame? {
            let structure = marks.filter { $0.feature.kind != .object }
            let fitMarks = structure.isEmpty ? marks : structure
            var fitPoints = fitMarks.flatMap(\.points) + geometry.footprint + stairs.flatMap(\.outline)
            if compact { fitPoints += measuredFloors.flatMap { $0 } }
            fitPoints += marks.compactMap { $0.feature.doorSwing?.sector($0.feature.outline)?.arc }.flatMap { $0 }
            return PlanMapFrame(points: fitPoints, angle: geometry.drawingAngle)
        }
        guard let frame = mapFrame ?? localFrame() else { return nil }
        let angle = frame.angle
        let planArea = CGRect(x: 8, y: 8, width: size.width - 16, height: size.height - (compact ? 16 : 34))
        let plot = compact ? planArea.insetBy(dx: 3, dy: 3)
            : planArea.insetBy(dx: min(46, planArea.width * 0.15), dy: min(42, planArea.height * 0.15))
        let scale = min(plot.width / max(0.1, frame.bounds.width), plot.height / max(0.1, frame.bounds.height))
        let transform = CGAffineTransform(a: cos(angle) * scale, b: -sin(angle) * scale,
                                          c: sin(angle) * scale, d: cos(angle) * scale,
                                          tx: plot.midX - frame.bounds.midX * scale,
                                          ty: plot.midY - frame.bounds.midY * scale)
        return (planArea, plot, scale, transform)
    }

    func measurement(at point: CGPoint, size: CGSize) -> String? {
        guard let layout = layout(for: size), layout.area.contains(point) else { return nil }
        var best: (id: String, distance: CGFloat)?
        for mark in marks where mark.feature.kind != .object {
            let line = PlanLine(mark.points.map { $0.applying(layout.transform) })
            guard let hit = line.nearest(to: point), hit.distance <= 16 else { continue }
            // Prefer the opening when it overlaps the wall in the drawing.
            let distance = hit.distance - (mark.feature.kind == .wall ? 0 : 2)
            if distance < (best?.distance ?? .infinity) { best = (mark.id, distance) }
        }
        return best?.id
    }

    func stair(at point: CGPoint, size: CGSize) -> UUID? {
        guard let layout = layout(for: size), layout.area.contains(point) else { return nil }
        let world = point.applying(layout.transform.inverted())
        let hits = stairs.filter { Self.path($0.outline, closed: true).contains(world) }
        return hits.count == 1 ? hits[0].id : nil
    }

    func draw(in context: GraphicsContext, size: CGSize, dimensionOverflowNote: String, compact: Bool = false,
              highlightedRoom: [CGPoint]? = nil) {
        let bounds = CGRect(origin: .zero, size: size)
        guard let layout = layout(for: size, compact: compact) else {
            context.draw(Text("No floor plan geometry available").font(.system(size: 12)).foregroundStyle(Self.detail),
                         at: CGPoint(x: bounds.midX, y: bounds.midY))
            return
        }
        let (planArea, plot, scale, transform) = layout
        func display(_ point: CGPoint) -> CGPoint { point.applying(transform) }

        context.drawLayer { layer in
            layer.clip(to: Path(planArea))
            let fill = geometry.floorIsInferred ? Color(red: 0.96, green: 0.97, blue: 0.98)
                : Color(red: 0.94, green: 0.97, blue: 0.98)
            // On a storey page, only an observed floor surface establishes its filled footprint.
            // In particular, unassigned walls may occupy different vertical levels.
            let outlines = mapFrame != nil || (compact && !measuredFloors.isEmpty) ? measuredFloors : [geometry.footprint]
            for outline in outlines {
                let floor = Self.path(outline.map(display), closed: true)
                layer.fill(floor, with: .color(fill))
                if compact, outline == highlightedRoom {
                    layer.fill(floor, with: .color(.teal.opacity(0.42)))
                    layer.stroke(floor, with: .color(Self.window), lineWidth: 2)
                }
            }
            let displayed = marks.map { mark in
                var mark = mark
                mark.points = mark.points.map(display)
                return mark
            }
            for mark in displayed where mark.feature.kind == .object {
                let shape = Self.path(mark.points, closed: true)
                let low = mark.feature.isLowConfidenceObject
                layer.fill(shape, with: .color(Self.detail.opacity(low ? 0.05 : 0.11)))
                layer.stroke(shape, with: .color(Self.detail.opacity(low ? 0.47 : 0.70)),
                             style: StrokeStyle(lineWidth: 0.9, dash: low ? [3, 2] : []))
            }
            for piece in wallPieces {
                let path = Self.path(piece.points.map(display))
                if rescanWallIDs.contains(piece.id) {
                    layer.stroke(path, with: .color(Self.rescanInk), style: StrokeStyle(lineWidth: 4.5, lineJoin: .round))
                    layer.stroke(path, with: .color(.white), style: StrokeStyle(lineWidth: 1.4, dash: [5, 3]))
                } else {
                    layer.stroke(path, with: .color(Self.ink), style: StrokeStyle(lineWidth: 3.3, lineCap: .square, lineJoin: .round))
                }
            }
            for mark in displayed where mark.feature.kind != .wall && mark.feature.kind != .object {
                drawSymbol(mark, in: layer)
            }
            var stairBadges = [CGRect]()
            for symbol in stairs {
                if let used = drawStair(symbol.outline.map(display), label: symbol.label, in: layer,
                                        bounds: planArea, occupied: stairBadges) {
                    stairBadges.append(used)
                }
            }
            guard !compact else { return }
            let center = CGPoint(x: plot.midX, y: plot.midY)
            var badges = stairBadges
            for mark in displayed where mark.feature.kind == .wall && rescanWallIDs.contains(mark.id) && mark.width * scale < 12 {
                badges.append(drawRescanDiamond(at: RoomGeometry.midpoint(of: mark.points), center: center, in: layer))
            }
            let omitted = drawLabels(displayed, in: layer, bounds: planArea, center: center, reserved: badges)
            if omitted > 0 {
                let caption = Text(dimensionOverflowNote).font(.system(size: 8)).foregroundStyle(Self.detail)
                layer.draw(caption, at: CGPoint(x: planArea.maxX - 2, y: planArea.maxY - 1), anchor: .bottomTrailing)
            }
        }
        if !compact { drawScale(in: context, bounds: bounds, scale: scale) }
    }

    // addLine preserves the move-to point even on two-point features and closed furniture footprints.
    private static func path(_ points: [CGPoint], closed: Bool = false) -> Path {
        Path { path in
            guard let first = points.first else { return }
            path.move(to: first)
            for point in points.dropFirst() { path.addLine(to: point) }
            if closed { path.closeSubpath() }
        }
    }

    private func drawStair(_ points: [CGPoint], label: String, in context: GraphicsContext, bounds: CGRect,
                           occupied: [CGRect]) -> CGRect? {
        guard points.count >= 3 else { return nil }
        let color = Color(red: 0.02, green: 0.37, blue: 0.31)
        let footprint = Self.path(points, closed: true)
        context.fill(footprint, with: .color(color.opacity(0.14)))
        context.stroke(footprint, with: .color(color), lineWidth: 1.6)
        for (a, b) in PlanStairSymbol.crossbars(in: points) {
            context.stroke(Self.path([a, b]), with: .color(color), lineWidth: 0.85)
        }
        let rect = footprint.boundingRect
        let text = context.resolve(Text(label).font(.system(size: 9, weight: .semibold)).foregroundStyle(color))
        let size = text.measure(in: bounds.size)
        let x = min(max(rect.midX, bounds.minX + size.width / 2 + 3), bounds.maxX - size.width / 2 - 3)
        let candidates = [CGPoint(x: x, y: rect.maxY + size.height / 2 + 2),
                          CGPoint(x: x, y: rect.minY - size.height / 2 - 2),
                          CGPoint(x: rect.maxX + size.width / 2 + 4, y: rect.midY),
                          CGPoint(x: rect.minX - size.width / 2 - 4, y: rect.midY)]
        let captions = candidates.map { center in
            CGRect(x: center.x - size.width / 2 - 2, y: center.y - size.height / 2,
                   width: size.width + 4, height: size.height)
        }
        guard let caption = captions.first(where: { box in bounds.contains(box) && !occupied.contains { $0.intersects(box) } })
            else { return rect }
        context.fill(Path(roundedRect: caption, cornerRadius: 2), with: .color(.white.opacity(0.94)))
        context.draw(text, at: CGPoint(x: caption.midX, y: caption.midY))
        return caption.union(rect)
    }

    // Point the diamond at the return from outside the footprint, where it won't cover the measured line.
    private func drawRescanDiamond(at anchor: CGPoint, center: CGPoint, in context: GraphicsContext) -> CGRect {
        let dx = anchor.x - center.x, dy = anchor.y - center.y
        let distance = hypot(dx, dy)
        let direction = distance > 0 ? CGPoint(x: dx / distance, y: dy / distance) : CGPoint(x: 0, y: -1)
        let point = Self.shift(anchor, by: direction, times: 10)
        let rect = CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)
        let diamond = Self.path([CGPoint(x: point.x, y: rect.minY), CGPoint(x: rect.maxX, y: point.y),
                                 CGPoint(x: point.x, y: rect.maxY), CGPoint(x: rect.minX, y: point.y)], closed: true)
        context.stroke(Self.path([anchor, point]), with: .color(Self.rescanInk), lineWidth: 1)
        context.fill(diamond, with: .color(.white))
        context.stroke(diamond, with: .color(Self.rescanInk), lineWidth: 1.6)
        return rect.insetBy(dx: -1, dy: -1)
    }

    private func drawSymbol(_ mark: PlanMark, in context: GraphicsContext) {
        let points = mark.points
        guard let a = points.first, let b = points.last, points.count >= 2 else { return }
        let normal = Self.normal(from: a, to: b)
        let color = mark.feature.kind == .window ? Self.window : Self.ink
        for end in [a, b] {
            let jamb = [Self.shift(end, by: normal, times: -4), Self.shift(end, by: normal, times: 4)]
            context.stroke(Self.path(jamb), with: .color(color), lineWidth: 1.15)
        }
        switch mark.feature.kind {
        case .window:
            for offset: CGFloat in [-1.7, 1.7] {
                let rail = points.indices.map { index in
                    let before = points[max(0, index - 1)]
                    let after = points[min(points.count - 1, index + 1)]
                    return Self.shift(points[index], by: Self.normal(from: before, to: after), times: offset)
                }
                context.stroke(Self.path(rail), with: .color(color), lineWidth: 0.95)
            }
        case .door:
            context.stroke(Self.path(points), with: .color(color), lineWidth: 1.05)
            if let swing = mark.feature.doorSwing, let sector = swing.sector([a, b]), let end = sector.arc.last {
                context.stroke(Self.path([sector.hinge, end]), with: .color(color), lineWidth: 1.2)
                context.stroke(Self.path(sector.arc), with: .color(Self.detail),
                               style: StrokeStyle(lineWidth: 0.85, dash: [2, 2]))
            }
        case .opening:
            context.stroke(Self.path(points), with: .color(Self.detail), style: StrokeStyle(lineWidth: 0.8, dash: [3, 3]))
        case .wall, .object:
            break
        }
    }

    private func drawScale(in context: GraphicsContext, bounds: CGRect, scale: CGFloat) {
        guard scale > 0, scale.isFinite else { return }
        let target = min(85, bounds.width * 0.28) / scale
        let power = pow(10, floor(log10(target)))
        let scaled = target / power
        let meters = (scaled >= 5 ? 5 : scaled >= 2 ? 2 : 1) * power
        let x: CGFloat = 12
        let y = bounds.maxY - 8
        let end = x + meters * scale
        let scaleLine = [CGPoint(x: x, y: y - 3), CGPoint(x: x, y: y),
                         CGPoint(x: end, y: y), CGPoint(x: end, y: y - 3)]
        context.stroke(Self.path(scaleLine), with: .color(Self.ink), lineWidth: 0.9)
        let label = Text(FloorPlan.metric(meters, digits: meters >= 1 ? 0 : 2))
            .font(.system(size: 9, weight: .medium, design: .monospaced)).foregroundStyle(Self.ink)
        context.draw(label, at: CGPoint(x: end + 5, y: y - 1), anchor: .leading)
        if bounds.width > 205, !geometry.footprint.isEmpty, mapFrame == nil || !measuredFloors.isEmpty {
            let state = geometry.floorIsInferred ? "Inferred floor" : "Scanned floor"
            context.draw(Text(state).font(.system(size: 9)).foregroundStyle(Self.detail),
                         at: CGPoint(x: bounds.maxX - 12, y: y - 1), anchor: .trailing)
        }
    }

    private static func normal(from a: CGPoint, to b: CGPoint) -> CGPoint {
        let length = RoomGeometry.distance(a, b)
        guard length > 0 else { return CGPoint(x: 0, y: 1) }
        return CGPoint(x: (a.y - b.y) / length, y: (b.x - a.x) / length)
    }

    private static func shift(_ point: CGPoint, by vector: CGPoint, times distance: CGFloat) -> CGPoint {
        CGPoint(x: point.x + vector.x * distance, y: point.y + vector.y * distance)
    }

    private func drawLabels(_ marks: [PlanMark], in context: GraphicsContext, bounds: CGRect, center: CGPoint,
                            reserved: [CGRect]) -> Int {
        typealias Segment = (a: CGPoint, b: CGPoint)
        let geometry = marks.flatMap { mark -> [Segment] in
            var segments = zip(mark.points, mark.points.dropFirst()).map { (a: $0.0, b: $0.1) }
            if mark.feature.kind == .object, let a = mark.points.last, let b = mark.points.first {
                segments.append((a, b))
            }
            if let a = mark.points.first, let b = mark.points.last,
               let sector = mark.feature.doorSwing?.sector([a, b]), let end = sector.arc.last {
                segments.append((sector.hinge, end))
                segments += zip(sector.arc, sector.arc.dropFirst()).map { (a: $0.0, b: $0.1) }
            }
            return segments
        }
        var occupied = reserved + [CGRect(x: bounds.maxX - 110, y: bounds.maxY - 12, width: 110, height: 12)]
        var leaders: [Segment] = []
        var omitted = 0
        let walls = marks.filter { $0.feature.kind == .wall }
        let ordered = walls.filter { rescanWallIDs.contains($0.id) } + walls.filter { !rescanWallIDs.contains($0.id) }
            + marks.filter { $0.feature.kind != .wall && $0.feature.kind != .object }
            + marks.filter { $0.feature.kind == .object }
        for mark in ordered {
            guard let a = mark.points.first, let b = mark.points.last else { continue }
            let isObject = mark.feature.kind == .object
            let font: Font = isObject ? .system(size: 9) : .system(size: 10, weight: .semibold, design: .monospaced)
            let text: String
            if mark.feature.kind == .wall && rescanWallIDs.contains(mark.id) { text = "\(mark.id) · Rescan" }
            else if isObject { text = mark.feature.displayLabel }
            else if mark.feature.verifiedFixture == .closet { text = "\(mark.id) · Closet · \(FloorPlan.metric(mark.width))" }
            else { text = "\(mark.id) · \(FloorPlan.metric(mark.width))" }
            let isRescanWall = mark.feature.kind == .wall && rescanWallIDs.contains(mark.id)
            let textColor = isRescanWall ? Self.rescanInk : (isObject ? Self.detail : (mark.feature.kind == .window ? Self.window : Self.ink))
            let resolved = context.resolve(Text(text).font(font).foregroundStyle(textColor))
            let measure = resolved.measure(in: bounds.size)
            let anchor: CGPoint
            var candidates: [CGPoint] = []
            if isObject {
                let count = CGFloat(mark.points.count)
                let sum = mark.points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
                anchor = CGPoint(x: sum.x / count, y: sum.y / count)
                candidates.append(anchor)
            } else {
                anchor = RoomGeometry.midpoint(of: mark.points)
                let normal = Self.normal(from: a, to: b)
                let tangent = CGPoint(x: normal.y, y: -normal.x)
                let outside: CGFloat = (anchor.x - center.x) * normal.x + (anchor.y - center.y) * normal.y >= 0 ? 1 : -1
                let clearance = abs(normal.x) * measure.width / 2 + abs(normal.y) * measure.height / 2
                for distance: CGFloat in [9, 18, 30, 48] {
                    for side in [outside, -outside] {
                        let offset = Self.shift(anchor, by: normal, times: (clearance + distance) * side)
                        candidates.append(offset)
                        candidates.append(Self.shift(offset, by: tangent, times: 25))
                        candidates.append(Self.shift(offset, by: tangent, times: -25))
                    }
                }
            }
            let overflows = measure.width >= bounds.width - 8 || measure.height >= bounds.height - 6
            var placed = false
            if !overflows {
                for point in candidates {
                    let rect = CGRect(x: point.x - measure.width / 2 - 3, y: point.y - measure.height / 2 - 2,
                                      width: measure.width + 6, height: measure.height + 4)
                    guard bounds.contains(rect), !occupied.contains(where: { $0.intersects(rect) }),
                          !geometry.contains(where: { Self.segment($0, intersects: rect) }),
                          !leaders.contains(where: { Self.segment($0, intersects: rect) }) else { continue }
                    if !isObject {
                        let end = CGPoint(x: max(rect.minX, min(rect.maxX, anchor.x)),
                                          y: max(rect.minY, min(rect.maxY, anchor.y)))
                        let leader = (a: anchor, b: end)
                        guard !occupied.contains(where: { Self.segment(leader, intersects: $0) }) else { continue }
                        context.stroke(Self.path([anchor, end]), with: .color(textColor.opacity(0.62)), lineWidth: 0.6)
                        leaders.append(leader)
                    }
                    context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(.white.opacity(0.93)))
                    context.draw(resolved, at: point)
                    occupied.append(rect.insetBy(dx: -2, dy: -2))
                    placed = true
                    break
                }
            }
            if !placed && !isObject { omitted += 1 }
        }
        return omitted
    }

    private static func segment(_ segment: (a: CGPoint, b: CGPoint), intersects rect: CGRect) -> Bool {
        let dx = segment.b.x - segment.a.x
        let dy = segment.b.y - segment.a.y
        var lower: CGFloat = 0
        var upper: CGFloat = 1
        for (origin, delta, minimum, maximum) in [(segment.a.x, dx, rect.minX, rect.maxX),
                                                   (segment.a.y, dy, rect.minY, rect.maxY)] {
            if delta == 0 {
                if origin < minimum || origin > maximum { return false }
            } else {
                let first = (minimum - origin) / delta
                let last = (maximum - origin) / delta
                lower = max(lower, min(first, last))
                upper = min(upper, max(first, last))
                if lower > upper { return false }
            }
        }
        return true
    }
}

@MainActor
func writeFloorPDF(_ plan: FloorPlan, to url: URL) throws {
    try writeFloorPDF(plan, to: url, showFurniture: true)
}

@MainActor
func writeFloorPDF(_ plan: FloorPlan, to url: URL, showFurniture: Bool, edited: Bool = false,
                   rescanWallIDs: Set<String> = [], alignmentNote: String? = nil) throws {
    let section = PlanPDFSection(plan: plan)
    try writePlanPDF([section], to: url, showFurniture: showFurniture, edited: edited, rescanWallIDs: rescanWallIDs, alignmentNote: alignmentNote)
}

struct PlanPDFSection {
    let plan: FloorPlan
    var levelTitle: String?
    var detail: String?
    var stairs: [PlanStairSymbol] = []
    var mapFrame: PlanMapFrame?
}

@MainActor
func writePlanPDF(_ sections: [PlanPDFSection], to url: URL, showFurniture: Bool, edited: Bool,
                  rescanWallIDs: Set<String>, alignmentNote: String? = nil) throws {
    try UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 792, height: 612)).writePDF(to: url) { pdf in
        var page = 0
        for section in sections {
            drawPlanPDFSection(section, in: pdf, page: &page, showFurniture: showFurniture, edited: edited,
                               rescanWallIDs: rescanWallIDs, alignmentNote: alignmentNote)
        }
    }
}

@MainActor
private func drawPlanPDFSection(_ section: PlanPDFSection, in pdf: UIGraphicsPDFRendererContext, page: inout Int,
                                showFurniture: Bool, edited: Bool, rescanWallIDs: Set<String>, alignmentNote: String?) {
    let plan = section.plan
    let marks = PlanMark.marks(for: plan).filter { $0.feature.kind != .object }
    let inventory = PlanMark.inventory(for: plan, includeObjects: showFurniture)
    let drawingTop: CGFloat = (section.detail == nil ? 73 : 89) + (alignmentNote == nil ? 0 : 16)
    let drawingRect = CGRect(x: 28, y: drawingTop, width: 736, height: 538 - drawingTop)
    let flagged = marks.filter { $0.feature.kind == .wall && rescanWallIDs.contains($0.id) }.map(\.id)
    let drawing = FloorDrawing(plan: plan, showFurniture: showFurniture, dimensionOverflowNote: "See measurement pages",
                               rescanWallIDs: rescanWallIDs, stairs: section.stairs, mapFrame: section.mapFrame)
        .frame(width: drawingRect.width, height: drawingRect.height)
    let renderer = ImageRenderer(content: drawing)
    let ink = UIColor(red: 0.13, green: 0.19, blue: 0.24, alpha: 1)
    let detail = UIColor(red: 0.28, green: 0.36, blue: 0.41, alpha: 1)
    let line = UIColor(red: 0.82, green: 0.86, blue: 0.89, alpha: 1)
    func text(_ value: String, x: CGFloat, y: CGFloat, size: CGFloat, weight: UIFont.Weight = .regular,
              color: UIColor? = nil) {
        (value as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [
            .font: UIFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color ?? ink
        ])
    }
    let geometry = plan.roomGeometry
    let height = if let base = geometry.floorY, let top = geometry.ceilingY {
        "Estimated ceiling height \(FloorPlan.metric(CGFloat(top - base)))"
    } else {
        "Ceiling height unavailable"
    }
    let footer = showFurniture ? "Dashed furniture outlines indicate low confidence." : nil
    func rule(x: CGFloat, y: CGFloat, width: CGFloat) {
        line.setFill()
        UIBezierPath(rect: CGRect(x: x, y: y, width: width, height: 0.5)).fill()
    }
    func measurementRows(_ marks: ArraySlice<PlanMark>, x: CGFloat, y: CGFloat, width: CGFloat) {
        let lengthX = x + width * 0.58
        let heightX = x + width * 0.81
        text("Feature", x: x, y: y, size: 9, weight: .semibold)
        text("Length", x: lengthX, y: y, size: 9, weight: .semibold)
        text("Height", x: heightX, y: y, size: 9, weight: .semibold)
        for (row, mark) in marks.enumerated() {
            let y = y + CGFloat(18 + row * 18)
            rule(x: x, y: y - 3, width: width)
            let needsRescan = mark.feature.kind == .wall && rescanWallIDs.contains(mark.id)
            let feature = "\(mark.id)  \(mark.feature.kind.rawValue.capitalized)"
            text(needsRescan ? "\(feature)  ·  Rescan" : feature, x: x, y: y, size: 9)
            text(needsRescan ? "Verify" : FloorPlan.metric(mark.width), x: lengthX, y: y, size: 9)
            let featureHeight: String
            if let top = mark.feature.topY, let bottom = mark.feature.bottomY,
               top.isFinite, bottom.isFinite, top > bottom {
                featureHeight = FloorPlan.metric(CGFloat(top - bottom))
            } else {
                featureHeight = "—"
            }
            text(featureHeight, x: heightX, y: y, size: 9)
        }
    }
    func beginPage(_ heading: String, number: inout Int) {
        pdf.beginPage()
        number += 1
        let title = section.levelTitle.map { "\($0) · \(heading)" } ?? heading
        text(title, x: 36, y: 28, size: 25, weight: .semibold)
        text(String(number), x: 746, y: 576, size: 9, color: detail)
    }
    beginPage(edited ? "Edited room floor plan" : "Room floor plan", number: &page)
    let basis = edited ? "Plan includes manual corrections in meters" : "Scan estimates in meters"
    if let status = section.detail { text(status, x: 37, y: 59, size: 10, weight: .semibold) }
    text("\(basis)  ·  \(height)", x: 37, y: section.detail == nil ? 59 : 75, size: 10, color: detail)
    if let alignmentNote { text(alignmentNote, x: 37, y: drawingTop - 14, size: 10, color: detail) }
    renderer.render { _, draw in
        let context = pdf.cgContext
        context.saveGState()
        context.translateBy(x: drawingRect.minX, y: drawingRect.maxY)
        context.scaleBy(x: 1, y: -1)
        draw(context)
        context.restoreGState()
    }
    rule(x: 36, y: 551, width: 720)
    text("Walls: thick line   •   Door: thin leaf   •   Opening: dashed gap   •   Window: double line",
         x: 36, y: 560, size: 10, color: detail)
    var key = [String]()
    if !section.stairs.isEmpty {
        let labels = Set(section.stairs.map(\.label)).sorted().joined(separator: ", ")
        key.append("\(labels) (teal crossbars).")
    }
    if let footer { key.append(footer) }
    text(key.joined(separator: "  "), x: 36, y: 576, size: 9, color: detail)
    if !flagged.isEmpty {
        let listed = flagged.prefix(8).joined(separator: ", ")
        let more = flagged.count > 8 ? " and \(flagged.count - 8) more (see measurements)" : ""
        text("Rescan \(listed)\(more). Striped walls need another pass. A diamond marks a short segment.",
             x: 36, y: 591, size: 9, weight: .semibold)
    }
    let rowsPerPage = 24
    for start in stride(from: 0, to: marks.count, by: rowsPerPage) {
        beginPage(edited ? "Edited plan measurements" : "Scan measurements", number: &page)
        text("Lengths follow the feature in plan. Heights use the observed vertical span.", x: 37, y: 62, size: 10, color: detail)
        measurementRows(marks[start..<min(start + rowsPerPage, marks.count)], x: 37, y: 94, width: 600)
    }
    for start in stride(from: 0, to: inventory.count, by: rowsPerPage) {
        beginPage("Fixtures and furnishings", number: &page)
        if inventory.contains(where: { $0.feature.doorSwing != nil }) {
            text("Door arcs show a nominal 90° swing. Radius is estimated from the opening width.",
                 x: 37, y: 62, size: 10, color: detail)
        }
        text("ID", x: 37, y: 92, size: 9, weight: .semibold)
        text("Feature", x: 102, y: 92, size: 9, weight: .semibold)
        text("Source", x: 300, y: 92, size: 9, weight: .semibold)
        for (offset, mark) in inventory[start..<min(start + rowsPerPage, inventory.count)].enumerated() {
            let y = CGFloat(112 + offset * 18)
            rule(x: 37, y: y - 3, width: 710)
            text(mark.id, x: 37, y: y, size: 9)
            text(mark.inventoryLabel, x: 102, y: y, size: 9)
            text(mark.inventorySource, x: 300, y: y, size: 9)
            if mark.feature.doorSwing != nil {
                text("Radius ≈ \(FloorPlan.metric(mark.width))", x: 601, y: y, size: 9)
            }
        }
    }
}
