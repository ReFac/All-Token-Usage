import Foundation
import LocalAuthentication
import Security

enum AccountKeychain {
    enum ReadResult {
        case data(Data)
        case denied
        case unavailable
    }

    private static let lock = NSLock()

    static func read(service: String, account: String? = nil, allowPrompt: Bool = false) -> ReadResult {
        lock.withLock {
            // Legacy Keychain ACLs use process-wide interaction settings.
            var previous = DarwinBoolean(true)
            guard SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess,
                  SecKeychainSetUserInteractionAllowed(allowPrompt) == errSecSuccess else { return .unavailable }
            defer { _ = SecKeychainSetUserInteractionAllowed(previous.boolValue) }
            let authentication = LAContext()
            authentication.interactionNotAllowed = !allowPrompt
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
                kSecUseAuthenticationContext as String: authentication,
            ]
            query[kSecAttrAccount as String] = account

            var result: CFTypeRef?
            switch SecItemCopyMatching(query as CFDictionary, &result) {
            case errSecSuccess:
                return (result as? Data).map(ReadResult.data) ?? .unavailable
            case errSecAuthFailed, errSecInteractionNotAllowed, errSecUserCanceled:
                return .denied
            default:
                return .unavailable
            }
        }
    }
}
