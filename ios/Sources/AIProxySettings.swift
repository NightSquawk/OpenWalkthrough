import Foundation
import SwiftUI

struct AIProxySettings: Codable, Equatable {
    static let initial = Self(address: "", model: "", apiKey: "")
    let address: String
    let model: String
    let apiKey: String
    var serviceURL: URL? { address.isEmpty ? nil : URL(string: address) }
    var isPaired: Bool { !apiKey.isEmpty }

    func edited(address: String, model: String, replacementKey: String) throws -> Self {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else { throw PairingError.address }
        let endpoint = try AIInspectionClient.responsesURL(for: url)
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty, model.utf8.count <= 160,
              model.utf8.allSatisfy({ (33...126).contains($0) }) else { throw PairingError.model }
        var key = replacementKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty {
            guard !apiKey.isEmpty else { throw PairingError.key }
            guard let previous = serviceURL, try AIInspectionClient.responsesURL(for: previous) == endpoint else {
                throw PairingError.differentEndpoint
            }
            key = apiKey
        }
        guard key.utf8.count <= 4096, key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw PairingError.key }
        return Self(address: trimmed, model: model, apiKey: key)
    }

    private static let keychain = ConnectionKeychain<Self>(service: "OpenWalkthrough.ai-inspection", account: "proxy-connection")

    static func read() throws -> Self { try keychain.read() ?? initial }
    static func load() -> Self { (try? read()) ?? initial }
    func save() throws { try Self.keychain.save(self) }
    static func forget() throws { try keychain.forget() }

    enum PairingError: LocalizedError {
        case address, model, key, differentEndpoint

        var errorDescription: String? {
            switch self {
            case .address: "Enter the HTTPS address of your CLI Proxy."
            case .model: "Enter a model ID from the proxy’s model list."
            case .key: "Enter the proxy’s client access key."
            case .differentEndpoint: "Enter a client key for the new proxy address."
            }
        }
    }
}

struct AIProxySettingsView: View {
    @State private var saved = AIProxySettings.initial
    @State private var address = AIProxySettings.initial.address
    @State private var model = AIProxySettings.initial.model
    @State private var replacementKey = ""
    @State private var message: String?
    @State private var checking = false
    @State private var loaded = false

    var body: some View {
        Form {
            Section {
                TextField("HTTPS proxy address", text: $address)
                    .textContentType(.URL).keyboardType(.URL)
                TextField("Vision model ID", text: $model)
                if loaded {
                    LabeledContent("Client access key", value: saved.isPaired ? "Saved on this iPhone" : "Setup required")
                }
                SecureField(saved.isPaired ? "New client key (optional)" : "Client access key", text: $replacementKey)
                    .textContentType(.password).privacySensitive()
            } header: { Text("CLI Proxy") } footer: {
                Text("Use the client key from your password manager. The iPhone stores it in Keychain. Connect to the proxy’s network before running a review.")
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .disabled(checking || !loaded)

            Section {
                Button("Save connection") { save() }
                Button {
                    checking = true
                    message = nil
                    Task { await checkConnection() }
                } label: {
                    if checking { ProgressView("Checking connection…") } else { Text("Check connection") }
                }
            } footer: {
                Text("Check connection verifies the model list. Photos are sent only when you select Send in Photos & Notes.")
            }
            .disabled(checking || !loaded)
            if let message { Text(message).font(.callout).accessibilityLabel(message) }
            if saved.isPaired {
                Button("Forget saved connection", role: .destructive) {
                    do { try AIProxySettings.forget(); reload(); message = "Connection removed." }
                    catch { message = error.localizedDescription }
                }
                .disabled(checking || !loaded)
            }
        }
        .navigationTitle("AI photo review")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: reload)
    }

    private func reload() {
        do {
            let value = try AIProxySettings.read()
            saved = value
            address = value.address
            model = value.model
            replacementKey = ""
            loaded = true
        } catch {
            loaded = false
            message = error.localizedDescription
        }
    }

    private func save() {
        do {
            let value = try saved.edited(address: address, model: model, replacementKey: replacementKey)
            try value.save()
            reload()
            message = "Connection saved."
        } catch { message = error.localizedDescription }
    }

    private func checkConnection() async {
        defer { checking = false }
        do {
            let value = try saved.edited(address: address, model: model, replacementKey: replacementKey)
            guard let url = value.serviceURL else { throw AIProxySettings.PairingError.address }
            try await AIInspectionClient().checkConnection(baseURL: url, model: value.model, apiKey: value.apiKey)
            message = value == saved ? "Connected. The proxy lists this model." : "Connected. Tap Save connection to use these settings."
        } catch { message = error.localizedDescription }
    }
}
