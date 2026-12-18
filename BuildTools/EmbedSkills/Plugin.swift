import Foundation
import PackagePlugin

@main
struct EmbedSkills: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        let root = context.package.directoryURL.appending(path: "plugins/app-store-connect/skills")
        let inputs = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .sorted { $0.path < $1.path }.map { $0.appending(path: "SKILL.md") }
        let output = context.pluginWorkDirectoryURL.appending(path: "EmbeddedSkills.swift")
        return [
            .buildCommand(
                displayName: "Embed MCP skills", executable: try context.tool(named: "SkillGenerator").url,
                arguments: [output.path] + inputs.map(\.path), inputFiles: inputs, outputFiles: [output])
        ]
    }
}
