import Foundation

/// One locale's metadata as read from disk. A `nil` field had no file and is left untouched.
struct LocalizedMetadata: Sendable {
    let locale: String
    var name: String?
    var subtitle: String?
    var description: String?
    var keywords: String?
    var whatsNew: String?
    var promotionalText: String?

    var hasAppInfoFields: Bool { name != nil || subtitle != nil }

    var hasVersionFields: Bool {
        description != nil || keywords != nil || whatsNew != nil || promotionalText != nil
    }

    /// Whether the only thing to change on the version is its promotional text.
    var changesOnlyPromotionalText: Bool {
        !hasAppInfoFields && description == nil && keywords == nil && whatsNew == nil && promotionalText != nil
    }
}

extension LocalizedMetadata {
    /// Reads every locale directory under `directory`, sorted by locale.
    ///
    /// Hidden entries and plain files at the top level are ignored. A metadata file that does not
    /// exist, or holds only whitespace, leaves its field as it is in App Store Connect, so a push
    /// never clears a field. A locale without any value is left out. Anything that exists but cannot
    /// be read throws, and so does a directory with nothing to push.
    static func snapshot(directory: String) throws -> [LocalizedMetadata] {
        let files = FileManager.default
        var snapshot: [LocalizedMetadata] = []
        for locale in try listing(directory).sorted() where !locale.hasPrefix(".") {
            let localeDirectory = "\(directory)/\(locale)"
            var isDirectory: ObjCBool = false
            guard files.fileExists(atPath: localeDirectory, isDirectory: &isDirectory) else {
                throw ASCError.invalidConfiguration(reason: "Cannot read '\(localeDirectory)'.")
            }
            guard isDirectory.boolValue else { continue }
            let entries = Set(try listing(localeDirectory))

            func text(_ file: String) throws -> String? {
                let path = "\(localeDirectory)/\(file)"
                do {
                    let value = try String(contentsOfFile: path, encoding: .utf8)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    return value.isEmpty ? nil : value
                } catch CocoaError.fileReadNoSuchFile where !entries.contains(file) {
                    return nil
                } catch {
                    throw ASCError.invalidConfiguration(reason: "Cannot read '\(path)': \(error.localizedDescription)")
                }
            }

            let metadata = LocalizedMetadata(
                locale: locale,
                name: try text("name.txt"),
                subtitle: try text("subtitle.txt"),
                description: try text("description.txt"),
                keywords: try text("keywords.txt"),
                whatsNew: try text("release_notes.txt"),
                promotionalText: try text("promotional_text.txt")
            )
            if metadata.hasAppInfoFields || metadata.hasVersionFields { snapshot.append(metadata) }
        }
        guard !snapshot.isEmpty else {
            throw ASCError.invalidConfiguration(
                reason: "No metadata to push: no locale directory under '\(directory)' has a non-empty metadata file.")
        }
        return snapshot
    }

    private static func listing(_ path: String) throws -> [String] {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: path)
        } catch {
            throw ASCError.invalidConfiguration(reason: "Cannot list '\(path)': \(error.localizedDescription)")
        }
    }
}
