import Foundation
import MCP

#if canImport(FoundationModels)
import FoundationModels
#endif

enum LocalSummary {
    static let tool = MCP.Tool(
        name: "asc_summarize_on_device",
        description: "Explain a supplied diagnostic excerpt with the on-device Apple model. No network fallback.",
        inputSchema: DiagnosticSummary.sampling.inputSchema,
        annotations: [.readOnly])

    static func available(enabled: Bool) -> Bool {
        guard enabled else { return false }
        #if canImport(FoundationModels) && os(macOS)
        if #available(macOS 26, *) {
            return SystemLanguageModel.default.isAvailable
        }
        #endif
        return false
    }

    static func summarize(_ params: CallTool.Parameters) async throws -> CallTool.Result {
        #if canImport(FoundationModels) && os(macOS)
        if #available(macOS 26, *), SystemLanguageModel.default.isAvailable {
            let text = try DiagnosticSummary.excerpt(params)
            let session = LanguageModelSession(instructions: DiagnosticSummary.instructions)
            let response = try await session.respond(to: text)
            return .text(response.content)
        }
        #endif
        return .error("The on-device model is unavailable.")
    }
}
