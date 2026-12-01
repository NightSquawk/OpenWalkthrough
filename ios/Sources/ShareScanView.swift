import SwiftUI

struct ShareScanView: View {
    let scan: SavedScan
    let planURL: URL?
    let editedPlan: Bool
    @State private var title = "Walkthrough"
    @State private var selected: Set<SharedAsset> = []
    @State private var selectedNotes: Set<UUID> = []
    @State private var notes: [Note] = []
    @State private var noteIssue: String?
    @State private var saved: SharedServerConnection?
    @State private var pending: SharedUploadDraft?
    @State private var completed: SharedUploadDraft?
    @State private var issue: String?
    @State private var progress: String?
    @State private var work: Task<Void, Never>?
    @State private var confirmUpload = false
    @State private var confirmDiscard = false

    private struct Note: Identifiable, Sendable { let id: UUID; let text: String }
    private var directory: URL {
        URL.applicationSupportDirectory.appending(path: "ScanUploads", directoryHint: .isDirectory)
            .appending(component: scan.id.uuidString, directoryHint: .isDirectory)
    }

    var body: some View {
        Form {
            if let completed {
                Section("Upload verified") {
                    Text(completed.title).font(.headline)
                    Text(completed.origin.absoluteString)
                    fileRows(completed.files)
                    Text("Open this scan in your shared library.").font(.footnote)
                }
            } else {
                Section {
                    NavigationLink { SharedServerSettingsView() } label: {
                        LabeledContent("Sharing server", value: saved?.origin.absoluteString ?? "Set up")
                    }
                } footer: { Text("Anyone with access to this server’s library can read the shared title and files.") }
                if let pending {
                    Section("Pending upload") {
                        Text(pending.title).font(.headline)
                        Text(pending.origin.absoluteString)
                        fileRows(pending.files)
                    }
                    Button("Resume upload") { confirmUpload = true }
                        .disabled(saved?.origin != pending.origin)
                    Button("Discard local upload", role: .destructive) { confirmDiscard = true }
                } else {
                    Section("Shared title") { TextField("Title", text: $title) }
                    Section {
                        if let planURL { choice(.plan, file: planURL, label: editedPlan ? "Edited floor plan" : "Floor plan") }
                        if exists(scan.photoModelURL) { choice(.model, file: scan.photoModelURL, label: "Photo-textured model") }
                        if exists(scan.meshURL) { choice(.mesh, file: scan.meshURL, label: SavedMeshView.title) }
                        if planURL == nil && !exists(scan.photoModelURL) && !exists(scan.meshURL) {
                            Text("No plan or model is available for this scan.")
                        }
                    } header: { Text("Scan files") } footer: {
                        Text("The PDF and mesh reveal the room layout. GLB textures contain room imagery that can show people, belongings or readable text. You can preview these files on the visit’s Files screen.")
                    }
                    Section {
                        ForEach(notes) { note in
                            Toggle(isOn: Binding(get: { selectedNotes.contains(note.id) }, set: { on in
                                if on { selectedNotes.insert(note.id) } else { selectedNotes.remove(note.id) }
                            })) { Text(note.text) }
                        }
                        if let noteIssue { Text(noteIssue) }
                        else if notes.isEmpty { Text("No text notes for this scan.").foregroundStyle(.secondary) }
                    } header: { Text("Select note text") } footer: {
                        Text("Selected text is shared verbatim in notes.txt. GPS fields, property records, photo attachments, raw recordings and diagnostic logs stay on this device.")
                    }
                    Button("Review upload") { confirmUpload = true }
                        .disabled(saved == nil || SharedUploadDraft.cleanedTitle(title) == nil || (selected.isEmpty && selectedNotes.isEmpty))
                }
            }
            if let progress { ProgressView(progress) }
            if let issue { Text(issue).font(.callout) }
        }
        .disabled(work != nil)
        .navigationTitle("Share scan").navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: reload)
        .task(id: scan.id) { loadNotes() }
        .onDisappear { work?.cancel() }
        .alert("Upload selected files?", isPresented: $confirmUpload) {
            Button("Cancel", role: .cancel) {}
            Button("Upload") { start() }
        } message: { Text(review) }
        .alert("Discard local upload?", isPresented: $confirmDiscard) {
            Button("Cancel", role: .cancel) {}
            Button("Discard", role: .destructive) {
                do { try FileManager.default.removeItem(at: directory); pending = nil; issue = nil }
                catch { issue = "Couldn’t remove the local upload." }
            }
        } message: { Text("Files already received by the server remain in its shared library.") }
    }

    private func fileRows(_ files: [SharedUploadDraft.File]) -> some View {
        ForEach(files, id: \.asset) { file in
            LabeledContent(file.asset == .mesh ? "\(SavedMeshView.title) · \(file.asset.rawValue)" : file.asset.rawValue,
                           value: ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
        }
    }

    private func exists(_ url: URL) -> Bool { (try? SharedUploadDraft.size(of: url)) != nil }

    private func choice(_ asset: SharedAsset, file: URL, label: String) -> some View {
        Toggle(isOn: Binding(get: { selected.contains(asset) }, set: { on in
            if on { selected.insert(asset) } else { selected.remove(asset) }
        })) {
            VStack(alignment: .leading) {
                Text(label)
                if asset == .mesh { Text(SavedMeshView.detail).font(.caption).foregroundStyle(.secondary) }
                let size = (try? SharedUploadDraft.size(of: file)).map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
                Text([asset.rawValue, size].compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var review: String {
        let assets = SharedAsset.allCases.filter { selected.contains($0) || ($0 == .notes && !selectedNotes.isEmpty) }
        let files = pending?.files.map(\.asset) ?? assets
        let names = files.map(\.rawValue)
        let geometryNote = files.contains(.mesh) ? "\n\n\(SavedMeshView.detail)" : ""
        let origin = pending?.origin ?? saved?.origin
        return "\(pending?.title ?? title)\n\(origin?.absoluteString ?? "")\n\n\(names.joined(separator: "\n"))\(geometryNote)"
    }

    private func reload() {
        do {
            saved = try SharedServerConnection.keychain.read()
            pending = try SharedUploadDraft.pending(in: directory)
        } catch { issue = error.localizedDescription }
    }

    private func loadNotes() {
        do {
            notes = try InspectionStore().load(scan.id).notes.filter { !$0.text.isEmpty }
                .map { Note(id: $0.id, text: $0.text) }
            noteIssue = nil
        } catch { noteIssue = "Couldn’t read this scan’s notes." }
    }

    private func start() {
        guard let saved, work == nil else { return }
        let directory = directory, title = title
        let files = SharedUploadDraft.Selection(plan: selected.contains(.plan) ? planURL : nil,
            model: selected.contains(.model) ? scan.photoModelURL : nil,
            mesh: selected.contains(.mesh) ? scan.meshURL : nil,
            noteTexts: notes.filter { selectedNotes.contains($0.id) }.map(\.text))
        progress = "Preparing upload…"
        issue = nil
        work = Task { @MainActor in
            defer { work = nil; progress = nil }
            do {
                let draft: SharedUploadDraft
                if let pending { draft = pending }
                else {
                    draft = try await Task.detached(priority: .userInitiated) {
                        try SharedUploadDraft.prepare(title: title, origin: saved.origin, selection: files, in: directory)
                    }.value
                    pending = draft
                }
                try Task.checkCancellation()
                try await SharedScanClient(connection: saved).upload(draft, directory: directory) { filename in
                    await MainActor.run { progress = "Uploading \(filename)…" }
                }
                completed = draft
                try FileManager.default.removeItem(at: directory)
                pending = nil
            } catch is CancellationError { }
            catch {
                reload()
                issue = error.localizedDescription
            }
        }
    }
}
