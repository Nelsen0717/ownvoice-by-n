import Foundation

enum LocalHistory {
    static func save<T: Encodable>(_ entries: T, to path: URL) throws {
        let bytes = try JSONEncoder().encode(entries)
        try bytes.write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }
}
