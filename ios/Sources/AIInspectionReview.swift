import CryptoKit
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// The reviewed scan can contain several bedrooms. Retain the identity of the measured
/// polygon without repeating a large array of coordinates in every review receipt.
struct AIReviewMappedRoom: Codable, Sendable {
    let label: String
    let floorIndex: Int
    let digest: Data

    init?(finding: PhotoRoomHint.Finding?, in plan: FloorPlan?) {
        guard let finding, let outline = finding.floorOutline,
              let index = plan?.floorPolygons.firstIndex(where: { $0.outline == outline }),
              let digest = Self.digest(outline) else { return nil }
        self.label = finding.label
        floorIndex = index
        self.digest = digest
    }

    func resolve(in plan: FloorPlan) -> PhotoRoomHint.Finding? {
        guard plan.floorPolygons.indices.contains(floorIndex) else { return nil }
        let outline = plan.floorPolygons[floorIndex].outline
        guard Self.digest(outline) == digest else { return nil }
        return .init(label: label, floorOutline: outline)
    }

    private static func digest(_ outline: [CGPoint]) -> Data? {
        guard let data = try? JSONEncoder().encode(outline) else { return nil }
        return Data(SHA256.hash(data: data))
    }
}

struct AIReviewSuggestion: Codable, Identifiable, Sendable {
    let id: String
    let frameNumber: Int
    let sourceFile: String?
    let region: CGRect // Normalized top-left coordinates in the original sensor image.
    let rotatedClockwise: Bool
    var pin: InspectionPin?
    let category: String
    let observation: String
    var area: WalkthroughArea? = nil
    var roomHint: String? = nil
    var fixture: PhotoSpatialEvidence.Fixture? = nil
    var mappedRoom: AIReviewMappedRoom? = nil

    var areaSummary: String? {
        guard let area else { return nil }
        if area.displayName.isEmpty, let roomHint { return "RoomPlan suggests \(roomHint)" }
        return AIPhotoContext(area: area, roomHint: roomHint).areaSummary
    }

    var withoutSpatialAssociations: Self {
        var copy = self
        copy.roomHint = nil
        copy.mappedRoom = nil
        copy.fixture = nil
        copy.pin = nil
        return copy
    }

    var fixtureSummary: String? {
        guard let fixture, let reference = fixture.reference else { return nil }
        return "\(fixture.label) (\(reference))"
    }

    func confirmedText(_ observation: String, usingCurrentContext: Bool = false) -> String {
        var lines = ["Inspector confirmed: \(observation.trimmingCharacters(in: .whitespacesAndNewlines))"]
        if let areaSummary { lines.append(usingCurrentContext ? "Current scan context: \(areaSummary)" : areaSummary) }
        if let fixtureSummary { lines.append("Measured fixture at highlighted area: \(fixtureSummary)") }
        return lines.joined(separator: "\n")
    }

    func pinChoices(in original: FloorPlan?) -> [InspectionPin] {
        let choices = InspectionPin.choices(in: original)
        guard let fixture, let reference = fixture.reference else { return choices }
        return choices.map { choice in
            guard choice.title.hasPrefix(reference + " · ") else { return choice }
            return InspectionPin(id: choice.id, title: "\(reference) · \(fixture.label)")
        }
    }

    func preferredPin(from choices: [InspectionPin]) -> InspectionPin {
        if let reference = fixture?.reference { return choices.first { $0.title.hasPrefix(reference + " · ") } ?? .room }
        return pin.flatMap { pin in choices.first { $0.title == pin.title } ?? choices.first { $0.id == pin.id } } ?? .room
    }
}

/// Rechecks spatial claims against a new registration while retaining the recorded image and capture label.
struct AIReviewCurrentContext: Sendable {
    let image: AIPhotoContext
    let located: PhotoSpatialEvidence.Fixture?
    let pin: InspectionPin?
    let mappedRoom: AIReviewMappedRoom?

    static func load(for suggestion: AIReviewSuggestion, reviewVersion: Int, directory: URL, raw: URL, plan: FloorPlan?,
                     roomHints: PhotoRoomHint? = nil, poses: SavedRegistrationPoses? = nil) throws -> Self? {
        guard (1...3).contains(reviewVersion) else { return nil }
        let poses = try poses ?? SavedRegistrationPoses.load(raw: raw)
        let registered = poses.hasPublishedReport
        guard reviewVersion < 3 || registered else { return nil }
        let area: WalkthroughArea
        if reviewVersion == 1 {
            area = try WalkthroughAreaTimeline.load(in: directory).area(at: suggestion.frameNumber)
        } else {
            area = suggestion.area ?? WalkthroughArea()
        }
        var located = registered ? nil : suggestion.fixture
        var image = AIPhotoContext(area: area, fixtures: located.map { [$0] } ?? [])
        var pin = registered ? nil : suggestion.pin
        var mappedRoom: AIReviewMappedRoom?
        if (registered || reviewVersion == 1 || area.room.isEmpty), let plan,
           let frame = PhotoSpatialEvidence.frame(frameID: suggestion.frameNumber, raw: raw, poses: poses),
           suggestion.sourceFile == nil || suggestion.sourceFile == frame.record.imageFile {
            let hints = roomHints ?? PhotoRoomHint(directory: directory, plan: plan)
            if registered {
                let finding = hints.finding(frame: frame, region: suggestion.region)
                if area.room.isEmpty { image.roomHint = finding?.label }
                mappedRoom = AIReviewMappedRoom(finding: finding, in: plan)
                if suggestion.pin != nil {
                    pin = ConditionPhotoReview.surfacePin(frame: frame, region: suggestion.region, plan: plan)
                }
            } else if area.room.isEmpty {
                image.roomHint = hints.labelForFinding(frame: frame, region: suggestion.region)
            }
            if registered || reviewVersion == 1 {
                image.fixtures = PhotoSpatialEvidence.candidates(frame: frame, region: suggestion.region, plan: plan)
                if !image.fixtures.isEmpty {
                    let match = PhotoSpatialEvidence.locatedFixture(frame: frame, region: suggestion.region, plan: plan)
                    // A finding about a named fixture cannot silently move to a different fixture.
                    if reviewVersion == 1 || suggestion.fixture == match { located = match }
                }
            }
        }
        return Self(image: image, located: located, pin: pin, mappedRoom: mappedRoom)
    }

    func applying(to suggestion: AIReviewSuggestion) -> AIReviewSuggestion {
        var updated = suggestion
        updated.area = image.area
        updated.roomHint = image.roomHint
        updated.fixture = located
        updated.pin = pin
        updated.mappedRoom = mappedRoom
        return updated
    }
}

struct AIReviewRecord: Codable {
    let version: Int
    let scanID: UUID
    let attempt: UUID
    let date: Date
    let model: String
    let recordedCount: Int
    let sourceCount: Int
    let detailCount: Int
    let imageCount: Int
    var suggestions: [AIReviewSuggestion]? // nil until the reply is saved; an empty array is a completed review.
    var sampledFrames: [Int]? = nil
    var contexts: [AIPhotoContext]? = nil // Same order as sampledFrames, including when a frame was also sent as a crop.
    var replacementAttempt: UUID? = nil // Preserve a completed review while an explicitly requested replacement is in flight.
    var latestAttempt: UUID { replacementAttempt ?? attempt }

    func validating() throws -> Self {
        guard (1...3).contains(version), (1...12).contains(imageCount), (1...imageCount).contains(sourceCount),
              sourceCount <= recordedCount, (0...imageCount).contains(detailCount),
              !model.isEmpty, model.utf8.count <= 160 else { throw AIReviewFailure.cache }
        if let sampledFrames {
            guard sampledFrames.count == imageCount, Set(sampledFrames).count == sourceCount,
                  sampledFrames.allSatisfy({ $0 >= 0 }) else { throw AIReviewFailure.cache }
        }
        if let contexts {
            guard sampledFrames != nil, contexts.count == imageCount else { throw AIReviewFailure.cache }
        } else if version >= 2 {
            throw AIReviewFailure.cache
        }
        if let suggestions {
            guard suggestions.count <= 8, Set(suggestions.map(\.id)).count == suggestions.count,
                  suggestions.allSatisfy({ suggestion in
                      let r = suggestion.region
                      return suggestion.frameNumber >= 0 && !suggestion.id.isEmpty && suggestion.id.count <= 64
                          && (version < 3 || suggestion.area != nil)
                          && !suggestion.observation.isEmpty && suggestion.observation.count <= 180
                          && !suggestion.category.isEmpty && suggestion.category.count <= 50
                          && (suggestion.mappedRoom.map { !$0.label.isEmpty && $0.label.count <= 64 &&
                              (0..<32).contains($0.floorIndex) && $0.digest.count == 32 } ?? true)
                          && [r.minX, r.minY, r.width, r.height].allSatisfy(\.isFinite)
                          && r.width > 0 && r.height > 0 && r.minX >= 0 && r.minY >= 0
                          && r.maxX <= 1.000001 && r.maxY <= 1.000001
                  }) else { throw AIReviewFailure.cache }
        }
        return self
    }
}

enum AIReviewFailure: LocalizedError {
    case cache, busy, previousResult, save, source
    var errorDescription: String? {
        switch self {
        case .cache: "The saved AI review could not be read. Reopen it after unlocking the phone."
        case .busy: "A review is already running for this scan."
        case .previousResult: "A review is already saved for this scan. Reopen the results."
        case .save: "The review could not be saved on this device. Check available storage and unlock the phone."
        case .source: "The original scan photo could not be opened."
        }
    }
}

/// All screens for the same app share the set of active sends. The on-disk receipt also survives app termination.
@MainActor final class AIReviewStore: ObservableObject {
    static let shared = AIReviewStore()
    static let coverageTest = AIReviewStore(mode: .coverageTest)
    let mode: AIPhotoReviewMode
    @Published private(set) var active = Set<UUID>()
    @Published private(set) var pendingSaves: [UUID: AIReviewRecord] = [:]

    init(mode: AIPhotoReviewMode = .walkthrough) { self.mode = mode }

    private var filename: String { mode == .coverageTest ? "AIPhotoCoverageTest.json" : "AIPhotoReview.json" }

    private func validated(_ record: AIReviewRecord) throws -> AIReviewRecord {
        if mode == .coverageTest {
            guard record.imageCount <= mode.imageLimit, record.detailCount == 0, record.sourceCount == record.imageCount else {
                throw AIReviewFailure.cache
            }
        }
        return try record.validating()
    }

    func read(from directory: URL, scanID: UUID) throws -> AIReviewRecord? {
        let path = directory.appending(path: filename)
        do {
            let props = try path.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard props.isRegularFile == true, props.isSymbolicLink != true,
                  let size = props.fileSize, (1...128_000).contains(size) else { throw AIReviewFailure.cache }
            let result = try JSONDecoder().decode(AIReviewRecord.self, from: Data(contentsOf: path))
            guard result.scanID == scanID else { throw AIReviewFailure.cache }
            return try validated(result)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        } catch { throw AIReviewFailure.cache }
    }

    func submit(scanID: UUID, directory: URL, recordedCount: Int, tiles: [AIPhotoTile], model: String,
                replacingAttempt: UUID?, replaceCompleted: Bool = false, plan: FloorPlan? = nil,
                registration: AIPhotoSelection.Registration? = nil,
                request: ([AIInspectionImage]) async throws -> [AIInspectionFinding]) async throws -> AIReviewRecord {
        guard !active.contains(scanID) else { throw AIReviewFailure.busy }
        guard let raw = tiles.first?.frame.url.deletingLastPathComponent() else { throw AIReviewFailure.cache }
        let sourceDirectory = raw.deletingLastPathComponent()
        let current = try AIPhotoSelection.Registration(in: sourceDirectory)
        if let registration, registration != current { throw AIPhotoSelection.Registration.Changed() }
        let old = try read(from: directory, scanID: scanID)
        guard old?.suggestions == nil || replaceCompleted, pendingSaves[scanID] == nil,
              old?.latestAttempt == replacingAttempt else { throw AIReviewFailure.previousResult }
        let attempt = UUID()
        var receipt = AIReviewRecord(version: 3, scanID: scanID, attempt: attempt, date: .now, model: model,
                                     recordedCount: recordedCount, sourceCount: Set(tiles.map(\.frame.id)).count,
                                     detailCount: tiles.filter(\.isDetail).count, imageCount: tiles.count, suggestions: nil,
                                     sampledFrames: tiles.map(\.frame.id), contexts: tiles.map(\.context))
        guard Set(tiles.map(\.id)).count == tiles.count else { throw AIReviewFailure.cache }
        receipt = try validated(receipt)
        let images = try tiles.map { AIInspectionImage(id: $0.id, jpeg: $0.jpeg, contextJSON: try $0.context.requestJSON()) }
        if var previous = old, previous.suggestions != nil {
            previous.replacementAttempt = attempt
            try write(previous, directory: directory)
        } else {
            try write(receipt, directory: directory)
        }
        active.insert(scanID)
        defer { active.remove(scanID) }
        let findings = try await request(images)
        receipt.suggestions = try await Task.detached(priority: .userInitiated) {
            let hints = PhotoRoomHint(directory: directory, plan: plan)
            let loaded = try? SavedRegistrationPoses.load(raw: raw)
            let poses = (try? AIPhotoSelection.Registration(in: sourceDirectory)) == current ? loaded : nil
            return try findings.enumerated().compactMap { index, finding -> AIReviewSuggestion? in
                guard let tile = tiles.first(where: { $0.id == finding.tileID }) else { throw AIReviewFailure.cache }
                let region = tile.originalRegion(for: finding.region)
                let measured = tile.spatialSource.flatMap { source -> RoomPhotoCompiler.Frame? in
                    guard plan != nil, let poses,
                          let frame = PhotoSpatialEvidence.frame(frameID: tile.frame.id, raw: raw, source: source, poses: poses),
                          frame.record.imageFile == tile.frame.url.lastPathComponent else { return nil }
                    return frame
                }
                var fixture: PhotoSpatialEvidence.Fixture?
                if let reference = finding.fixtureReference {
                    // A fixture elsewhere in the overview cannot substantiate a fixture-specific observation.
                    guard tile.context.fixtures.contains(where: { $0.reference == reference }),
                          let measured, let located = PhotoSpatialEvidence.locatedFixture(frame: measured, region: region, plan: plan),
                          located.reference == reference, tile.context.fixtures.contains(located) else { return nil }
                    fixture = located
                }
                let room = measured.flatMap { hints.finding(frame: $0, region: region) }
                let roomHint = tile.context.area.room.isEmpty ? room?.label : nil
                var pin: InspectionPin?
                if fixture == nil, let poses, let originalPin = tile.surfacePin(for: region) {
                    if poses.hasPublishedReport, let measured, let plan {
                        pin = ConditionPhotoReview.surfacePin(frame: measured, region: region, plan: plan)
                    } else if !poses.hasPublishedReport { pin = originalPin }
                }
                return AIReviewSuggestion(id: "ai-\(attempt.uuidString)-\(index)", frameNumber: tile.frame.id, sourceFile: tile.frame.url.lastPathComponent,
                                          region: region, rotatedClockwise: tile.rotatedClockwise, pin: pin,
                                          category: finding.category, observation: finding.observation, area: tile.context.area,
                                          roomHint: roomHint, fixture: fixture, mappedRoom: AIReviewMappedRoom(finding: room, in: plan))
            }
        }.value
        pendingSaves[scanID] = try validated(receipt)
        return try saveResponse(scanID: scanID, directory: directory)
    }

    func saveResponse(scanID: UUID, directory: URL) throws -> AIReviewRecord {
        guard let receipt = pendingSaves[scanID],
              try read(from: directory, scanID: scanID)?.latestAttempt == receipt.attempt else { throw AIReviewFailure.save }
        try write(receipt, directory: directory)
        pendingSaves.removeValue(forKey: scanID)
        return receipt
    }

    private func write(_ receipt: AIReviewRecord, directory: URL) throws {
        let data = try JSONEncoder().encode(validated(receipt))
        do { try data.write(to: directory.appending(path: filename), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
        catch { throw AIReviewFailure.save }
    }
}

struct AIInspectionReviewView: View {
    let scan: SavedScan
    let visitID: UUID?
    @State private var mode: AIPhotoReviewMode = .walkthrough

    var body: some View {
        AIPhotoReviewContent(scan: scan, visitID: visitID, store: mode == .coverageTest ? .coverageTest : .shared, mode: $mode)
            .id(mode)
    }
}

private struct AIPhotoReviewContent: View {
    let scan: SavedScan
    let visitID: UUID?
    @ObservedObject var store: AIReviewStore
    @Binding var mode: AIPhotoReviewMode
    @State private var receipt: AIReviewRecord?
    @State private var selection: AIPhotoSelection?
    @State private var excluded = Set<String>()
    @State private var preparing = false
    @State private var readable = false
    @State private var selectingReplacement = false
    @State private var previewedAttempt: UUID?
    @State private var reviewed = Set<String>()
    @State private var error: String?
    @State private var settings = AIProxySettings.initial
    @State private var viewingTile: AIPhotoTile?

    private var included: [AIPhotoTile] { selection?.tiles.filter { !excluded.contains($0.id) } ?? [] }
    private var sending: Bool { store.active.contains(scan.id) }
    private var remaining: [AIReviewSuggestion] {
        (receipt?.suggestions ?? []).filter { !reviewed.contains(InspectionStore.reviewKey($0.id, visitID: visitID)) }
    }

    var body: some View {
        List {
            Section {
                Picker("Review size", selection: $mode) {
                    Text("Walkthrough").tag(AIPhotoReviewMode.walkthrough)
                    Text("3-photo test").tag(AIPhotoReviewMode.coverageTest)
                }.pickerStyle(.segmented)
                .disabled(preparing || sending)
            } footer: {
                if store.mode == .coverageTest {
                    Text("Sample up to three different camera views for visible blemishes. Other surfaces may be outside those views.")
                }
            }
            if sending { ProgressView("Reviewing the selected photos…") }
            else if store.pendingSaves[scan.id] != nil {
                Section {
                    Text("The reply is available on this phone. Save it before closing the app.")
                    Button("Save received review") {
                        do { receipt = try store.saveResponse(scanID: scan.id, directory: scan.directory); error = nil }
                        catch { self.error = error.localizedDescription }
                    }
                }
            } else if !selectingReplacement, let receipt, let suggestions = receipt.suggestions {
                Section {
                    LabeledContent("Reviewed", value: receipt.date.formatted(date: .abbreviated, time: .shortened))
                    LabeledContent("Model", value: receipt.model)
                    if store.mode == .coverageTest, let frames = receipt.sampledFrames {
                        LabeledContent("Scan photos", value: frames.map(String.init).joined(separator: ", "))
                        Text("\(receipt.imageCount) room views sampled from \(receipt.recordedCount) recorded photos")
                    } else {
                        Text("\(receipt.imageCount) images from \(receipt.sourceCount) of \(receipt.recordedCount) recorded photos · \(receipt.detailCount) close-ups")
                    }
                    if let contexts = receipt.contexts, let frames = receipt.sampledFrames {
                        DisclosureGroup("Locations sent with photos") {
                            ForEach(contexts.indices, id: \.self) { index in
                                VStack(alignment: .leading) {
                                    Text("Scan photo \(frames[index])")
                                    Text(contexts[index].areaSummary)
                                    Text(contexts[index].fixtureSummary)
                                }.font(.caption)
                            }
                        }
                    } else {
                        Text("This review predates room and fixture context.").font(.footnote)
                    }
                    if receipt.replacementAttempt != nil {
                        Text("A later request has no saved reply. These are the last completed results.").font(.footnote)
                    }
                    Button("Preview a new review with current labels") {
                        selectingReplacement = true
                        prepare()
                    }
                }
                AIReviewFindingList(scan: scan, visitID: visitID, reviewVersion: receipt.version, suggestions: remaining,
                                    emptyReview: suggestions.isEmpty, saved: reload)
                    .id(receipt.attempt)
            } else if readable {
                if selectingReplacement {
                    Section {
                        Text("Sending a new request uses additional quota and replaces the suggestions after a reply is saved. Previously confirmed notes stay in your inspection.")
                        Button("Return to saved review") { selectingReplacement = false; selection = nil; excluded.removeAll() }
                            .disabled(preparing)
                    }
                } else if receipt != nil {
                    Text("A previous request has no saved reply. Sending again may use additional quota.").foregroundStyle(.secondary)
                }
                if let selection {
                    Section("Photo selection") {
                        Text("\(selection.tiles.count) previews from \(selection.recordedCount) recorded photos")
                        if selection.tiles.isEmpty { Text("No eligible images were available for this scan.") }
                        ForEach(selection.tiles) { tile in
                            HStack(spacing: 12) {
                                Button { viewingTile = tile } label: {
                                    HStack(spacing: 12) {
                                        if let image = UIImage(data: tile.jpeg) {
                                            Image(uiImage: image).resizable().scaledToFit().frame(width: 58, height: 66)
                                        }
                                        VStack(alignment: .leading) {
                                            Text(tile.frame.title)
                                            Text(tile.isDetail ? "Detail crop" : "Room view").font(.caption).foregroundStyle(.secondary)
                                            Text(tile.context.areaSummary).font(.caption)
                                            if !tile.context.fixtures.isEmpty { Text(tile.context.fixtureSummary).font(.caption) }
                                        }
                                    }
                                }.buttonStyle(.borderless).accessibilityLabel("Preview \(tile.frame.title)")
                                Spacer()
                                Toggle("Include \(tile.frame.title), \(tile.isDetail ? "detail crop" : "room view")",
                                       isOn: Binding(get: { !excluded.contains(tile.id) }, set: { include in
                                           if include { excluded.remove(tile.id) } else { excluded.insert(tile.id) }
                                       })).labelsHidden()
                            }
                        }
                    }
                    if !selection.tiles.isEmpty {
                        Section {
                            LabeledContent("Send to", value: settings.serviceURL?.absoluteString ?? "Configure in Settings")
                            LabeledContent("Model", value: settings.model)
                            let bytes = included.reduce(0) { $0 + $1.jpeg.count }
                            Text("One request · \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)) of JPEG images")
                                .font(.footnote).foregroundStyle(.secondary)
                            Text("Each image includes its displayed labels and measured fixture candidates. Unlisted locations are unknown.")
                                .font(.footnote).foregroundStyle(.secondary)
                            Button(receipt == nil ? "Send \(included.count) images for review" : "Send \(included.count) images again") { send() }
                                .disabled(included.isEmpty || !settings.isPaired || settings.serviceURL == nil)
                        }
                    }
                } else if preparing { ProgressView("Choosing photos on this phone…") }
                else {
                    Section {
                        Button(store.mode == .coverageTest ? "Preview test photos" : "Prepare photo selection", systemImage: "photo.stack") { prepare() }
                    } footer: {
                        if store.mode == .walkthrough {
                            Text("Preview up to 12 room views and detail crops. You can remove images before sending them for review.")
                        }
                    }
                }
            }
            if !sending {
                Section {
                    NavigationLink(settings.isPaired ? "CLI Proxy settings" : "Add client access key") { AIProxySettingsView() }
                }
            }
            if let error { Text(error).foregroundStyle(.secondary) }
        }
        .navigationTitle("AI photo review").navigationBarTitleDisplayMode(.inline)
        .onAppear { reload() }
        .onChange(of: sending) { if !sending { reload() } }
        .sheet(item: $viewingTile) { tile in
            NavigationStack {
                if let image = UIImage(data: tile.jpeg) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            Image(uiImage: image).resizable().scaledToFit()
                                .accessibilityLabel(tile.isDetail ? "Detail crop prepared for AI review" : "Room view prepared for AI review")
                            Text(tile.context.areaSummary)
                            Text(tile.context.fixtureSummary).font(.subheadline)
                        }.padding()
                    }.navigationTitle(tile.frame.title).navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done") { viewingTile = nil } }
                }
            }
        }
    }

    private func reload() {
        settings = AIProxySettings.load()
        do {
            receipt = try store.read(from: scan.directory, scanID: scan.id)
            reviewed = try InspectionStore().load(scan.id).reviewedPhotoRegions ?? []
            readable = true
        } catch { readable = false; self.error = error.localizedDescription }
    }

    private func prepare() {
        guard !preparing, selection == nil else { return }
        preparing = true; error = nil
        previewedAttempt = receipt?.latestAttempt
        excluded.removeAll()
        let source = scan, mode = store.mode
        Task {
            defer { preparing = false }
            do {
                selection = try await Task.detached(priority: .userInitiated) {
                    try AIPhotoSelection.prepare(for: source, mode: mode)
                }.value
            }
            catch { self.error = error.localizedDescription }
        }
    }

    private func send() {
        let configured = settings, tiles = included, previous = previewedAttempt, replacing = selectingReplacement
        guard let url = configured.serviceURL, configured.isPaired, !tiles.isEmpty, let selection else { return }
        error = nil
        Task { @MainActor in
            do {
                receipt = try await store.submit(scanID: scan.id, directory: scan.directory, recordedCount: selection.recordedCount,
                                                 tiles: tiles, model: configured.model, replacingAttempt: previous,
                                                 replaceCompleted: replacing, plan: selection.plan,
                                                 registration: selection.registration) { images in
                    try await AIInspectionClient().review(baseURL: url, model: configured.model, apiKey: configured.apiKey, images: images)
                }
                self.selection = nil
                selectingReplacement = false
            } catch {
                self.error = error.localizedDescription
                self.selection = nil
                selectingReplacement = false
            }
            reload()
        }
    }
}

private struct AIReviewFindingList: View {
    let scan: SavedScan
    let visitID: UUID?
    let reviewVersion: Int
    let suggestions: [AIReviewSuggestion]
    let emptyReview: Bool
    let saved: () -> Void
    @State private var contexts: [String: Result<AIReviewCurrentContext?, Error>] = [:]
    @State private var pinPlan: FloorPlan?

    var body: some View {
        Section("Suggested areas") {
            if suggestions.isEmpty {
                Text(emptyReview ? "No suggestions met the review criteria in the selected images." : "All suggestions have been reviewed here.")
            }
            ForEach(suggestions) { suggestion in
                if let result = contexts[suggestion.id] {
                    switch result {
                    case .success(let context):
                        row(context?.applying(to: suggestion) ?? suggestion, context: context)
                    case .failure(let error):
                        row(suggestion.withoutSpatialAssociations, issue: error.localizedDescription)
                    }
                } else {
                    ProgressView("Checking \(suggestion.category.lowercased()) location…")
                }
            }
        }
        .task(id: suggestions.map(\.id)) {
            guard !suggestions.isEmpty else { return }
            let directory = scan.directory, raw = scan.rawURL, source = scan
            let items = suggestions, version = reviewVersion
            let results = await Task.detached(priority: .userInitiated) {
                typealias Context = Result<AIReviewCurrentContext?, Error>
                do {
                    let poses = try SavedRegistrationPoses.load(raw: raw)
                    if version >= 3, !poses.hasPublishedReport {
                        return (source.floorPlan, Dictionary(uniqueKeysWithValues: items.map { ($0.id, Context.success(nil)) }))
                    }
                    let plan = try AIPhotoSelection.measuredPlan(for: source)
                    let hints = PhotoRoomHint(directory: directory, plan: plan)
                    let contexts = Dictionary(uniqueKeysWithValues: items.map { item in
                        (item.id, Context {
                            try AIReviewCurrentContext.load(for: item, reviewVersion: version, directory: directory,
                                                            raw: raw, plan: plan, roomHints: hints, poses: poses)
                        })
                    })
                    return (poses.hasPublishedReport ? plan : source.floorPlan, contexts)
                } catch {
                    return (nil, Dictionary(uniqueKeysWithValues: items.map { ($0.id, Context.failure(error)) }))
                }
            }.value
            if !Task.isCancelled { (pinPlan, contexts) = results }
        }
    }

    private func row(_ suggestion: AIReviewSuggestion, context: AIReviewCurrentContext? = nil, issue: String? = nil) -> some View {
        NavigationLink {
            AIReviewEvidenceView(scan: scan, visitID: visitID, suggestion: suggestion, pinPlan: pinPlan, currentContext: context,
                                 contextIssue: issue, saved: saved)
        } label: {
            VStack(alignment: .leading) {
                Text(suggestion.category)
                if let area = suggestion.areaSummary { Text(area).font(.caption) }
                if let fixture = suggestion.fixtureSummary { Text(fixture).font(.caption) }
                Text("Scan photo \(suggestion.frameNumber)").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct AIReviewEvidence: Sendable {
    let closeUp: UIImage
    let context: UIImage
    let highlightedRegion: CGRect

    static func load(raw: URL, suggestion: AIReviewSuggestion) throws -> Self {
        let file: URL
        if let name = suggestion.sourceFile {
            guard !name.isEmpty, !name.contains("/"), !name.contains("\\"),
                  ["jpg", "jpeg"].contains((name as NSString).pathExtension.lowercased()) else { throw AIReviewFailure.source }
            file = raw.appending(path: name)
        } else if let frame = InspectionFrame.load(from: raw).first(where: { $0.id == suggestion.frameNumber }) {
            file = frame.url
        } else { throw AIReviewFailure.source }
        let attrs = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attrs.isRegularFile == true, attrs.isSymbolicLink != true,
              let bytes = attrs.fileSize, (1...24 * 1024 * 1024).contains(bytes),
              let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier else { throw AIReviewFailure.source }
        // Decode in native sensor order; the selector already projected its upright tile back into these coordinates.
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceCreateThumbnailWithTransform: false,
                                       kCGImageSourceThumbnailMaxPixelSize: 3072]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw AIReviewFailure.source }
        let r = suggestion.region
        let rect = CGRect(x: r.minX * CGFloat(image.width), y: r.minY * CGFloat(image.height),
                          width: r.width * CGFloat(image.width), height: r.height * CGFloat(image.height)).integral
        guard let detail = image.cropping(to: rect) else { throw AIReviewFailure.source }
        let orientation: UIImage.Orientation = suggestion.rotatedClockwise ? .right : .up
        let upright = suggestion.rotatedClockwise ? CGRect(x: 1 - r.maxY, y: r.minX, width: r.height, height: r.width) : r
        return Self(closeUp: UIImage(cgImage: detail, scale: 1, orientation: orientation),
                    context: UIImage(cgImage: image, scale: 1, orientation: orientation), highlightedRegion: upright)
    }

    @MainActor func photograph(source: String, date: Date) throws -> InspectionPhoto {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let scale = min(1, 1400 / max(closeUp.size.width, closeUp.size.height))
        let size = CGSize(width: closeUp.size.width * scale, height: closeUp.size.height * scale)
        let upright = UIGraphicsImageRenderer(size: size, format: format).image { _ in closeUp.draw(in: CGRect(origin: .zero, size: size)) }
        return try InspectionPhoto.make(upright, source: source, capturedAt: date)
    }
}

/// Older reviews may have retained a room hint without its polygon. Match their original
/// highlighted pixels again, and require agreement with the recorded hint before drawing a tint.
struct AIReviewRoomPlan {
    let drawing: PlanDrawing
    let room: PhotoRoomHint.Finding?
    let roomHint: String?

    init?(scan: SavedScan, suggestion: AIReviewSuggestion) {
        guard let plan = try? AIPhotoSelection.measuredPlan(for: scan),
              !plan.floorPolygons.isEmpty || plan.features.contains(where: { $0.kind == .wall && $0.drawableLength != nil })
        else { return nil }
        drawing = PlanDrawing(plan: plan, showFurniture: true, showLowConfidenceFurniture: false)
        guard let poses = try? SavedRegistrationPoses.load(raw: scan.rawURL) else {
            room = nil
            roomHint = nil
            return
        }
        var match: PhotoRoomHint.Finding?
        if !poses.hasPublishedReport { match = suggestion.mappedRoom?.resolve(in: plan) }
        if poses.hasPublishedReport || (suggestion.mappedRoom == nil && suggestion.roomHint != nil) {
            if let frame = PhotoSpatialEvidence.frame(frameID: suggestion.frameNumber, raw: scan.rawURL, poses: poses),
               suggestion.sourceFile == nil || frame.record.imageFile == suggestion.sourceFile {
                let local = PhotoRoomHint(directory: scan.directory, plan: plan).finding(frame: frame, region: suggestion.region)
                if poses.hasPublishedReport || local?.label == suggestion.roomHint { match = local }
            }
        }
        roomHint = poses.hasPublishedReport ? ((suggestion.area?.room ?? "").isEmpty ? match?.label : nil) : suggestion.roomHint
        if let match, let outline = match.floorOutline, plan.floorPolygons.contains(where: { $0.outline == outline }) {
            room = match
        } else { room = nil }
    }
}

private struct AIReviewEvidenceView: View {
    let scan: SavedScan
    let visitID: UUID?
    let suggestion: AIReviewSuggestion
    let pinPlan: FloorPlan?
    let currentContext: AIReviewCurrentContext?
    let contextIssue: String?
    let saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var evidence: AIReviewEvidence?
    @State private var roomPlan: AIReviewRoomPlan?
    @State private var checkedPlan = false
    @State private var error: String?
    @State private var pin: InspectionPin
    @State private var observation: String
    private var noteText: String { suggestion.confirmedText(observation, usingCurrentContext: currentContext != nil) }

    init(scan: SavedScan, visitID: UUID?, suggestion: AIReviewSuggestion, pinPlan: FloorPlan?, currentContext: AIReviewCurrentContext?,
         contextIssue: String?, saved: @escaping () -> Void) {
        self.scan = scan; self.visitID = visitID; self.suggestion = suggestion; self.saved = saved
        self.pinPlan = pinPlan
        self.currentContext = currentContext; self.contextIssue = contextIssue
        _pin = State(initialValue: suggestion.preferredPin(from: suggestion.pinChoices(in: pinPlan)))
        _observation = State(initialValue: suggestion.category + ". " + suggestion.observation)
    }

    var body: some View {
        Form {
            Section {
                if let evidence {
                    Image(uiImage: evidence.context).resizable().scaledToFit().overlay {
                        GeometryReader { geometry in
                            let r = evidence.highlightedRegion
                            Rectangle().strokeBorder(.pink, lineWidth: 3)
                                .background(Rectangle().stroke(.white, lineWidth: 1))
                                .frame(width: r.width * geometry.size.width, height: r.height * geometry.size.height)
                                .position(x: r.midX * geometry.size.width, y: r.midY * geometry.size.height)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: 300)
                    .accessibilityLabel("Scan photo \(suggestion.frameNumber), with the suspected \(suggestion.category.lowercased()) outlined")
                    DisclosureGroup("See highlighted detail") {
                        Image(uiImage: evidence.closeUp).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 240)
                            .accessibilityLabel("Close-up of the highlighted area")
                    }
                } else if error == nil { ProgressView("Opening original photo…") }
            }
            Section {
                Text(suggestion.category).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                if let roomPlan {
                    let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                        : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
                    layout {
                        Canvas { context, size in
                            roomPlan.drawing.draw(in: context, size: size, dimensionOverflowNote: "",
                                                  compact: true, highlightedRoom: roomPlan.room?.floorOutline)
                        }
                        .frame(minWidth: 96, idealWidth: 132, maxWidth: typeSize.isAccessibilitySize ? .infinity : 156,
                               minHeight: 112, maxHeight: 112)
                        .background(.white, in: RoundedRectangle(cornerRadius: 8))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .accessibilityLabel(roomPlan.room.map { "Plan with the suggested \($0.label) outlined and shaded" } ?? "Captured plan without a room highlight")
                        locationText
                    }
                } else if checkedPlan {
                    locationText
                    Label("Floor plan unavailable for this scan", systemImage: "square.dashed")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    ProgressView("Checking the floor plan…")
                }
                if let fixture = suggestion.fixtureSummary {
                    LabeledContent("Measured fixture", value: fixture)
                } else if let currentContext, !currentContext.image.fixtures.isEmpty {
                    Text(currentContext.image.fixtureSummary).font(.subheadline)
                }
                if let contextIssue { Text(contextIssue).font(.footnote) }
            } footer: {
                if currentContext != nil { Text("Checked locally using the saved scan.") }
            }
            Section {
                TextField("Observed condition", text: $observation, axis: .vertical).lineLimit(2...6)
                Picker("Pin to", selection: $pin) {
                    ForEach(suggestion.pinChoices(in: pinPlan)) { Text($0.title).tag($0) }
                }
                Button { decide(confirmed: true) } label: {
                    Text("Confirm note").frame(maxWidth: .infinity, minHeight: 34)
                }
                    .buttonStyle(.borderedProminent)
                    .disabled(evidence == nil || observation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || noteText.count > 2_000)
                Button("Dismiss suggestion") { decide(confirmed: false) }
            } footer: {
                Text("Check the suggested condition against the photo. Edit the wording before confirming it for your notes.")
            }
            if let error { Text(error).foregroundStyle(.secondary) }
        }
        .navigationTitle("Finding").navigationBarTitleDisplayMode(.inline)
        .task(id: suggestion.id) {
            let source = scan, item = suggestion
            let result = await Task.detached(priority: .userInitiated) { AIReviewRoomPlan(scan: source, suggestion: item) }.value
            if !Task.isCancelled { roomPlan = result; checkedPlan = true }
        }
        .task(id: suggestion.id) {
            let raw = scan.rawURL, item = suggestion
            do {
                let value = try await Task.detached(priority: .userInitiated) { try AIReviewEvidence.load(raw: raw, suggestion: item) }.value
                if !Task.isCancelled { evidence = value }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    @ViewBuilder private var locationText: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let room = roomPlan.map({ $0.room?.label ?? $0.roomHint }) ?? suggestion.roomHint {
                Text("RoomPlan suggests \(room)").font(.headline)
            }
            if let area = suggestion.area, !area.displayName.isEmpty {
                Text("Capture label · \(area.displayName)").font(.subheadline)
            }
            if roomPlan?.room == nil {
                Text("Room boundary unconfirmed").font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    private func decide(confirmed: Bool) {
        do {
            var note: InspectionNote?
            if confirmed {
                guard let evidence else { throw AIReviewFailure.source }
                let source = "Scan photo \(suggestion.frameNumber) · detail"
                let photo = try evidence.photograph(source: source, date: scan.date)
                note = InspectionNote(visitID: visitID, pin: pin, text: noteText, photo: photo, baseline: nil)
            }
            try InspectionStore().reviewPhotoRegion(suggestion.id, visitID: visitID, scan: InspectionScan(scan), note: note)
            saved(); dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
