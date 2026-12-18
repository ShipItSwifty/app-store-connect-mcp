import Foundation
import MCP

actor WriteConfirmation {
    private struct Pending {
        let name: String
        let arguments: [String: Value]
        let expires: ContinuousClock.Instant
    }

    private var pending: [String: Pending] = [:]

    func check(_ call: CallTool.Parameters, supported: Bool) throws -> CallTool.Result? {
        guard supported else { return .error("Write confirmation requires a client with form elicitation.") }
        let args = call.arguments ?? [:]
        pending = pending.filter { $0.value.expires > .now }
        if call.requestState != nil || call.inputResponses != nil {
            guard let id = call.requestState, let request = pending.removeValue(forKey: id),
                request.name == call.name, request.arguments == args,
                let answer = call.inputResponses?["approval"]?.elicitation, answer.action == .accept,
                answer.content?["confirm"]?.boolValue == true
            else { return .error("Write cancelled. A fresh confirmation is required.") }
            return nil
        }
        guard pending.count < 64 else { return .error("Too many outstanding confirmations.") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let details = String(decoding: try encoder.encode(args), as: UTF8.self)
        let id = UUID().uuidString
        pending[id] = Pending(name: call.name, arguments: args, expires: .now.advanced(by: .seconds(300)))
        return .inputRequired(
            .requests(
                [
                    "approval": .elicitation(
                        message: "Run \(call.name) in App Store Connect with these arguments?\n\(details)",
                        requestedSchema: .init(properties: ["confirm": ["type": "boolean"]], requiredProperties: ["confirm"]))
                ], requestState: id))
    }
}
