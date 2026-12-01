import PDFKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

struct UnitFilesView: View {
    let scan: SavedScan
    let scans: [SavedScan]
    @ObservedObject var processing: PhotoProcessing
    @State private var context = ""
    @State private var furnished = false
    @State private var drawing: SavedPlanDrawing?
    @State private var floorMaps = SavedFloorMaps()
    @State private var planPDF: URL?
    @State private var capturedPDF: URL?
    @State private var editedPDF: URL?
    @State private var planIssue: String?
    @State private var latestInspection: InspectionVisit?
    @State private var inspectionIssue: String?
    @State private var hasTour = false
    @State private var request: Preparation?
    @State private var preview: Preview?
    @State private var export: GeneratedDocument?
    @State private var exporting = false
    @State private var issue: String?

    private enum Preparation: Equatable {
        case tour(exporting: Bool), report(exporting: Bool)
    }

    private struct Preview: Identifiable {
        enum Content { case pdfFile(URL), pdfData(Data), html(Data), model(URL), mesh(URL) }
        let id = UUID()
        let title: String
        let content: Content
    }

    var body: some View {
        List {
            if !context.isEmpty {
                Text(context).font(.subheadline).foregroundStyle(.secondary).listRowSeparator(.hidden)
            }
            if let drawing {
                let page = drawing.pages.first
                Button {
                    if let file = editedPDF ?? planPDF {
                        preview = Preview(title: editedPDF == nil ? "Floor plan" : "Edited floor plan", content: .pdfFile(file))
                    }
                } label: {
                    FloorDrawing(plan: page?.plan ?? drawing.plan, showFurniture: furnished, rescanWallIDs: Set(drawing.flags.keys),
                                 stairs: page?.stairs ?? [], mapFrame: page?.frame)
                        .frame(height: 195).clipShape(.rect(cornerRadius: 6))
                        .accessibilityLabel("Preview floor plan PDF")
                }.buttonStyle(.plain).disabled(editedPDF == nil && planPDF == nil)
            }
            if let issue = floorMaps.issue { Text(issue).font(.footnote) }
            if let planPDF {
                existingFile(floorMaps.alignment != nil ? "Alignment review floor plan" : (editedPDF == nil ? "Floor plan" : "Original floor plan"), type: "PDF", icon: "doc.richtext", color: .red,
                             file: planPDF, content: .pdfFile(planPDF))
            }
            if let capturedPDF {
                existingFile("Original floor plan", type: "PDF", icon: "doc.richtext", color: .red,
                             file: capturedPDF, content: .pdfFile(capturedPDF))
            }
            if let editedPDF {
                existingFile("Edited floor plan", type: "PDF", icon: "doc.richtext", color: .red,
                             file: editedPDF, content: .pdfFile(editedPDF))
            }
            if let planIssue {
                Text(planIssue).font(.footnote)
                Button("Reload floor plans", action: preparePlans)
            }
            if let latestInspection {
                generatedFile("Inspection report", type: "PDF", icon: "doc.text", color: .red,
                              detail: "\(latestInspection.kind.rawValue) · \(latestInspection.date.formatted(date: .abbreviated, time: .omitted))",
                              preview: .report(exporting: false), export: .report(exporting: true))
            } else if let inspectionIssue {
                Text(inspectionIssue).font(.footnote)
                Button("Reload inspection report", action: refreshReport)
            } else {
                Label("No inspection report yet", systemImage: "doc.text").font(.subheadline).foregroundStyle(.secondary)
            }
            if hasTour {
                generatedFile("Renter tour", type: "HTML", icon: "chevron.left.forwardslash.chevron.right", color: .blue,
                              preview: .tour(exporting: false), export: .tour(exporting: true))
            }
            if FileManager.default.fileExists(atPath: scan.photoModelURL.path) {
                existingFile("Photo model", type: "GLB", icon: "cube", color: .purple,
                             file: scan.photoModelURL, content: .model(scan.photoModelURL))
            }
            Section {
                NavigationLink {
                    ShareScanView(scan: scan, planURL: editedPDF ?? planPDF, editedPlan: editedPDF != nil)
                } label: { Label("Share to server", systemImage: "square.and.arrow.up") }
            }
            Section("Scan files") {
                if FileManager.default.fileExists(atPath: scan.meshURL.path) {
                    existingFile(SavedMeshView.title, type: "OBJ", icon: "cube.transparent", color: .teal, detail: SavedMeshView.detail,
                                 file: scan.meshURL, content: .mesh(scan.meshURL))
                }
                if FileManager.default.fileExists(atPath: scan.pointCloudURL.path) {
                    ShareLink(item: scan.pointCloudURL) { Label("Export colored depth points (PLY)", systemImage: "square.and.arrow.up") }
                }
                NavigationLink("Recording and diagnostics") { ScanDetail(scan: scan, processing: processing) }
            }
        }
        .listStyle(.plain)
        .navigationTitle("Files")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            if drawing != nil {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Toggle("Include furniture in floor plans", isOn: $furnished)
                    } label: { Label("Floor plan options", systemImage: "slider.horizontal.3") }
                }
            }
        }
        .onAppear {
            let labels = PropertyLabels.read(from: scan.directory)
            context = [labels.propertyName ?? labels.streetAddress, labels.unit.map(visitUnitTitle)].compactMap { $0 }.joined(separator: " · ")
            if context.isEmpty { context = scan.date.formatted(date: .abbreviated, time: .shortened) }
            preparePlans()
            refreshReport()
        }
        .onChange(of: furnished) { _, _ in preparePlans() }
        .onReceive(NotificationCenter.default.publisher(for: InspectionStore.didSave)) { _ in refreshReport() }
        .onReceive(NotificationCenter.default.publisher(for: PropertyLabels.didSave)) { _ in refreshReport() }
        .onReceive(NotificationCenter.default.publisher(for: RegistrationLocation.didPublish).receive(on: RunLoop.main)) { notification in
            guard notification.object as? URL == scan.directory.standardizedFileURL else { return }
            if case .html = preview?.content { preview = nil }
            if export?.registration != nil { exporting = false; export = nil }
        }
        .task(id: "\(scan.id)-\(processing.revision)") {
            if let maps = try? await SavedFloorMaps.load(for: scan), !Task.isCancelled {
                floorMaps = maps
                preparePlans()
            }
        }
        .task(id: "\(scan.id)-\(processing.revision)") {
            let raw = scan.rawURL
            hasTour = (try? await propertyTourWork { try PropertyTour.hasViewpoints(raw: raw) }) ?? false
        }
        .task(id: request) { if let request { await prepare(request) } }
        .sheet(item: $preview) { item in
            NavigationStack {
                Group {
                    switch item.content {
                    case let .pdfFile(url): documentPreview(PDFDocument(url: url))
                    case let .pdfData(data): documentPreview(PDFDocument(data: data))
                    case let .html(data): TourHTMLPreview(data: data)
                    case let .model(url): PhotoRoomView(url: url, raw: scan.rawURL)
                    case let .mesh(url): SavedMeshView(url: url)
                    }
                }
                .navigationTitle(item.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { preview = nil } } }
            }
        }
        .fileExporter(isPresented: $exporting, document: export, contentType: export?.type ?? .pdf,
                      defaultFilename: export?.name) { result in
            if case let .failure(error) = result { issue = error.localizedDescription }
            export = nil
        }
        .alert("File unavailable", isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(issue ?? "") }
    }

    private func existingFile(_ title: String, type: String, icon: String, color: Color, detail: String? = nil, file: URL, content: Preview.Content) -> some View {
        fileRow(title, type: type, icon: icon, color: color, detail: detail, open: { preview = Preview(title: title, content: content) }) {
            ShareLink(item: file) { exportIcon(title, type: type) }
        }
    }

    private func generatedFile(_ title: String, type: String, icon: String, color: Color, detail: String? = nil,
                               preview: Preparation, export: Preparation) -> some View {
        fileRow(title, type: type, icon: icon, color: color, detail: detail, open: { request = preview }) {
            Button { request = export } label: {
                if request == export || request == preview { ProgressView().frame(width: 44, height: 44) }
                else { exportIcon(title, type: type) }
            }
        }.disabled(request != nil)
    }

    private func exportIcon(_ title: String, type: String) -> some View {
        Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
            .accessibilityLabel("Export \(title) as \(type)")
    }

    private func fileRow<Export: View>(_ title: String, type: String, icon: String, color: Color, detail: String? = nil,
                                        open: @escaping () -> Void, @ViewBuilder export: () -> Export) -> some View {
        HStack(spacing: 6) {
            Button(action: open) {
                HStack(spacing: 14) {
                    Image(systemName: icon).font(.title3).foregroundStyle(color).frame(width: 34, height: 40)
                        .background(color.opacity(0.12), in: .rect(cornerRadius: 5))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).font(.headline).foregroundStyle(.primary)
                        Text([type, detail].compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.accessibilityLabel("Preview \(title), \(type)").accessibilityValue(detail ?? "")
            export().tint(.teal)
        }.buttonStyle(.borderless)
    }

    @ViewBuilder private func documentPreview(_ document: PDFDocument?) -> some View {
        if let document { VisitPDFPreview(document: document) }
        else { ContentUnavailableView("PDF unavailable", systemImage: "doc", description: Text("This document could not be opened.")) }
    }

    private func preparePlans() {
        planPDF = nil
        capturedPDF = nil
        editedPDF = nil
        planIssue = nil
        drawing = floorMaps.drawing(for: scan, edits: nil)
        do {
            if floorMaps.alignment != nil || floorMaps.alignmentUnavailable {
                capturedPDF = try floorMaps.drawing(for: scan, edits: nil, captured: true)?.pdf(for: scan, furnished: furnished)
            }
            planPDF = try drawing?.pdf(for: scan, furnished: furnished)
            guard let original = scan.floorPlan else { return }
            let edits = PlanEditStore.load(original: original, directory: scan.directory)
            planIssue = edits.problem
            if edits.hasEdits, let edited = floorMaps.drawing(for: scan, edits: edits) {
                editedPDF = try edited.pdf(for: scan, furnished: furnished)
                drawing = edited
            }
        } catch { planIssue = error.localizedDescription }
    }

    private func report() throws -> InspectionStore.Report? {
        try InspectionStore().latestReport(for: InspectionScan(scan), among: scans.map(InspectionScan.init))
    }

    private func refreshReport() {
        do { latestInspection = try report()?.visit; inspectionIssue = nil }
        catch { latestInspection = nil; inspectionIssue = error.localizedDescription }
    }

    private func prepare(_ operation: Preparation) async {
        defer { request = nil }
        do {
            switch operation {
            case let .tour(exporting):
                let document = try await PropertyTourExport.makeHTML(for: scan)
                try document.registration?.requireCurrent()
                if exporting {
                    let day = scan.date.formatted(.iso8601.year().month().day().dateSeparator(.dash))
                    exportFile(document.data, type: .html, name: "Walkthrough-\(day)", registration: document.registration)
                } else { preview = Preview(title: "Renter tour", content: .html(document.data)) }
            case let .report(exporting):
                guard let report = try report() else { refreshReport(); return }
                let data = InspectionPDF.data(for: report)
                if exporting { exportFile(data, type: .pdf, name: "\(report.visit.kind.rawValue) inspection \(report.visit.id.uuidString.prefix(8))") }
                else { preview = Preview(title: "Inspection report", content: .pdfData(data)) }
            }
        } catch { if !Task.isCancelled { issue = error.localizedDescription } }
    }

    private func exportFile(_ data: Data, type: UTType, name: String, registration: RegistrationLocation.Snapshot? = nil) {
        export = GeneratedDocument(data: data, type: type, name: name, registration: registration)
        exporting = true
    }
}

private struct GeneratedDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.pdf, .html]
    let data: Data
    let type: UTType
    let name: String
    let registration: RegistrationLocation.Snapshot?

    init(data: Data, type: UTType, name: String, registration: RegistrationLocation.Snapshot? = nil) {
        self.data = data
        self.type = type
        self.name = name
        self.registration = registration
    }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.init(data: data, type: configuration.contentType, name: configuration.file.preferredFilename ?? "Document")
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try registration?.requireCurrent()
        return FileWrapper(regularFileWithContents: data)
    }
}

private struct VisitPDFPreview: UIViewRepresentable {
    let document: PDFDocument
    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.document = document
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        return view
    }
    func updateUIView(_ view: PDFView, context: Context) {}
}

private struct TourHTMLPreview: UIViewRepresentable {
    let data: Data
    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.load(data, mimeType: "text/html", characterEncodingName: "UTF-8", baseURL: URL(string: "about:blank")!)
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
