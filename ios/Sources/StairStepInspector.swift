import SwiftUI

struct StairStepInspector: View {
    let levelTitle: String?
    let symbols: [PlanStairSymbol]
    let measuredStairs: [StairEvidence.Stair]
    let raw: URL?
    let registration: RegistrationLocation.Snapshot?
    let capturedWithSeparateAlignment: Bool
    @Binding var selection: UUID?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if symbols.isEmpty {
                    Text("No staircase footprint was identified on this plan.")
                } else {
                    Section(levelTitle ?? "Floor plan") {
                        if symbols.count > 1 {
                            Picker("Flight", selection: $selection) {
                                Text("Choose a flight").tag(nil as UUID?)
                                ForEach(symbols) { symbol in
                                    Text(symbol.choiceTitle).tag(Optional(symbol.id))
                                }
                            }
                        } else {
                            Text(symbols[0].choiceTitle)
                        }
                    }
                    if let symbol = symbols.count == 1 ? symbols.first : symbols.first(where: { $0.id == selection }) {
                        if capturedWithSeparateAlignment {
                            Text("Open Alignment review to measure this flight with the reviewed camera positions.")
                        } else if registration == nil {
                            Text("The scan alignment is unavailable. Run the alignment check and reopen this plan.")
                        } else if let registration, let raw {
                            if let stair = measuredStairs.first(where: { $0.id == symbol.id && $0.outline == symbol.outline }) {
                                StairStepReadout(stair: stair, measuredStairs: measuredStairs, raw: raw, registration: registration)
                                    .id(stair.id)
                            } else {
                                Text("This footprint differs from the measured staircase. Open the measured floor plan to check the steps.")
                            }
                        } else {
                            Text("Step measurements require the original depth recording. This scan has no saved recording.")
                        }
                    }
                }
            }
            .navigationTitle("Stair measurements")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

private struct StairStepReadout: View {
    let stair: StairEvidence.Stair
    let measuredStairs: [StairEvidence.Stair]
    let raw: URL
    let registration: RegistrationLocation.Snapshot
    @Environment(\.scenePhase) private var scenePhase
    @State private var result: [StairStepMeasurements.Step]?
    @State private var issue: String?
    @State private var measuredRegistration: RegistrationLocation.Snapshot?
    private static let changedMessage = "The scan alignment changed. Reopen the plan to measure this flight again."

    var body: some View {
        Group {
            if measuredRegistration == registration, let issue {
                Text(issue)
            } else if measuredRegistration == registration, let result {
                if result.isEmpty {
                    Text("No individual steps could be verified on this flight. Measurements need a straight flight with distinct front edges, tread surfaces, and riser faces visible from more than one position.")
                } else {
                    Section {
                        ForEach(result.indices, id: \.self) { index in
                            let step = result[index]
                            VStack(alignment: .leading, spacing: 5) {
                                Text("Upper tread at \(length(Double(step.upperElevation) - stair.bottom))")
                                    .font(.headline)
                                LabeledContent("Riser height", value: length(Double(step.riserHeight)))
                                LabeledContent("Tread depth", value: step.leadingEdgeGoing.map { length(Double($0)) } ?? "Unmeasured")
                                if let faceSpacing = step.treadRun {
                                    LabeledContent("Riser face spacing", value: length(Double(faceSpacing)))
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                                Text("\(step.viewCount) supporting views").font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 3)
                        }
                    } header: {
                        Text("Measured steps · low to high")
                    } footer: {
                        Text("Tread elevations are relative to the base of the captured staircase. Riser height is the rise to that tread. Tread depth runs horizontally from its front edge to the next higher tread’s front edge. Face spacing uses the vertical riser faces. Gaps in coverage can leave steps unlisted.")
                    }
                }
            } else {
                ProgressView("Checking recorded depth…")
            }
        }
        .task(id: registration) {
            if measuredRegistration == registration {
                if (try? registration.requireCurrent()) == nil { discardChangedReading() }
                return
            }
            issue = nil
            result = nil
            let work = Task.detached(priority: .userInitiated) { [stair, measuredStairs, raw, registration] in
                try registration.requireCurrent()
                let steps = try StairStepDepth.measure(stair: stair, stairs: measuredStairs, raw: raw)
                try registration.requireCurrent()
                return steps
            }
            do {
                let steps = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                try Task.checkCancellation()
                try registration.requireCurrent()
                result = steps
                measuredRegistration = registration
            } catch {
                guard !Task.isCancelled else { return }
                issue = error is RegistrationLocation.Snapshot.Changed
                    ? Self.changedMessage
                    : "Couldn’t verify the depth recording and camera positions for this flight."
                measuredRegistration = registration
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: RegistrationLocation.didPublish).receive(on: RunLoop.main)) { event in
            if event.object as? URL == registration.directory, (try? registration.requireCurrent()) == nil {
                discardChangedReading()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, (try? registration.requireCurrent()) == nil { discardChangedReading() }
        }
    }

    private func discardChangedReading() {
        result = nil
        issue = Self.changedMessage
        measuredRegistration = registration
    }

    private func length(_ meters: Double) -> String {
        let centimeters = (meters * 100).formatted(.number.precision(.fractionLength(0)))
        let inches = (meters / 0.0254).formatted(.number.precision(.fractionLength(0...1)))
        return "\(centimeters) cm (\(inches) in)"
    }
}
