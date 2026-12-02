import Foundation

struct CodexTurn: Decodable, Sendable {
    let conversationID: String
    let parentConversationID: String?
    let project: String?
    let model: String?
    let timestamp: Date
    let running: Bool

    var key: ConversationKey { ConversationKey(provider: .codex, conversationID: conversationID, origin: nil) }
}
