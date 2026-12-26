#if os(macOS)
import AppStoreConnectKit
import Foundation
import Logging

/// A private copy of the App Store Connect API key, kept for one `altool` run.
///
/// The key grants API access for the whole team, so each run gets its own `0700` directory holding a
/// `0600` `AuthKey_<KEY_ID>.p8`, which `altool` finds through `API_PRIVATE_KEYS_DIR`. A killed process
/// cannot remove its directory. It can be told apart from a running one because the running one holds
/// a lock on it, which the system drops when the process ends, so ``removeAbandoned(in:olderThan:)``
/// removes only what nobody is using.
struct StagedAPIKey {
    static let directoryPrefix = "ascmcp-api-key-"

    /// The directory to give `altool` as `API_PRIVATE_KEYS_DIR`.
    let directory: URL
    private let lock: Int32

    /// Writes the key to a new directory under `root`.
    init(keyID: String, data: Data, root: URL) throws {
        var template = Array(root.appendingPathComponent("\(Self.directoryPrefix)XXXXXX").path.utf8CString)
        let path = template.withUnsafeMutableBufferPointer { buffer in
            buffer.baseAddress.flatMap { mkdtemp($0) }.map { String(cString: $0) }
        }
        guard let path else { throw Self.failure("create a directory for it in \(root.path)") }
        directory = URL(fileURLWithPath: path, isDirectory: true)

        // `O_CLOEXEC` keeps the lock out of child processes, which could outlive this one.
        lock = open(path, O_RDONLY | O_CLOEXEC)
        do {
            guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Self.failure("lock \(path)") }
            try Self.write(data, to: directory.appendingPathComponent("AuthKey_\(keyID).p8"))
        } catch {
            remove()
            throw error
        }
    }

    /// Deletes the key and releases the lock. Call once.
    func remove() {
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            Logger(label: "AppStoreConnectUploadKit.StagedAPIKey")
                .warning("Could not delete the staged API key in \(directory.path): \(error.localizedDescription)")
        }
        if lock >= 0 { close(lock) }
    }

    /// Deletes the directories left under `root` by processes that ended without removing them.
    ///
    /// - Parameter age: Directories changed more recently are kept, since one that was just created may
    ///   not be locked yet.
    static func removeAbandoned(in root: URL, olderThan age: TimeInterval = 60) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names where name.hasPrefix(directoryPrefix) {
            let path = root.appendingPathComponent(name).path
            // `O_NOFOLLOW` and `O_DIRECTORY` leave a link or a file with this name alone.
            let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { continue }
            defer { close(descriptor) }
            var status = stat()
            guard fstat(descriptor, &status) == 0, status.st_uid == getuid(),
                Date().timeIntervalSince1970 - TimeInterval(status.st_mtimespec.tv_sec) >= age,
                flock(descriptor, LOCK_EX | LOCK_NB) == 0
            else { continue }
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    /// Creates the file with its final permissions, so it is never readable by others.
    private static func write(_ data: Data, to url: URL) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw failure("create \(url.path)") }
        do {
            try FileHandle(fileDescriptor: descriptor, closeOnDealloc: true).write(contentsOf: data)
        } catch {
            throw ASCError.invalidConfiguration(
                reason: "Could not stage the API key for altool: failed to write \(url.path): \(error.localizedDescription)")
        }
    }

    /// Call directly after the failed system call, so `errno` is still its error.
    private static func failure(_ action: @autoclosure () -> String) -> ASCError {
        let cause = String(cString: strerror(errno))
        return ASCError.invalidConfiguration(reason: "Could not stage the API key for altool: failed to \(action()): \(cause)")
    }
}
#endif
