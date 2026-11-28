public struct AppSettingsStore: Sendable {
    private let disk: DiskStore

    public init(paths: AppPaths) {
        disk = DiskStore(paths: paths)
    }

    public func read() throws -> AppSettings {
        try disk.read("settings.json", default: AppSettings())
    }

    public func update(_ change: (inout AppSettings) throws -> Void) throws -> AppSettings {
        try disk.mutate("settings.json", default: AppSettings()) { settings in
            try change(&settings)
            try settings.validate()
        }
    }
}
