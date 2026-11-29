import Darwin
import Foundation

/// The CLI replaces its files atomically. Watch the containing directories so a
/// new inode, a first hook or an external settings change wakes the GUI immediately.
@MainActor
final class UsagePollWakeups {
    private let directories: [URL]
    private var watches: [URL: DispatchSourceFileSystemObject] = [:]
    private var pending = false
    private var sleeper: Task<Void, Never>?

    init(at directory: URL) {
        directories = [directory, directory.appending(path: "HookNotifications"), directory.appending(path: "Credentials")]
        attach()
    }

    private func attach() {
        for directory in directories where watches[directory] == nil {
            let fd = open(directory.path, O_EVTONLY | O_CLOEXEC | O_DIRECTORY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
            source.setEventHandler { [weak self] in
                guard let self, let source = self.watches[directory] else { return }
                if !source.data.intersection([.rename, .delete]).isEmpty {
                    self.watches.removeValue(forKey: directory)?.cancel()
                }
                self.pending = true
                self.sleeper?.cancel()
            }
            source.setCancelHandler { close(fd) }
            watches[directory] = source
            source.resume()
        }
    }

    func wait(until deadline: Date) async {
        attach()
        if !pending {
            // Also cover in-place writes by external clients, unavailable watches and clock changes.
            let fallback: TimeInterval = watches[directories[0]] == nil ? 5 : 60
            let delay = min(fallback, max(1, deadline.timeIntervalSinceNow))
            let sleep = Task<Void, Never> { try? await Task.sleep(for: .seconds(delay), tolerance: .milliseconds(150)) }
            sleeper = sleep
            await withTaskCancellationHandler { await sleep.value } onCancel: { sleep.cancel() }
            sleeper = nil
        }
        if pending { try? await Task.sleep(for: .milliseconds(200)) }
        pending = false
    }

    func stop() {
        sleeper?.cancel()
        for source in watches.values { source.cancel() }
        watches.removeAll()
    }
}
