import SwiftUI

extension SharedServerConnection {
    static let keychain = ConnectionKeychain<Self>(service: "OpenWalkthrough.sharing", account: "server-connection")
}

struct SharedServerSettingsView: View {
    @State private var saved: SharedServerConnection?
    @State private var address = ""
    @State private var token = ""
    @State private var message: String?
    @State private var loaded = false
    @State private var checking = false

    var body: some View {
        Form {
            Section {
                TextField("HTTPS server address", text: $address)
                    .textContentType(.URL).keyboardType(.URL)
                SecureField(saved == nil ? "Bearer token" : "Replacement token (optional)", text: $token)
                    .textContentType(.password).privacySensitive()
            } header: { Text("Self-hosted server") } footer: {
                Text("Enter the server origin without an API path. The address and token are saved together in this device’s Keychain.")
            }
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            if let saved { LabeledContent("Saved server", value: saved.origin.absoluteString) }
            Section {
                Button("Save connection") {
                    do {
                        let connection = try configured()
                        try SharedServerConnection.keychain.save(connection)
                        reload()
                        message = "Connection saved."
                    } catch { message = error.localizedDescription }
                }
                Button {
                    checking = true
                    message = nil
                    Task {
                        defer { checking = false }
                        do {
                            let connection = try configured()
                            try await SharedScanClient(connection: connection).checkConnection()
                            message = connection == saved ? "Connected to the scan library." : "Connected. Save to use this server."
                        } catch { message = error.localizedDescription }
                    }
                } label: {
                    if checking { ProgressView("Checking server…") } else { Text("Check connection") }
                }
                if saved != nil {
                    Button("Forget connection", role: .destructive) {
                        do { try SharedServerConnection.keychain.forget(); reload(); message = "Connection removed." }
                        catch { message = error.localizedDescription }
                    }
                }
            } footer: { Text("Checking reads the library on the address shown above. Share files from a saved visit’s Files screen.") }
            if let message { Text(message).font(.callout) }
        }
        .disabled(checking || !loaded)
        .navigationTitle("Sharing server")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: reload)
    }

    private func configured() throws -> SharedServerConnection {
        try SharedServerConnection(address: address, replacementToken: token, previous: saved)
    }

    private func reload() {
        do {
            saved = try SharedServerConnection.keychain.read()
            address = saved?.origin.absoluteString ?? ""
            token = ""
            loaded = true
        } catch {
            loaded = false
            message = error.localizedDescription
        }
    }
}
