import CoreFoundation
import Foundation

typealias JSONObject = [String: Any]

enum JSONFields {
    static func integer(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return Int64(number.stringValue)
        }
        if let string = value as? String { return Int64(string) }
        return nil
    }

    static func date(_ value: Any?) -> Date? {
        if let string = value as? String {
            if let parsed = try? Date(string, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) {
                return parsed
            }
            if let parsed = try? Date(string, strategy: .iso8601) { return parsed }
        }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite {
            let seconds = number.doubleValue
            return Date(timeIntervalSince1970: abs(seconds) > 100_000_000_000 ? seconds / 1000 : seconds)
        }
        return nil
    }

    static func object(_ data: Data) throws -> JSONObject {
        guard let result = try JSONSerialization.jsonObject(with: data) as? JSONObject else {
            throw UsageError.invalidData("需要 JSON 对象")
        }
        return result
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

final class ScanContext {
    let home: URL
    let environment: [String: String]
    init(home: URL, environment: [String: String]) {
        self.home = home
        self.environment = environment
    }

    func directory(_ path: String, environment variable: String? = nil) -> URL {
        guard let variable, let override = environment[variable], !override.isEmpty else {
            return home.appending(path: path, directoryHint: .isDirectory)
        }
        if override.hasPrefix("~/") {
            return home.appending(path: String(override.dropFirst(2)), directoryHint: .isDirectory)
        }
        if !override.hasPrefix("/") {
            return home.appending(path: override, directoryHint: .isDirectory)
        }
        return URL(filePath: override, directoryHint: .isDirectory)
    }
}

public enum UsageError: LocalizedError, Sendable {
    case invalidData(String)
    case operation(String)

    public var errorDescription: String? {
        switch self {
        case .invalidData(let text), .operation(let text): text
        }
    }
}
