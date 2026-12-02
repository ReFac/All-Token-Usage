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
}
