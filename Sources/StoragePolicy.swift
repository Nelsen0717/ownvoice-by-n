import Foundation

/// Only measures app-owned audio folders. Never deletes files or follows symlinks.
struct VoiceStorageSnapshot {
    var recordings: Int64 = 0
    var candidates: Int64 = 0
    var exports: Int64 = 0
    var freeBytes: Int64?
    var complete = true
    var audioBytes: Int64 { recordings + candidates + exports }
    static let recordingReserve: Int64 = 24_000 * 2 * 600 + 1_048_576
    static let minimumFree: Int64 = 512 * 1_048_576

    func canKeepNextRecording(budget: Int64) -> Bool {
        complete && audioBytes + Self.recordingReserve <= budget
    }

    static func measure(at root: URL) -> Self {
        var result = Self()
        func size(_ relative: String) -> Int64 {
            let directory = root.resolvingSymlinksInPath().appendingPathComponent(relative).standardizedFileURL
            let manager = FileManager.default
            guard manager.fileExists(atPath: directory.path) else { return 0 }
            guard directory.resolvingSymlinksInPath() == directory else { result.complete = false; return 0 }
            guard let info = try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]),
                  info.isSymbolicLink != true else { result.complete = false; return 0 }
            guard let iterator = manager.enumerator(at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                options: [], errorHandler: { _, _ in result.complete = false; return true }) else {
                result.complete = false; return 0
            }
            var total: Int64 = 0
            for case let url as URL in iterator {
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) else {
                    result.complete = false; continue
                }
                if values.isSymbolicLink == true { iterator.skipDescendants(); continue }
                if values.isRegularFile == true { total += Int64(values.fileSize ?? 0) }
            }
            return total
        }
        result.recordings = size("recordings")
        result.candidates = size("voice-bank/clips")
        result.exports = size("exports")
        if let attributes = try? FileManager.default.attributesOfFileSystem(forPath: root.path),
           let free = attributes[.systemFreeSize] as? NSNumber { result.freeBytes = free.int64Value }
        return result
    }

    static func display(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)
    }
}
