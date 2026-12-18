import Foundation

let arguments = CommandLine.arguments
let entries = try arguments.dropFirst(2).map { path in
    let name = URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent
    let text = try String(contentsOfFile: path, encoding: .utf8)
    return "    (\(String(reflecting: name)), \(String(reflecting: text))),"
}
let source = "let embeddedSkills: [(String, String)] = [\n" + entries.joined(separator: "\n") + "\n]\n"
try source.write(toFile: arguments[1], atomically: true, encoding: .utf8)
