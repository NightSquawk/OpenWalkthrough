import Foundation

struct SharedServerConnection: Codable, Equatable, Sendable {
    let origin: URL
    let token: String

    init(address: String, replacementToken: String, previous: Self? = nil) throws {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.contains("\\"), !address.contains("%"),
              address.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              var parts = URLComponents(string: address), let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              ["", "/"].contains(parts.path), parts.port.map({ (1...65535).contains($0) }) ?? true else {
            throw ScanSharingError.address
        }
        let scheme = parts.scheme?.lowercased()
        let loopback = ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host)
        guard scheme == "https" || (scheme == "http" && loopback) else { throw ScanSharingError.address }
        parts.scheme = scheme
        parts.host = host
        parts.path = ""
        if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
        guard let url = parts.url else { throw ScanSharingError.address }
        origin = url
        let value = replacementToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty, let previous {
            guard url == previous.origin else { throw ScanSharingError.newToken }
            token = previous.token
        } else { token = value }
        guard !token.isEmpty, token.utf8.count <= 4096, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw ScanSharingError.token
        }
    }
}

enum ScanSharingError: LocalizedError {
    case address, token, newToken, title, noFiles, localFiles, wrongServer, reply, network, http(Int)

    var errorDescription: String? {
        switch self {
        case .address: "Enter the server’s HTTPS origin, including its port if needed. HTTP is available for loopback only."
        case .token: "Enter the server’s bearer token."
        case .newToken: "Enter a bearer token for the new server address."
        case .title: "Enter a shared title of up to 512 UTF-8 bytes without control characters."
        case .noFiles: "Select at least one available file or note."
        case .localFiles: "Couldn’t read the selected files or prepare the local upload. Check the files and free space on this device."
        case .wrongServer: "Configure the original server to resume this upload."
        case .reply: "The server returned an unexpected scan or file list."
        case .network: "Couldn’t reach the server. Check the network, server address and certificate."
        case .http(300...399): "The server redirected the request. Configure its final address."
        case .http(401), .http(403): "The server denied access. Check the configured bearer token."
        case .http(409), .http(412): "The server copy has changed. Review it before creating another share."
        case .http(413): "A file exceeds the server’s upload limit."
        case .http(let code): "The server returned HTTP \(code)."
        }
    }
}

struct SharedScanClient {
    struct RemoteScan: Decodable {
        let id: String
        let title: String
        let files: [File]
        struct File: Decodable { let name: String; let size: Int64 }
    }

    let connection: SharedServerConnection

    private func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 1800
        return URLSession(configuration: config, delegate: RefuseHTTPRedirects(), delegateQueue: nil)
    }

    private func request(_ method: String, path: [String]) -> URLRequest {
        let base = connection.origin.appending(path: "api/v1/scans")
        let url = path.reduce(base) { $0.appending(component: $1) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        request.setValue("Bearer \(connection.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private func send(_ request: URLRequest, via session: URLSession, limit: Int = 65_536) async throws -> Data {
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw ScanSharingError.reply }
            guard (200..<300).contains(http.statusCode) else { throw ScanSharingError.http(http.statusCode) }
            guard response.expectedContentLength <= limit else { throw ScanSharingError.reply }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw ScanSharingError.reply }
                data.append(byte)
            }
            return data
        } catch is URLError {
            try Task.checkCancellation()
            throw ScanSharingError.network
        }
    }

    func checkConnection() async throws {
        struct Library: Decodable { let scans: [RemoteScan] }
        let session = session()
        defer { session.invalidateAndCancel() }
        let data = try await send(request("GET", path: []), via: session, limit: 8 * 1024 * 1024)
        guard (try? JSONDecoder().decode(Library.self, from: data)) != nil else { throw ScanSharingError.reply }
    }

    func upload(_ draft: SharedUploadDraft, directory: URL,
                progress: @Sendable (String) async -> Void) async throws {
        guard draft.origin == connection.origin else { throw ScanSharingError.wrongServer }
        let session = session()
        defer { session.invalidateAndCancel() }
        let id = draft.id.uuidString.lowercased()
        var create = request("POST", path: [])
        create.setValue("application/json", forHTTPHeaderField: "Content-Type")
        create.httpBody = try JSONEncoder().encode(["id": id, "title": draft.title])
        let data = try await send(create, via: session)
        guard let created = try? JSONDecoder().decode(RemoteScan.self, from: data), created.id == id,
              created.title == draft.title else { throw ScanSharingError.reply }
        for file in draft.files {
            try Task.checkCancellation()
            await progress(file.asset.rawValue)
            let source = directory.appending(component: file.asset.rawValue)
            guard try SharedUploadDraft.size(of: source) == file.size, let stream = InputStream(url: source) else {
                throw ScanSharingError.localFiles
            }
            var put = request("PUT", path: [id, "files", file.asset.rawValue])
            put.httpBodyStream = stream
            put.setValue(String(file.size), forHTTPHeaderField: "Content-Length")
            put.setValue(file.asset.mimeType, forHTTPHeaderField: "Content-Type")
            _ = try await send(put, via: session)
        }
        let manifest = try await send(request("GET", path: [id]), via: session)
        guard let remote = try? JSONDecoder().decode(RemoteScan.self, from: manifest),
              remote.id == id, remote.title == draft.title, draft.files.allSatisfy({ file in
                  remote.files.contains { $0.name == file.asset.rawValue && $0.size == file.size }
              }) else { throw ScanSharingError.reply }
    }
}
