import CoreGraphics
import Foundation

private final class MockProxy: URLProtocol, @unchecked Sendable {
    struct Reply {
        let code: Int
        let data: Data
        var header: [String: String] = [:]
    }
    struct Capture {
        let url: URL?
        let method: String?
        let key: String?
        let data: Data
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var reply = Reply(code: 200, data: Data())
    nonisolated(unsafe) private static var captures = [Capture]()

    static func serve(_ reply: Reply) {
        lock.withLock { Self.reply = reply; captures.removeAll() }
    }
    static var requests: [Capture] { lock.withLock { captures } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream, data.isEmpty {
            stream.open()
            defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&bytes, maxLength: bytes.count)
                if count <= 0 { break }
                data.append(contentsOf: bytes.prefix(count))
            }
        }
        let captured = Capture(url: request.url, method: request.httpMethod, key: request.value(forHTTPHeaderField: "Authorization"), data: data)
        let reply = Self.lock.withLock { Self.captures.append(captured); return Self.reply }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.code, httpVersion: "HTTP/1.1", headerFields: reply.header)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main
struct AIInspectionClientRegression {
    static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockProxy.self]
        let proxy = AIInspectionClient(configuration: config)
        let base = URL(string: "https://proxy.example/v1")!
        let key = "synthetic-client", model = "fixture"
        let jpeg = Data([0xff, 0xd8, 0xaa, 0xff, 0xd9])
        let labelled = #"{"building":"Main house","level":"Downstairs","measuredFixtures":[{"label":"Sink","reference":"F3"}],"room":"Second bathroom"}"#
        let images = [AIInspectionImage(id: "V01", jpeg: jpeg), AIInspectionImage(id: "V12", jpeg: jpeg, contextJSON: labelled)]

        func call(_ input: [AIInspectionImage] = images) async throws -> [AIInspectionFinding] {
            try await proxy.review(baseURL: base, model: model, apiKey: key, images: input)
        }
        func expectError(_ text: String, _ run: () async throws -> Void) async {
            do { try await run(); preconditionFailure("Expected an error including \(text)") }
            catch { precondition(error.localizedDescription.localizedCaseInsensitiveContains(text), "Unexpected error: \(error)") }
        }
        func envelope(_ rows: [[String: Any]], status: String = "completed") throws -> Data {
            let text = try JSONSerialization.data(withJSONObject: ["findings": rows])
            return try JSONSerialization.data(withJSONObject: ["status": status, "output": [["type": "message", "role": "assistant", "content": [["type":"output_text", "text":String(decoding: text, as: UTF8.self)]]]]])
        }
        let row: [String: Any] = ["tileID": "V12", "category": "Chipped surface", "observation": "A shallow notch has a broken edge.",
                                  "fixtureReference": "F3", "box": ["x": 0.4, "y": 0.1, "width": 0.2, "height": 0.25]]
        MockProxy.serve(.init(code: 200, data: try envelope([row])))
        let findings = try await call()
        precondition(findings.count == 1 && findings[0].tileID == "V12" && findings[0].fixtureReference == "F3" &&
                     findings[0].region == CGRect(x: 0.4, y: 0.1, width: 0.2, height: 0.25))
        let request = MockProxy.requests.first!
        precondition(MockProxy.requests.count == 1 && request.url?.path == "/v1/responses" && request.method == "POST" && request.key == "Bearer synthetic-client")
        let body = try JSONSerialization.jsonObject(with: request.data) as! [String: Any]
        let input = body["input"] as! [[String: Any]]
        let parts = input[0]["content"] as! [[String: String]]
        precondition(parts.count == 4 && parts[0]["text"] == "Tile V01\n{}" && parts[2]["text"] == "Tile V12\n" + labelled)
        precondition(parts[1]["image_url"] == "data:image/jpeg;base64," + jpeg.base64EncodedString())
        precondition(body["store"] as? Bool == false && body["tools"] == nil && body["max_output_tokens"] as? Int == 1800)
        MockProxy.serve(.init(code: 200, data: try envelope([])))
        let blank = try await call(); precondition(blank.isEmpty)

        var badID = row; badID["tileID"] = "V99"
        var badBox = row; badBox["box"] = ["x": 0.9, "y": 0.8, "width": 1, "height": -1]
        var badCategory = row; badCategory["category"] = "Unknown"
        for rows in [[badID], [badBox], [badCategory], Array(repeating: row, count: 9)] {
            MockProxy.serve(.init(code: 200, data: try envelope(rows)))
            await expectError("unreadable") { _ = try await call() }
            precondition(MockProxy.requests.count == 1)
        }
        MockProxy.serve(.init(code: 200, data: try envelope([], status: "incomplete")))
        await expectError("complete") { _ = try await call() }
        MockProxy.serve(.init(code: 429, data: Data("sensitive upstream detail".utf8)))
        await expectError("usage limit") { _ = try await call() }; precondition(MockProxy.requests.count == 1)
        MockProxy.serve(.init(code: 401, data: Data()))
        await expectError("client key") { _ = try await call() }
        MockProxy.serve(.init(code: 307, data: Data(), header: ["Location": "https://other.example/v1/responses"]))
        await expectError("redirect") { _ = try await call() }; precondition(MockProxy.requests.count == 1)
        MockProxy.serve(.init(code: 200, data: Data(repeating: 32, count: 256 * 1024 + 1)))
        await expectError("size limit") { _ = try await call() }
        MockProxy.serve(.init(code: 200, data: Data()))
        for batch in [[], Array(repeating: images[0], count: 13), [images[0], images[0]], [AIInspectionImage(id: "V01", jpeg: Data(repeating: 0xff, count: 100_001))]] {
            await expectError("selection") { _ = try await call(batch) }
        }
        for invalid in ["http://proxy.example/v1", "https://user@proxy.example/v1", "https://proxy.example/v1?key=x", "https://proxy.example/extra", "https://proxy.example/v1#fragment"] {
            await expectError("HTTPS") { _ = try await proxy.review(baseURL: URL(string: invalid)!, model: model, apiKey: key, images: images) }
        }
        precondition(MockProxy.requests.isEmpty)
        for valid in ["https://proxy.example", "https://proxy.example/v1/", "https://proxy.example/v1/responses"] {
            let endpoint = try AIInspectionClient.responsesURL(for: URL(string: valid)!)
            precondition(endpoint.path == "/v1/responses")
        }
        MockProxy.serve(.init(code: 200, data: Data(#"{"data":[{"id":"fixture"}]}"#.utf8)))
        try await proxy.checkConnection(baseURL: base, model: model, apiKey: key)
        precondition(MockProxy.requests.count == 1 && MockProxy.requests[0].url?.path == "/v1/models" && MockProxy.requests[0].method == "GET" && MockProxy.requests[0].data.isEmpty)
        await expectError("absent") { try await proxy.checkConnection(baseURL: base, model: "unknown", apiKey: key) }
        print("AI inspection request, response, limits, errors and connection regression passed")
    }
}
