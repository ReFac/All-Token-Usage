import Foundation

public enum GrokAdapter {
    public static func parseCapture(_ url: URL) throws -> [UsageRecord] {
        try RustCollector.transcript(url, format: "grok-capture-native")
    }
}

public enum CursorAdapter {
    public static func parseCapture(_ url: URL) throws -> [UsageRecord] {
        try RustCollector.transcript(url, format: "cursor-native")
    }
}
