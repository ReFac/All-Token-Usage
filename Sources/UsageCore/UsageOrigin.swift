import Foundation

public enum UsageOrigin: Hashable, Sendable, Codable {
    case all, local, remote(String)

    public var storageValue: String {
        switch self {
        case .all: "all"
        case .local: "local"
        case .remote(let host): "remote:" + host
        }
    }

    public init?(storageValue: String) {
        switch storageValue {
        case "all": self = .all
        case "local": self = .local
        default:
            let prefix = "remote:"
            guard storageValue.hasPrefix(prefix), storageValue.count > prefix.count else { return nil }
            self = .remote(String(storageValue.dropFirst(prefix.count)))
        }
    }

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        guard let origin = Self(storageValue: try value.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: value, debugDescription: "Invalid usage host")
        }
        self = origin
    }

    public func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encode(storageValue)
    }

    public func includes(_ record: UsageRecord) -> Bool {
        includes(record.origin)
    }

    public func includes(_ source: String?) -> Bool {
        switch self {
        case .all: true
        case .local: source == nil
        case .remote(let host): source == host
        }
    }

    public func title(_ language: AppLanguage) -> String {
        switch self {
        case .all: language.text("All hosts", "所有主机")
        case .local: language.text("This Mac", "本机")
        case .remote(let host): host
        }
    }

    public func available(in remoteOrigins: [String]) -> Self {
        if case .remote(let host) = self, !remoteOrigins.contains(host) { return .all }
        return self
    }
}
