import CryptoKit
import Foundation
import SwiftUI

struct PlanFeatureEdit: Codable, Equatable {
    var translation: CGPoint = .zero
    var startOffset: CGPoint = .zero
    var endOffset: CGPoint = .zero
    var isHidden = false
    var verifiedFixture: FloorPlan.Fixture?
    var doorSwing: FloorPlan.DoorSwing?

    var isUnchanged: Bool { self == Self() }

    fileprivate func apply(to feature: FloorPlan.Feature) throws -> FloorPlan.Feature {
        let movesEndpoint = startOffset != .zero || endOffset != .zero
        guard [translation, startOffset, endOffset].allSatisfy(RoomGeometry.isFinite),
              !movesEndpoint || feature.kind == .wall,
              verifiedFixture == nil || feature.kind == .object || (feature.kind == .door && verifiedFixture == .closet),
              doorSwing == nil || (feature.kind == .door && doorSwing?.sector(feature.outline) != nil)
        else { throw PlanEditError.invalidEdit }
        var annotated = feature
        if let verifiedFixture { annotated.verifiedFixture = verifiedFixture }
        if let doorSwing { annotated.doorSwing = doorSwing }
        guard movesEndpoint || translation != .zero else { return annotated }

        let outline = feature.outline
        let length = RoomGeometry.length(of: outline)
        guard length.isFinite, length >= 0.01 else { throw PlanEditError.invalidEdit }
        var distance: CGFloat = 0
        let moved = outline.indices.map { index in
            if index > 0 { distance += RoomGeometry.distance(outline[index - 1], outline[index]) }
            let fraction = movesEndpoint ? distance / length : 0
            return CGPoint(
                x: outline[index].x + translation.x + (1 - fraction) * startOffset.x + fraction * endOffset.x,
                y: outline[index].y + translation.y + (1 - fraction) * startOffset.y + fraction * endOffset.y
            )
        }
        let movedLength = RoomGeometry.length(of: moved)
        guard moved.allSatisfy(RoomGeometry.isFinite), movedLength.isFinite, movedLength >= 0.01 else {
            throw PlanEditError.invalidEdit
        }
        var result = FloorPlan.Feature(outline: moved, label: feature.label, kind: feature.kind,
                                       bottomY: feature.bottomY, topY: feature.topY,
                                       identifier: feature.identifier, parentIdentifier: feature.parentIdentifier,
                                       wallTopIsLevel: feature.wallTopIsLevel)
        result.verifiedFixture = annotated.verifiedFixture
        result.doorSwing = annotated.doorSwing
        result.recoveredStorage = feature.recoveredStorage
        return result
    }
}

struct PlanEditSnapshot {
    let effectivePlan: FloorPlan
    let changeToken: String
    let problem: String?
    fileprivate let changes: [String: PlanFeatureEdit]

    var hasEdits: Bool { !changes.isEmpty }
}

private enum PlanEditError: LocalizedError {
    case unsupportedVersion, wrongOriginal, invalidEdit, unreadable, stale, writeFailed

    var errorDescription: String? {
        switch self {
        case .unsupportedVersion: "Saved corrections use an unsupported format. Open the scan with a compatible app version."
        case .wrongOriginal: "Saved corrections belong to a different copy of the original floor plan."
        case .invalidEdit: "A correction would create invalid geometry or refers to a missing feature."
        case .unreadable: "Saved corrections could not be read. The captured plan is shown."
        case .stale: "Saved corrections changed while this editor was open. Cancel and reopen the editor to load them."
        case .writeFailed: "Corrections could not be saved. Your draft is still open. Try saving again."
        }
    }
}

private struct PlanEditFeature: Identifiable {
    let id: String
    let referenceID: String?
    let feature: FloorPlan.Feature

    var name: String {
        let detail = feature.kind == .object ? feature.displayLabel : feature.kind.rawValue.capitalized
        return referenceID.map { "\($0) · \(detail)" } ?? detail
    }
}

enum PlanEditStore {
    private struct Version: Decodable { let version: Int }

    private struct Document: Codable {
        let version: Int
        let source: String
        let revision: UUID
        let changes: [String: PlanFeatureEdit]
    }

    private struct Original: Encodable {
        let features: [FloorPlan.Feature]
        let floorPolygons: [FloorPlan.FloorPolygon]
    }

    static func sidecarURL(in directory: URL) -> URL {
        directory.appending(path: "FloorPlanEdits.json")
    }

    static func load(original: FloorPlan, directory: URL) -> PlanEditSnapshot {
        let data: Data
        do {
            data = try Data(contentsOf: sidecarURL(in: directory))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return PlanEditSnapshot(effectivePlan: original, changeToken: "original", problem: nil, changes: [:])
        } catch {
            return blocked(original, token: "unavailable", error: PlanEditError.unreadable)
        }
        let token = digest(data)
        do {
            let decoder = JSONDecoder()
            guard try [1, 2].contains(decoder.decode(Version.self, from: data).version) else {
                throw PlanEditError.unsupportedVersion
            }
            let document = try decoder.decode(Document.self, from: data)
            guard document.source == (try fingerprint(original)) else { throw PlanEditError.wrongOriginal }
            return try snapshot(original, token: token, changes: document.changes)
        } catch {
            return blocked(original, token: token, error: (error as? PlanEditError) ?? .unreadable)
        }
    }

    // Serialize the compare-and-write operation across editor instances in this app.
    @MainActor static func save(original: FloorPlan, directory: URL, expectedToken: String,
                                changes: [String: PlanFeatureEdit]) throws -> PlanEditSnapshot {
        let current = load(original: original, directory: directory)
        guard current.problem == nil, current.changeToken == expectedToken else { throw PlanEditError.stale }
        let changes = changes.filter { !$0.value.isUnchanged }
        guard changes != current.changes else { return current }

        let annotated = changes.values.contains { $0.verifiedFixture != nil || $0.doorSwing != nil }
        let document = Document(version: annotated ? 2 : 1, source: try fingerprint(original), revision: UUID(), changes: changes)
        let data = try encoder().encode(document)
        let result = try snapshot(original, token: digest(data), changes: changes)
        do {
            try data.write(to: sidecarURL(in: directory), options: .atomic)
        } catch {
            throw PlanEditError.writeFailed
        }
        return result
    }

    fileprivate static func editableFeatures(in original: FloorPlan) -> [PlanEditFeature] {
        let counts = Dictionary(grouping: original.features.compactMap(\.identifier), by: { $0 })
        let referenceIDs = original.referenceIDs
        return original.features.enumerated().map { index, feature in
            let uniqueID = feature.identifier.flatMap { identifier in
                counts[identifier]?.count == 1 ? identifier.uuidString : nil
            }
            // Legacy and duplicate detections are bound to their ordinal in the fingerprinted original.
            return PlanEditFeature(id: uniqueID ?? "feature-\(index)",
                                   referenceID: referenceIDs[index], feature: feature)
        }
    }

    private static func snapshot(_ original: FloorPlan, token: String,
                                 changes: [String: PlanFeatureEdit]) throws -> PlanEditSnapshot {
        let changes = changes.filter { !$0.value.isUnchanged }
        guard !changes.isEmpty else {
            return PlanEditSnapshot(effectivePlan: original, changeToken: token, problem: nil, changes: [:])
        }
        let entries = editableFeatures(in: original)
        guard Set(changes.keys).isSubset(of: Set(entries.map(\.id))) else { throw PlanEditError.invalidEdit }
        var features: [FloorPlan.Feature] = []
        var referenceIDs: [String?] = []
        for entry in entries {
            let edit = changes[entry.id] ?? PlanFeatureEdit()
            let feature = try edit.apply(to: entry.feature)
            if !edit.isHidden {
                features.append(feature)
                referenceIDs.append(entry.referenceID)
            }
        }
        let plan = FloorPlan(features: features, floorPolygons: original.floorPolygons, referenceIDs: referenceIDs)
        return PlanEditSnapshot(effectivePlan: plan, changeToken: token, problem: nil, changes: changes)
    }

    private static func blocked(_ original: FloorPlan, token: String, error: PlanEditError) -> PlanEditSnapshot {
        PlanEditSnapshot(effectivePlan: original, changeToken: token, problem: error.localizedDescription, changes: [:])
    }

    private static func fingerprint(_ plan: FloorPlan) throws -> String {
        try digest(encoder().encode(Original(features: plan.features, floorPolygons: plan.floorPolygons)))
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

@MainActor struct PlanEditor: View {
    fileprivate enum MoveTarget: String, CaseIterable {
        case whole = "Whole feature"
        case start = "Start endpoint"
        case end = "End endpoint"
    }

    @Environment(\.dismiss) private var dismiss
    @State private var baseline: PlanEditSnapshot
    @State private var changes: [String: PlanFeatureEdit]
    @State private var selectedID: String?
    @State private var moveTarget = MoveTarget.whole
    @State private var step = 5
    @State private var message: String?
    @State private var confirmDiscard = false
    @State private var confirmReset = false
    @State private var showCapture = false
    @GestureState private var drag: HandleDrag?

    private struct HandleDrag {
        let target: MoveTarget
        let delta: CGPoint
    }

    private let original: FloorPlan
    private let directory: URL
    private let features: [PlanEditFeature]
    private let onSave: (PlanEditSnapshot) -> Void

    init(original: FloorPlan, directory: URL, onSave: @escaping (PlanEditSnapshot) -> Void) {
        self.original = original
        self.directory = directory
        self.onSave = onSave
        let baseline = PlanEditStore.load(original: original, directory: directory)
        _baseline = State(initialValue: baseline)
        let entries = PlanEditStore.editableFeatures(in: original)
        features = entries
        _changes = State(initialValue: baseline.changes)
        _selectedID = State(initialValue: entries.first(where: {
            $0.feature.kind == .wall && $0.feature.drawableLength != nil && baseline.changes[$0.id]?.isHidden != true
        })?.id)
    }

    private var isDirty: Bool { changes != baseline.changes }
    private var selected: PlanEditFeature? { features.first { $0.id == selectedID } }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Plan version", selection: $showCapture) {
                        Text("Editing").tag(false)
                        Text("Captured").tag(true)
                    }
                    .pickerStyle(.segmented)
                    preview
                        .frame(height: 285)
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                } footer: {
                    Text(showCapture ? "Original measurements from this scan." : "Tap a wall, then drag an endpoint or use the arrows below.")
                }
                if let problem = baseline.problem {
                    Section { Text(problem).foregroundStyle(.secondary) }
                }
                if let selected, baseline.problem == nil, !showCapture {
                    controls(for: selected)
                }
                if !showCapture {
                    Section("Detected features") {
                        ForEach(features) { entry in
                            Button { select(entry.id) } label: {
                                HStack {
                                    if let fixture = changes[entry.id]?.verifiedFixture {
                                        Text("\(entry.referenceID ?? "") · \(entry.feature.kind == .door ? "Closet entrance" : fixture.rawValue)")
                                    } else {
                                        Text(entry.name)
                                    }
                                    Spacer()
                                    if changes[entry.id]?.isHidden == true {
                                        Text("Hidden").foregroundStyle(.secondary)
                                    }
                                    if selectedID == entry.id {
                                        Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selectedID == entry.id ? .isSelected : [])
                            .disabled(baseline.problem != nil)
                        }
                        if features.isEmpty { Text("This plan has no detected features.").foregroundStyle(.secondary) }
                    }
                }
                if !showCapture && !changes.isEmpty && baseline.problem == nil {
                    Section {
                        Button("Reset to captured plan", role: .destructive) { confirmReset = true }
                    }
                }
            }
            .navigationTitle("Floor plan")
            .safeAreaInset(edge: .bottom) {
                Button(action: save) { Text("Save edits").font(.headline).frame(maxWidth: .infinity, minHeight: 36) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!isDirty || baseline.problem != nil)
                    .padding(.horizontal).padding(.vertical, 6)
                    .background(.bar)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if isDirty { confirmDiscard = true } else { dismiss() }
                    }
                }
            }
            .alert("Floor plan corrections", isPresented: Binding(
                get: { message != nil }, set: { if !$0 { message = nil } }
            )) {
                Button("OK", role: .cancel) { message = nil }
            } message: {
                Text(message ?? "")
            }
            .confirmationDialog("Discard unsaved corrections?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Discard changes", role: .destructive) { dismiss() }
                Button("Keep editing", role: .cancel) {}
            }
            .confirmationDialog("Reset all corrections?", isPresented: $confirmReset, titleVisibility: .visible) {
                Button("Reset to captured plan", role: .destructive) { changes.removeAll() }
            } message: {
                Text("Tap Save edits to keep the reset.")
            }
        }
        .interactiveDismissDisabled(isDirty)
    }

    private var preview: some View {
        GeometryReader { geometry in
            let outlines = features.compactMap { entry -> PlanEditorOutline? in
                let edit = showCapture ? PlanFeatureEdit() : (changes[entry.id] ?? PlanFeatureEdit())
                guard !edit.isHidden, let corrected = try? edit.apply(to: entry.feature) else { return nil }
                return PlanEditorOutline(id: entry.id, kind: corrected.kind, points: corrected.outline,
                                         doorSwing: corrected.doorSwing)
            }
            let draft = drag.flatMap { motion in selected.flatMap { entry in
                try? moving(entry, target: motion.target, delta: motion.delta).apply(to: entry.feature)
            } }
            let drawing = PlanEditorDrawing(outlines: outlines, original: original, size: geometry.size,
                                            movingID: selectedID, draft: draft)
            ZStack {
                Canvas { context, _ in
                    drawing.draw(in: context, selected: showCapture || baseline.problem != nil ? nil : selectedID,
                                 target: drag?.target ?? moveTarget)
                }
                .background(Color(uiColor: .secondarySystemGroupedBackground))
                .contentShape(Rectangle())
                .gesture(SpatialTapGesture().onEnded { tap in
                    guard !showCapture, baseline.problem == nil, let id = drawing.nearest(to: tap.location) else { return }
                    select(id)
                })
                .accessibilityLabel(showCapture ? "Captured floor plan" : "Editable floor plan")
                if !showCapture, baseline.problem == nil, let entry = selected, entry.feature.kind == .wall,
                   let points = drawing.outlines.first(where: { $0.id == entry.id })?.points,
                   let first = points.first, let last = points.last {
                    handle(.start, at: first, entry: entry, scale: drawing.scale)
                    handle(.end, at: last, entry: entry, scale: drawing.scale)
                }
            }
            .coordinateSpace(name: "EditPlan")
        }
    }

    private func handle(_ target: MoveTarget, at point: CGPoint, entry: PlanEditFeature, scale: CGFloat) -> some View {
        Button { moveTarget = target } label: { Color.clear.frame(width: 44, height: 44).contentShape(Circle()) }
            .buttonStyle(.plain)
            .accessibilityLabel(target.rawValue)
            .accessibilityHint("Select to move with the direction buttons")
            .accessibilityAddTraits(moveTarget == target ? .isSelected : [])
            .highPriorityGesture(DragGesture(minimumDistance: 3, coordinateSpace: .named("EditPlan"))
                .updating($drag) { value, state, _ in
                    state = HandleDrag(target: target, delta: CGPoint(x: value.translation.width / scale, y: value.translation.height / scale))
                }
                .onEnded { value in
                    moveTarget = target
                    let delta = CGPoint(x: value.translation.width / scale, y: value.translation.height / scale)
                    update(moving(entry, target: target, delta: delta), for: entry)
                })
            .position(point)
    }

    private func moving(_ entry: PlanEditFeature, target: MoveTarget, delta: CGPoint) -> PlanFeatureEdit {
        var edit = changes[entry.id] ?? PlanFeatureEdit()
        let key: WritableKeyPath<PlanFeatureEdit, CGPoint> = switch target {
        case .start: \.startOffset
        case .end: \.endOffset
        case .whole: \.translation
        }
        let original = edit[keyPath: key]
        edit[keyPath: key] = CGPoint(x: original.x + delta.x, y: original.y + delta.y)
        return edit
    }

    private func controls(for entry: PlanEditFeature) -> some View {
        let edit = changes[entry.id] ?? PlanFeatureEdit()
        return Section {
            HStack {
                Text(entry.name).font(.title3.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                if entry.feature.kind != .object, let corrected = try? edit.apply(to: entry.feature) {
                    Text(FloorPlan.metric(RoomGeometry.length(of: corrected.outline))).monospacedDigit()
                }
            }
            if !edit.isHidden {
                if entry.feature.kind == .object || entry.feature.kind == .door {
                    Picker("Verified type", selection: Binding(get: { edit.verifiedFixture }, set: { fixture in
                        var revised = edit
                        revised.verifiedFixture = fixture
                        update(revised, for: entry)
                    })) {
                        Text("Use scan label").tag(nil as FloorPlan.Fixture?)
                        if entry.feature.kind == .door {
                            Text("Closet entrance").tag(Optional(FloorPlan.Fixture.closet))
                        } else {
                            ForEach(FloorPlan.Fixture.allCases, id: \.self) { fixture in
                                Text(fixture.rawValue).tag(Optional(fixture))
                            }
                        }
                    }
                }
                if entry.feature.kind == .door && entry.feature.outline.count == 2 {
                    Picker("Verified swing", selection: Binding(get: { edit.doorSwing }, set: { swing in
                        var revised = edit
                        revised.doorSwing = swing
                        update(revised, for: entry)
                    })) {
                        Text("Unspecified").tag(nil as FloorPlan.DoorSwing?)
                        ForEach(FloorPlan.DoorSwing.allCases, id: \.self) { swing in
                            Text(swing.title).tag(Optional(swing))
                        }
                    }
                    Text("Check the hinge against A and B on the map. The 90° arc uses the opening width as the estimated radius of a single leaf.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if entry.feature.kind == .wall {
                    Picker("Move", selection: $moveTarget) {
                        ForEach(MoveTarget.allCases, id: \.self) { target in Text(target.rawValue).tag(target) }
                    }
                }
                Picker("Nudge distance", selection: $step) {
                    ForEach([1, 5, 20], id: \.self) { amount in Text("\(amount) cm").tag(amount) }
                }
                .pickerStyle(.segmented)
                HStack(spacing: 8) {
                    arrow("left", x: -1, z: 0, entry: entry)
                    arrow("up", x: 0, z: -1, entry: entry)
                    arrow("down", x: 0, z: 1, entry: entry)
                    arrow("right", x: 1, z: 0, entry: entry)
                }
                .buttonStyle(.bordered)
            }
            Toggle("Hide feature", isOn: Binding(get: { edit.isHidden }, set: { hidden in
                var updated = edit
                updated.isHidden = hidden
                update(updated, for: entry)
            }))
            if !edit.isUnchanged {
                Button("Restore captured feature") { changes.removeValue(forKey: entry.id) }
            }
        }
    }

    private func arrow(_ direction: String, x: CGFloat, z: CGFloat, entry: PlanEditFeature) -> some View {
        Button {
            var edit = changes[entry.id] ?? PlanFeatureEdit()
            switch moveTarget {
            case .whole: edit.translation = nudged(edit.translation, x: x, z: z)
            case .start: edit.startOffset = nudged(edit.startOffset, x: x, z: z)
            case .end: edit.endOffset = nudged(edit.endOffset, x: x, z: z)
            }
            update(edit, for: entry)
        } label: {
            Image(systemName: "arrow.\(direction)").frame(maxWidth: .infinity, minHeight: 36)
        }
        .accessibilityLabel("Move \(direction) \(step) centimeters")
    }

    private func nudged(_ point: CGPoint, x: CGFloat, z: CGFloat) -> CGPoint {
        CGPoint(x: ((point.x * 100).rounded() + x * CGFloat(step)) / 100,
                y: ((point.y * 100).rounded() + z * CGFloat(step)) / 100)
    }

    private func select(_ id: String) {
        guard id != selectedID else { return }
        selectedID = id
        moveTarget = .whole
    }

    private func update(_ edit: PlanFeatureEdit, for entry: PlanEditFeature) {
        do {
            _ = try edit.apply(to: entry.feature)
            changes[entry.id] = edit.isUnchanged ? nil : edit
        } catch {
            message = error.localizedDescription
        }
    }

    private func save() {
        do {
            let result = try PlanEditStore.save(original: original, directory: directory,
                                                expectedToken: baseline.changeToken, changes: changes)
            onSave(result)
            dismiss()
        } catch {
            message = error.localizedDescription
        }
    }
}


private struct PlanEditorOutline {
    let id: String
    let kind: FloorPlan.Kind
    let points: [CGPoint]
    let doorSwing: FloorPlan.DoorSwing?

    var closes: Bool { kind == .object }
    var color: Color {
        switch kind {
        case .wall: .primary
        case .door: .orange
        case .opening: .purple
        case .window: .blue
        case .object: .secondary
        }
    }
}

private extension PlanEditor {
    struct PlanEditorDrawing {
        let outlines: [PlanEditorOutline]
        let scale: CGFloat
        let floors: [[CGPoint]]

        init(outlines: [PlanEditorOutline], original: FloorPlan, size: CGSize, movingID: String?, draft: FloorPlan.Feature?) {
            let valid = outlines.filter { $0.points.count >= 2 && $0.points.allSatisfy(RoomGeometry.isFinite) }
            let originalPoints = original.features.flatMap(\.outline).filter(RoomGeometry.isFinite)
            let floors = original.floorPolygons.map(\.outline).filter { $0.count >= 3 && $0.allSatisfy(RoomGeometry.isFinite) }
            let points = originalPoints + valid.flatMap(\.points) + floors.flatMap { $0 }
            guard let minX = points.map(\.x).min(), let maxX = points.map(\.x).max(),
                  let minY = points.map(\.y).min(), let maxY = points.map(\.y).max() else {
                self.outlines = []
                self.scale = 1
                self.floors = []
                return
            }
            let width = max(1, maxX - minX)
            let height = max(1, maxY - minY)
            guard width.isFinite, height.isFinite else {
                self.outlines = []
                self.scale = 1
                self.floors = []
                return
            }
            let scale = min(max(1, size.width - 44) / width, max(1, size.height - 44) / height)
            let left = (size.width - (maxX - minX) * scale) / 2
            let top = (size.height - (maxY - minY) * scale) / 2
            self.scale = scale
            func screen(_ point: CGPoint) -> CGPoint {
                CGPoint(x: left + (point.x - minX) * scale, y: top + (point.y - minY) * scale)
            }
            self.floors = floors.map { $0.map(screen) }
            self.outlines = valid.map { outline in
                let points = outline.id == movingID ? (draft?.outline ?? outline.points) : outline.points
                return PlanEditorOutline(id: outline.id, kind: outline.kind, points: points.map(screen), doorSwing: outline.doorSwing)
            }
        }

        func draw(in context: GraphicsContext, selected: String?, target: MoveTarget) {
            for floor in floors {
                var path = Path()
                path.addLines(floor)
                path.closeSubpath()
                context.fill(path, with: .color(.secondary.opacity(0.08)))
            }
            for outline in outlines where outline.id != selected { draw(outline, in: context, active: false) }
            guard let active = outlines.first(where: { $0.id == selected }) else { return }
            draw(active, in: context, active: true)
            if active.kind == .door, active.points.count == 2 {
                for (label, point) in zip(["A", "B"], active.points) {
                    let text = Text(label).font(.system(size: 12, weight: .bold)).foregroundStyle(Color.primary)
                    let rect = CGRect(x: point.x - 8, y: point.y - 21, width: 16, height: 16)
                    context.fill(Path(ellipseIn: rect), with: .color(Color(uiColor: .systemBackground)))
                    context.draw(text, at: CGPoint(x: rect.midX, y: rect.midY))
                }
            }
            guard active.kind == .wall, let start = active.points.first, let end = active.points.last else { return }
            endpoint(start, active: target == .start, in: context)
            endpoint(end, active: target == .end, in: context)
        }

        func nearest(to point: CGPoint) -> String? {
            var best: String?
            var bestDistance: CGFloat = 22
            for outline in outlines {
                let ends = outline.closes ? Array(outline.points.dropFirst()) + outline.points.prefix(1) : Array(outline.points.dropFirst())
                for (start, end) in zip(outline.points, ends) {
                    let dx = end.x - start.x
                    let dy = end.y - start.y
                    let lengthSquared = dx * dx + dy * dy
                    let t = lengthSquared > 0 ? min(1, max(0, ((point.x - start.x) * dx + (point.y - start.y) * dy) / lengthSquared)) : 0
                    let distance = RoomGeometry.distance(point, CGPoint(x: start.x + dx * t, y: start.y + dy * t))
                    if distance <= bestDistance {
                        best = outline.id
                        bestDistance = distance
                    }
                }
            }
            return best
        }

        private func draw(_ outline: PlanEditorOutline, in context: GraphicsContext, active: Bool) {
            var path = Path()
            path.addLines(outline.points)
            if outline.closes { path.closeSubpath() }
            let color = active ? Color.accentColor : outline.color
            if outline.closes { context.fill(path, with: .color(color.opacity(0.12))) }
            if let sector = outline.doorSwing?.sector(outline.points), let end = sector.arc.last {
                var arc = Path()
                arc.addLines(sector.arc)
                context.stroke(arc, with: .color(color), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                path.move(to: sector.hinge)
                path.addLine(to: end)
            }
            let width: CGFloat = active ? 5 : (outline.kind == .wall ? 3 : 2)
            context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
        }

        private func endpoint(_ point: CGPoint, active: Bool, in context: GraphicsContext) {
            let radius: CGFloat = active ? 9 : 7
            let circle = Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: 2 * radius, height: 2 * radius))
            context.fill(circle, with: .color(active ? .accentColor : .white))
            context.stroke(circle, with: .color(.accentColor), lineWidth: 2.5)
        }
    }
}
