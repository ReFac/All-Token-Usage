import Darwin
import Foundation

struct DiskStore: Sendable {
    private let paths: AppPaths

    init(paths: AppPaths) { self.paths = paths }

    struct FileRevision: Hashable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanoseconds: Int
    }

    func revision(_ name: String) -> FileRevision? {
        var info = stat()
        guard stat(paths.dataDirectory.appending(path: name).path, &info) == 0 else { return nil }
        return FileRevision(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                            seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }

    func read<Value: Decodable>(_ name: String, default value: @autoclosure () -> Value) throws -> Value {
        let url = paths.dataDirectory.appending(path: name)
        guard FileManager.default.fileExists(atPath: url.path) else { return value() }
        return try JSONDecoder().decode(Value.self, from: Data(contentsOf: url, options: .mappedIfSafe))
    }

    func withExclusiveLock<Value>(_ body: () throws -> Value) throws -> Value {
        try FileManager.default.createDirectory(
            at: paths.dataDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let lock = open(paths.dataDirectory.appending(path: ".lock").path, O_CREAT | O_RDWR, 0o600)
        guard lock >= 0 else { throw UsageError.operation("Unable to open the data lock.") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw UsageError.operation("Unable to lock the data store.") }
        defer { flock(lock, LOCK_UN) }
        return try body()
    }

    func writeLocked<Value: Encodable>(_ value: Value, to name: String) throws {
        let url = paths.dataDirectory.appending(path: name)
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func mutate<Value: Codable & Equatable>(
        _ name: String, default value: @autoclosure () -> Value, update: (inout Value) throws -> Void
    ) throws -> Value {
        try withExclusiveLock {
            let original = try read(name, default: value())
            var edited = original
            try update(&edited)
            if edited != original { try writeLocked(edited, to: name) }
            return edited
        }
    }
}
