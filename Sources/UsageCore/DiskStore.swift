import Darwin
import Foundation

struct DiskStore: Sendable {
    private let paths: AppPaths

    init(paths: AppPaths) { self.paths = paths }

    func read<Value: Decodable>(_ name: String, default value: @autoclosure () -> Value) throws -> Value {
        let url = paths.dataDirectory.appending(path: name)
        guard FileManager.default.fileExists(atPath: url.path) else { return value() }
        return try JSONDecoder().decode(Value.self, from: Data(contentsOf: url))
    }

    func mutate<Value: Codable & Equatable>(
        _ name: String, default value: @autoclosure () -> Value, update: (inout Value) throws -> Void
    ) throws -> Value {
        try FileManager.default.createDirectory(
            at: paths.dataDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let lock = open(paths.dataDirectory.appending(path: ".lock").path, O_CREAT | O_RDWR, 0o600)
        guard lock >= 0 else { throw UsageError.operation("Unable to open the data lock.") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw UsageError.operation("Unable to lock the data store.") }
        defer { flock(lock, LOCK_UN) }
        let original = try read(name, default: value())
        var edited = original
        try update(&edited)
        if edited != original {
            let url = paths.dataDirectory.appending(path: name)
            try JSONEncoder().encode(edited).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        return edited
    }
}
