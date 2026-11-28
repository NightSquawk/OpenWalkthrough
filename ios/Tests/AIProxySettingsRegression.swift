import Foundation

@main
struct AIProxySettingsRegression {
    static func main() throws {
        precondition(AIProxySettings.initial.address.isEmpty && AIProxySettings.initial.model.isEmpty && !AIProxySettings.initial.isPaired)
        let base = "https://inspection.example/v1"
        let other = "https://other.example/v1"
        let saved = try AIProxySettings.initial.edited(address: base, model: "vision", replacementKey: "test-placeholder")
        precondition(saved.isPaired)
        let modelChange = try saved.edited(address: base, model: "  vision-2 ", replacementKey: "")
        precondition(modelChange.apiKey == saved.apiKey && modelChange.model == "vision-2")
        let equivalent = try saved.edited(address: "https://inspection.example", model: "vision", replacementKey: "")
        precondition(equivalent.apiKey == saved.apiKey)
        for address in [other, "https://inspection.example:444/v1", "http://inspection.example/v1", "https://user@inspection.example/v1"] {
            precondition((try? saved.edited(address: address, model: "vision", replacementKey: "")) == nil)
        }
        let newHost = try saved.edited(address: other, model: "vision", replacementKey: "new-test-placeholder")
        precondition(newHost.address == other && newHost.apiKey != saved.apiKey)
        precondition((try? saved.edited(address: base, model: " ", replacementKey: "")) == nil)
        precondition((try? saved.edited(address: base, model: "vision", replacementKey: "invalid\nkey")) == nil)
        precondition((try? AIProxySettings.initial.edited(address: base, model: "vision", replacementKey: "")) == nil)
        print("AI pairing validation and credential destination regression passed")
    }
}
