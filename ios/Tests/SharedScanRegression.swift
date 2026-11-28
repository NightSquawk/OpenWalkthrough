import Foundation

@main
struct SharedScanRegression {
    static func main() async throws {
        let env = ProcessInfo.processInfo.environment
        let address = env["OW_TEST_ORIGIN"]!, token = env["OW_TEST_TOKEN"]!
        let connection = try SharedServerConnection(address: address, replacementToken: token)
        let equivalent = try SharedServerConnection(address: address + "/", replacementToken: "", previous: connection)
        precondition(connection == equivalent)
        for url in ["http://public.example", "https://user:pass@server.example", "https://server.example/api",
                    "https://server.example?key=hidden", "https://server.example#fragment", "https://server.example:0",
                    "https://server.example:66000", "http://127.0.0.1.example", "http://local%68ost", "https://server.example\\@elsewhere.example"] {
            precondition((try? SharedServerConnection(address: url, replacementToken: token)) == nil)
        }
        for url in ["http://[::1]:8080", "http://localhost:9000", "https://server.example:443/", "https://server.example:9443"] {
            precondition((try? SharedServerConnection(address: url, replacementToken: token)) != nil)
        }
        precondition((try? SharedServerConnection(address: env["OW_REDIRECT_ORIGIN"]!, replacementToken: "", previous: connection)) == nil)
        precondition((try? SharedServerConnection(address: address, replacementToken: "bad\nvalue")) == nil)
        precondition(SharedUploadDraft.cleanedTitle(" \n ") == nil && SharedUploadDraft.cleanedTitle("a\nb") == nil)
        let fm = FileManager.default, root = fm.temporaryDirectory.appending(component: UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let plan = root.appending(component: "local.pdf"), model = root.appending(component: "local.glb")
        let privateFile = root.appending(component: "Property.json")
        try Data("%PDF-synthetic".utf8).write(to: plan)
        try Data(repeating: 71, count: 3 * 1024 * 1024).write(to: model)
        try Data("private-marker".utf8).write(to: privateFile)
        let folder = root.appending(path: "drafts/pending", directoryHint: .isDirectory)
        let none = SharedUploadDraft.Selection(plan: nil, model: nil, mesh: nil, noteTexts: [])
        precondition((try? SharedUploadDraft.prepare(title: "Empty", origin: connection.origin, selection: none, in: folder)) == nil)
        let selection = SharedUploadDraft.Selection(plan: plan, model: model, mesh: nil, noteTexts: ["First note", "Second note"])
        let draft = try SharedUploadDraft.prepare(title: "  Synthetic scan  ", origin: connection.origin, selection: selection, in: folder)
        let pending = try SharedUploadDraft.pending(in: folder)
        precondition(draft.title == "Synthetic scan" && draft == pending)
        precondition(draft.files.map(\.asset) == [.plan, .model, .notes])
        let files = try fm.contentsOfDirectory(atPath: folder.path)
        precondition(Set(files) == ["upload.json", "floor-plan.pdf", "room.glb", "notes.txt"])
        try Data("changed after review".utf8).write(to: plan)
        let client = SharedScanClient(connection: connection)
        try await client.checkConnection()
        let redirect = try SharedServerConnection(address: env["OW_REDIRECT_ORIGIN"]!, replacementToken: token)
        do { try await SharedScanClient(connection: redirect).checkConnection(); fatalError("Followed redirect") }
        catch ScanSharingError.http(307) { }
        do { try await SharedScanClient(connection: redirect).upload(draft, directory: folder) { _ in }; fatalError("Changed destination") }
        catch ScanSharingError.wrongServer { }
        let redirectFolder = root.appending(path: "drafts/redirect", directoryHint: .isDirectory)
        let redirected = try SharedUploadDraft.prepare(title: draft.title, origin: redirect.origin, selection: selection, in: redirectFolder)
        do { try await SharedScanClient(connection: redirect).upload(redirected, directory: redirectFolder) { _ in }; fatalError("Redirected PUT") }
        catch ScanSharingError.http(307) { }
        do { try await client.upload(draft, directory: folder) { _ in }; fatalError("Missed interrupted upload") }
        catch ScanSharingError.http(503) { }
        try await client.upload(pending!, directory: folder) { _ in }
        if let address = env["OW_INTEGRATION_ORIGIN"] {
            let actual = try SharedServerConnection(address: address, replacementToken: token)
            let serverClient = SharedScanClient(connection: actual)
            try await serverClient.checkConnection()
            let snapshot = SharedUploadDraft.Selection(plan: folder.appending(component: SharedAsset.plan.rawValue), model: model,
                                                       mesh: nil, noteTexts: selection.noteTexts)
            let serverFolder = root.appending(path: "drafts/integration", directoryHint: .isDirectory)
            let serverDraft = try SharedUploadDraft.prepare(title: draft.title, origin: actual.origin, selection: snapshot, in: serverFolder)
            try await serverClient.upload(serverDraft, directory: serverFolder) { _ in }
            try await serverClient.upload(serverDraft, directory: serverFolder) { _ in }
        }
        print("PASS explicit destination, fixed files, note selection, redirect refusal, interrupted upload and manifest verification")
    }
}
