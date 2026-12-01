import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct DimensionFeature: Identifiable {
    let id: String
    let name: String
    let scanMeters: Double
    let outline: [CGPoint]
    let isWall: Bool

    var isCurved: Bool { outline.count > 2 }

    static func choices(in plan: FloorPlan?) -> [Self] {
        guard let plan else { return [] }
        return zip(plan.features, plan.referenceIDs).compactMap { feature, id in
            guard let id, feature.kind != .object, let width = feature.drawableLength else { return nil }
            return Self(id: id, name: "\(feature.kind.rawValue.capitalized) \(id)", scanMeters: Double(width),
                        outline: feature.outline, isWall: feature.kind == .wall)
        }
    }
}

enum DimensionInputUnit: String, CaseIterable, Identifiable {
    case meters = "m"
    case centimeters = "cm"
    case feetAndInches = "ft + in"

    var id: Self { self }

    func meters(primary: String, inches: String, locale: Locale) -> Double? {
        let distance: Double
        switch self {
        case .meters, .centimeters:
            guard let value = Self.decimal(primary, locale: locale) else { return nil }
            distance = self == .centimeters ? value / 100 : value
        case .feetAndInches:
            let feetText = primary.trimmingCharacters(in: .whitespacesAndNewlines)
            let inchesText = inches.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let feet = feetText.isEmpty ? 0 : Self.decimal(feetText, locale: locale),
                  let inchValue = inchesText.isEmpty ? 0 : Self.inches(inchesText, locale: locale),
                  feetText.isEmpty || inchesText.isEmpty || feet.rounded(.down) == feet else { return nil }
            // Accept total inches when the feet field is empty.
            guard feetText.isEmpty || inchValue < 12 else { return nil }
            distance = feet * 0.3048 + inchValue * 0.0254
        }
        return distance.isFinite && distance > 0 ? distance : nil
    }

    private static func inches(_ text: String, locale: Locale) -> Double? {
        guard text.contains("/") else { return decimal(text, locale: locale) }
        let parts = text.split(whereSeparator: \.isWhitespace)
        guard (1...2).contains(parts.count), let last = parts.last else { return nil }
        let fraction = last.split(separator: "/", omittingEmptySubsequences: false)
        guard fraction.count == 2,
              let numerator = decimal(String(fraction[0]), locale: locale),
              let denominator = decimal(String(fraction[1]), locale: locale),
              numerator.rounded(.down) == numerator, denominator.rounded(.down) == denominator,
              numerator < denominator else { return nil }
        let whole = parts.count == 1 ? 0 : decimal(String(parts[0]), locale: locale)
        guard let whole, whole.rounded(.down) == whole else { return nil }
        return whole + numerator / denominator
    }

    private static func decimal(_ text: String, locale: Locale) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.components(separatedBy: locale.decimalSeparator ?? ".")
        guard parts.count <= 2 else { return nil }
        let digits = parts.map { part in
            part.compactMap { character -> String? in
                guard character.unicodeScalars.count == 1,
                      character.unicodeScalars.first?.properties.generalCategory == .decimalNumber,
                      let value = character.wholeNumberValue else { return nil }
                return String(value)
            }.joined()
        }
        guard digits.map(\.count) == parts.map(\.count), digits.contains(where: { !$0.isEmpty }),
              let value = Double(digits.joined(separator: ".")), value.isFinite else { return nil }
        return value
    }
}

struct DimensionCheck: Codable, Equatable, Identifiable {
    enum Reference: String, Codable {
        case captured, aligned
        var title: String { self == .aligned ? "Alignment review" : "Original scan" }
    }
    var id = UUID()
    let featureID: String
    let featureName: String
    let scanMeters: Double
    let measuredMeters: Double
    let notes: String
    var reference: Reference? = nil

    var referenceTitle: String { reference?.title ?? "Plan source unrecorded" }

    static func baseline(for feature: DimensionFeature, aligned: Bool, editing: Self?) -> (meters: Double, reference: Reference?) {
        if let editing, editing.featureID == feature.id { return (editing.scanMeters, editing.reference) }
        return (feature.scanMeters, aligned ? .aligned : .captured)
    }

    var differenceMeters: Double { measuredMeters - scanMeters }

    static func csv(_ checks: [Self]) -> String {
        let header = "feature_id,feature,unit,scan_length,measured_length,measured_minus_scan,absolute_difference,notes,reference_plan"
        let rows = checks.map { check in
            [csvText(check.featureID), csvText(check.featureName), "m", String(check.scanMeters),
             String(check.measuredMeters), String(check.differenceMeters), String(abs(check.differenceMeters)),
             csvText(check.notes), check.reference?.rawValue ?? "unrecorded"].joined(separator: ",")
        }
        return ([header] + rows).joined(separator: "\r\n") + "\r\n"
    }

    private static func csvText(_ text: String) -> String {
        let leading = text.unicodeScalars.prefix { scalar in
            CharacterSet.whitespacesAndNewlines.contains(scalar) || CharacterSet.controlCharacters.contains(scalar)
        }
        let firstContent = text.unicodeScalars.dropFirst(leading.count).first
        let formula = firstContent.map { "=+-@＝＋－＠".unicodeScalars.contains($0) } ?? false
        let startsWithControl = leading.contains { CharacterSet.controlCharacters.contains($0) }
        let safe = formula || startsWithControl ? "'" + text : text
        return "\"\(safe.replacingOccurrences(of: "\"", with: "\"\""))\""
    }
}

@MainActor
struct DimensionCheckStore {
    let file: URL

    func load() throws -> [DimensionCheck] {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
        return try JSONDecoder().decode([DimensionCheck].self, from: data)
    }

    func update(previous: DimensionCheck?, replacement: DimensionCheck?) throws -> [DimensionCheck] {
        var checks = try load()
        if let previous {
            guard let index = checks.firstIndex(of: previous) else { throw StoreError.changed }
            if let replacement { checks[index] = replacement }
            else { checks.remove(at: index) }
        } else if let replacement {
            checks.append(replacement)
        }
        try JSONEncoder().encode(checks).write(to: file, options: .atomic)
        return checks
    }

    private enum StoreError: LocalizedError {
        case changed
        var errorDescription: String? { "This check changed in another view. Reopen it and try again." }
    }
}

struct DimensionChecksView: View {
    private enum InputField { case distance, inches, notes }

    let scan: SavedScan
    private let features: [DimensionFeature]
    private let editedFeatures: [DimensionFeature]?
    private let uncertainWalls: Set<String>
    private let aligned: Bool
    private let drawingAngle: CGFloat

    @Environment(\.locale) private var locale
    @State private var checks: [DimensionCheck] = []
    @State private var ready = false
    @State private var selectedID: String
    @State private var unit: DimensionInputUnit = .meters
    @State private var primary = ""
    @State private var inches = ""
    @State private var notes = ""
    @State private var editing: DimensionCheck?
    @State private var pendingDelete: DimensionCheck?
    @State private var errorMessage: String?
    @State private var exporting = false
    @FocusState private var focusedField: InputField?

    init(scan: SavedScan, initialFeatureID: String? = nil, measuredPlan: FloorPlan? = nil, editedPlan: FloorPlan? = nil,
         uncertainWalls: Set<String> = [], aligned: Bool = false) {
        self.uncertainWalls = uncertainWalls
        self.aligned = aligned
        editedFeatures = editedPlan.map { DimensionFeature.choices(in: $0) }
        self.scan = scan
        let original = aligned ? measuredPlan : measuredPlan ?? scan.floorPlan
        let choices = DimensionFeature.choices(in: original)
        features = choices
        drawingAngle = original?.roomGeometry.drawingAngle ?? 0
        _selectedID = State(initialValue: choices.first { $0.id == initialFeatureID }?.id ?? choices.first?.id ?? "")
    }

    private var store: DimensionCheckStore { .init(file: scan.directory.appending(path: "DimensionChecks.json")) }
    private var feature: DimensionFeature? { features.first { $0.id == selectedID } }
    private var measured: Double? { unit.meters(primary: primary, inches: inches, locale: locale) }

    var body: some View {
        ScrollViewReader { proxy in
            form
                .onChange(of: editing?.id) {
                    if editing != nil {
                        withAnimation { proxy.scrollTo("dimension-feature-picker", anchor: .top) }
                    }
                }
        }
    }

    private var form: some View {
        Form {
            if features.isEmpty {
                Section {
                    Text("This scan has no floor plan dimensions to check.")
                }
            } else {
                comparison
                    .disabled(!ready)
            }
            Section("Saved checks") {
                if !ready {
                    Button("Reload checks", action: load)
                } else if checks.isEmpty {
                    Text("No checks saved").foregroundStyle(.secondary)
                } else {
                    ForEach(checks) { check in
                        Button {
                            edit(check)
                        } label: {
                            savedRow(check)
                        }
                        .swipeActions {
                            Button("Delete", role: .destructive) { pendingDelete = check }
                        }
                        .contextMenu {
                            Button("Edit", systemImage: "pencil") { edit(check) }
                            Button("Delete", systemImage: "trash", role: .destructive) { pendingDelete = check }
                        }
                    }
                    Button("Export CSV", systemImage: "square.and.arrow.up") {
                        load()
                        exporting = ready
                    }
                }
            }
        }
        .navigationTitle("Dimension checks")
        .onAppear(perform: load)
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            if focusedField != nil {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { focusedField = nil }
                }
            }
        }
        .alert("Dimension checks", isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .confirmationDialog("Delete this dimension check?", isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }
        ), titleVisibility: .visible, presenting: pendingDelete) { check in
            Button("Delete check", role: .destructive) { save(previous: check, replacement: nil) }
        }
        .fileExporter(isPresented: $exporting, document: DimensionCSV(text: DimensionCheck.csv(checks)),
                      contentType: .commaSeparatedText, defaultFilename: "Dimension-checks") { result in
            if case .failure(let error) = result { errorMessage = error.localizedDescription }
        }
    }

    private var comparison: some View {
        Section(editing == nil ? "New check" : "Edit check") {
            Picker("Floor plan feature", selection: $selectedID) {
                ForEach(features) { choice in
                    Text("\(choice.name) · \(metersLabel(choice.scanMeters))").tag(choice.id)
                }
            }
            .id("dimension-feature-picker")
            if let feature {
                DimensionMap(features: features, selected: feature, angle: drawingAngle)
                    .frame(height: 150)
                if uncertainWalls.contains(feature.id) {
                    Label("Flagged for rescan. Verify this estimate with a tape or laser.", systemImage: "viewfinder").font(.footnote)
                }
                let baseline = DimensionCheck.baseline(for: feature, aligned: aligned, editing: editing)
                LabeledContent(baseline.reference?.title ?? "Saved estimate · plan source unrecorded", value: metersLabel(baseline.meters))
                if let editedFeatures {
                    let edited = editedFeatures.first { $0.id == feature.id }
                    LabeledContent("Edited plan", value: edited.map { metersLabel($0.scanMeters) } ?? "Hidden")
                }
                ForEach(checks.filter { $0.featureID == feature.id }) { check in
                    LabeledContent("Tape or laser", value: metersLabel(check.measuredMeters))
                }
                if feature.isCurved {
                    Text("Measure along the curve between the feature’s endpoints.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Picker("Tape or laser units", selection: $unit) {
                ForEach(DimensionInputUnit.allCases) { choice in Text(choice.rawValue).tag(choice) }
            }
            .onChange(of: unit) { previous, next in convertInput(from: previous, to: next) }
            if unit == .feetAndInches {
                TextField("Feet", text: $primary).keyboardType(.decimalPad).focused($focusedField, equals: .distance)
                TextField("Inches (e.g. 7 1/2)", text: $inches).focused($focusedField, equals: .inches)
                Text("Enter decimal or fractional inches. Leave feet blank to enter total inches.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                TextField("Measured distance (\(unit.rawValue))", text: $primary)
                    .keyboardType(.decimalPad).focused($focusedField, equals: .distance)
            }
            if let feature, let measured {
                let difference = measured - DimensionCheck.baseline(for: feature, aligned: aligned, editing: editing).meters
                LabeledContent("Measured − scan", value: metersLabel(difference, signed: true))
                LabeledContent("Absolute difference", value: metersLabel(abs(difference)))
            } else if !primary.isEmpty || (unit == .feetAndInches && !inches.isEmpty) {
                Text("Enter a valid distance greater than zero.").foregroundStyle(.secondary)
            }
            TextField("Notes (optional)", text: $notes, axis: .vertical)
                .lineLimit(2...5).focused($focusedField, equals: .notes)
            Button(editing == nil ? "Save check" : "Save changes") {
                guard let feature, let measured else { return }
                let baseline = DimensionCheck.baseline(for: feature, aligned: aligned, editing: editing)
                let check = DimensionCheck(id: editing?.id ?? UUID(), featureID: feature.id,
                                           featureName: feature.name, scanMeters: baseline.meters,
                                           measuredMeters: measured, notes: notes, reference: baseline.reference)
                save(previous: editing, replacement: check)
            }
            .disabled(feature == nil || measured == nil)
            if editing != nil { Button("Cancel edit", role: .cancel, action: clearEditor) }
        }
    }

    private func savedRow(_ check: DimensionCheck) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(check.featureName).foregroundStyle(.primary)
            Text("Measured \(metersLabel(check.measuredMeters)) · \(check.referenceTitle) \(metersLabel(check.scanMeters))")
            Text("Measured − scan \(metersLabel(check.differenceMeters, signed: true)) · Absolute \(metersLabel(abs(check.differenceMeters)))")
            if !check.notes.isEmpty { Text(check.notes) }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }

    private func metersLabel(_ value: Double, signed: Bool = false) -> String {
        let format = FloatingPointFormatStyle<Double>(locale: locale).precision(.fractionLength(2...4))
        let sign = signed && value >= 0 ? "+" : ""
        return "\(sign)\(value.formatted(format)) m"
    }

    private func load() {
        do {
            checks = try store.load()
            ready = true
        } catch {
            ready = false
            errorMessage = "Couldn’t read the saved checks. \(error.localizedDescription)"
        }
    }

    private func save(previous: DimensionCheck?, replacement: DimensionCheck?) {
        do {
            checks = try store.update(previous: previous, replacement: replacement)
            if replacement != nil || editing?.id == previous?.id { clearEditor() }
        } catch {
            errorMessage = "Couldn’t update the saved checks. \(error.localizedDescription)"
        }
    }

    private func edit(_ check: DimensionCheck) {
        guard features.contains(where: { $0.id == check.featureID }) else {
            errorMessage = "The checked feature is unavailable in this floor plan."
            return
        }
        editing = check
        selectedID = check.featureID
        notes = check.notes
        populateInput(check.measuredMeters, for: unit)
    }

    private func clearEditor() {
        focusedField = nil
        editing = nil
        primary = ""
        inches = ""
        notes = ""
    }

    private func convertInput(from previous: DimensionInputUnit, to next: DimensionInputUnit) {
        let value = previous.meters(primary: primary, inches: inches, locale: locale)
        populateInput(value, for: next)
    }

    private func populateInput(_ meters: Double?, for unit: DimensionInputUnit) {
        let format = FloatingPointFormatStyle<Double>(locale: locale).grouping(.never).precision(.significantDigits(1...17))
        primary = ""
        inches = ""
        guard let meters else { return }
        switch unit {
        case .meters: primary = meters.formatted(format)
        case .centimeters: primary = (meters * 100).formatted(format)
        case .feetAndInches:
            let feet = (meters / 0.3048).rounded(.down)
            let remainder = max(0, (meters - feet * 0.3048) / 0.0254)
            if remainder >= 12 {
                primary = (feet + 1).formatted(format)
            } else {
                if feet > 0 { primary = feet.formatted(format) }
                inches = remainder.formatted(format)
            }
        }
    }
}

private struct DimensionMap: View {
    let features: [DimensionFeature]
    let selected: DimensionFeature
    let angle: CGFloat

    var body: some View {
        Canvas { context, size in
            func rotate(_ p: CGPoint) -> CGPoint {
                CGPoint(x: p.x * cos(angle) + p.y * sin(angle), y: -p.x * sin(angle) + p.y * cos(angle))
            }
            let points = features.flatMap(\.outline).map(rotate)
            guard let minX = points.map(\.x).min(), let maxX = points.map(\.x).max(),
                  let minY = points.map(\.y).min(), let maxY = points.map(\.y).max() else { return }
            let padding: CGFloat = 22
            let scale = min(max(1, size.width - 2 * padding) / max(0.1, maxX - minX),
                            max(1, size.height - 2 * padding) / max(0.1, maxY - minY))
            func display(_ source: CGPoint) -> CGPoint {
                let p = rotate(source)
                return CGPoint(x: size.width / 2 + (p.x - (minX + maxX) / 2) * scale,
                               y: size.height / 2 + (p.y - (minY + maxY) / 2) * scale)
            }
            func draw(_ feature: DimensionFeature, color: Color, width: CGFloat) {
                let path = Path { path in
                    guard let first = feature.outline.first else { return }
                    path.move(to: display(first))
                    for point in feature.outline.dropFirst() { path.addLine(to: display(point)) }
                }
                context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round))
            }
            for feature in features where feature.isWall { draw(feature, color: .secondary.opacity(0.65), width: 2) }
            for feature in features where !feature.isWall { draw(feature, color: .blue.opacity(0.55), width: 3) }
            draw(selected, color: .accentColor, width: 6)
            let midpoint = display(RoomGeometry.midpoint(of: selected.outline))
            context.draw(Text(selected.id).font(.caption.bold()),
                         at: CGPoint(x: midpoint.x, y: midpoint.y - 9), anchor: .bottom)
        }
        .accessibilityLabel("Floor plan highlighting \(selected.name)")
    }
}

private struct DimensionCSV: FileDocument {
    static var readableContentTypes: [UTType] { [.commaSeparatedText] }
    let text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        self.text = text
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
