import CommonCrypto
import Foundation
import SQLite3

enum CursorAccountLogin {
    struct Session: Sendable {
        let cookie: String
        let subject: String?
        let plan: String?
    }

    enum Lookup: Sendable {
        case active(Session)
        case accessDenied
        case expired
        case missing
    }

    private struct DesktopState {
        var storedToken: String?
        var plan: String?
        var email: String?
    }

    private enum Token {
        case active(Session)
        case expired
        case unknown
    }

    private static let sessionCookie = "WorkosCursorSessionToken"
    private static let safeStoragePrefix = "cursor-safe-storage:v1:"

    private actor RecentGrant {
        static let shared = RecentGrant()
        private var grant: (home: URL, session: Session, expiresAt: Date)?

        func session(home: URL) -> Session? {
            guard let grant else { return nil }
            guard grant.expiresAt > Date() else { self.grant = nil; return nil }
            return grant.home == home.standardizedFileURL ? grant.session : nil
        }

        func remember(_ session: Session, home: URL) {
            grant = (home.standardizedFileURL, session, Date().addingTimeInterval(120))
        }
    }

    static func lookup(home: URL, environment: [String: String], allowPrompt: Bool) async -> Lookup {
        // An explicit cookie belongs to its own account and must never populate a native sign-in grant.
        let native = environment["CURSOR_USAGE_COOKIE"]?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty == nil
        if native, let session = await RecentGrant.shared.session(home: home) { return .active(session) }
        let result = await Task.detached(priority: .utility) { find(home: home, environment: environment, allowPrompt: allowPrompt) }.value
        if allowPrompt, native, case let .active(session) = result {
            await RecentGrant.shared.remember(session, home: home)
        }
        return result
    }

    static func find(home: URL, environment: [String: String], allowPrompt: Bool) -> Lookup {
        if let cookie = CodingPlanQuotaProbe.cookieHeader(environment["CURSOR_USAGE_COOKIE"], requiring: sessionCookie) {
            let supplied = cookie.split(separator: ";").lazy.map { $0.trimmingCharacters(in: .whitespaces) }
                .first(where: { $0.hasPrefix(sessionCookie + "=") })
            let jwt = supplied.map { String($0.dropFirst(sessionCookie.count + 1)) }?
                .removingPercentEncoding?.components(separatedBy: "::").last
            if case let .active(decoded) = parseToken(jwt, plan: nil) {
                return .active(Session(cookie: cookie, subject: decoded.subject, plan: nil))
            }
            return .active(Session(cookie: cookie, subject: nil, plan: nil))
        }

        var expired = false
        var denied = false
        func use(_ token: Token) -> Session? {
            switch token {
            case let .active(session): return session
            case .expired: expired = true
            case .unknown: break
            }
            return nil
        }
        func readKey(service: String, account: String? = nil, prompt: Bool = false) -> Data? {
            switch AccountKeychain.read(service: service, account: account, allowPrompt: prompt) {
            case let .data(data): return data
            case .denied: denied = true
            case .unavailable: break
            }
            return nil
        }

        let cliService = "cursor-access-token"
        let cliAccount = "cursor-user"
        if let data = readKey(service: cliService, account: cliAccount),
           let session = use(parseToken(String(data: data, encoding: .utf8), plan: nil)) {
            return .active(session)
        }
        let context = ScanContext(home: home, environment: environment)
        let configs = [context.directory(".cursor", environment: "CURSOR_CONFIG_DIR"),
                       context.directory(".config", environment: "XDG_CONFIG_HOME").appending(path: "cursor")]
        for config in configs {
            if let data = try? Data(contentsOf: config.appending(path: "auth.json")),
               let auth = try? JSONFields.object(data),
               let session = use(parseToken((auth["accessToken"] ?? auth["access_token"]) as? String, plan: nil)) {
                return .active(session)
            }
        }

        let db = home.appending(path: "Library/Application Support/Cursor/User/globalStorage/state.vscdb")
        let desktop = readDesktopState(db)
        let encrypted = desktop.storedToken?.hasPrefix(safeStoragePrefix) == true
        if let stateToken = desktop.storedToken, !encrypted,
           let session = use(parseToken(stateToken, plan: desktop.plan)) { return .active(session) }

        // Ask only as a direct result of the user's explicit account-connect action.
        if let blob = desktop.storedToken, encrypted,
           let key = readKey(service: "Cursor Safe Storage", prompt: allowPrompt),
           let data = Data(base64Encoded: String(blob.dropFirst(safeStoragePrefix.count))),
           let session = use(parseToken(decryptSafeStorage(data, password: key), plan: desktop.plan)) {
            return .active(session)
        }
        if allowPrompt && !encrypted,
           let data = readKey(service: cliService, account: cliAccount, prompt: true),
           let session = use(parseToken(String(data: data, encoding: .utf8), plan: nil)) {
            return .active(session)
        }
        if denied { return .accessDenied }
        if expired { return .expired }
        return .missing
    }

    private static func parseToken(_ source: String?, plan: String?) -> Token {
        guard let raw = source?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else { return .unknown }
        let segments = raw.split(separator: ".", omittingEmptySubsequences: false)
        let jwtAlphabet = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        guard segments.count == 3, segments.allSatisfy({ segment in
            !segment.isEmpty && String(segment).rangeOfCharacter(from: jwtAlphabet.inverted) == nil
        }) else { return .unknown }
        var payload = segments[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        guard let data = Data(base64Encoded: payload), let object = try? JSONFields.object(data),
              let subject = (object["sub"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
              let encodedSubject = subject.addingPercentEncoding(withAllowedCharacters: unreserved) else { return .unknown }
        if let expiry = JSONFields.date(object["exp"]), expiry <= Date() { return .expired }
        return .active(Session(cookie: "\(sessionCookie)=\(encodedSubject)%3A%3A\(raw)", subject: subject, plan: plan))
    }

    static func visibleSignIn(home: URL, environment: [String: String]) -> (signedIn: Bool, name: String?) {
        if CodingPlanQuotaProbe.cookieHeader(environment["CURSOR_USAGE_COOKIE"], requiring: sessionCookie) != nil {
            return (true, nil)
        }
        let context = ScanContext(home: home, environment: environment)
        let configs = [context.directory(".cursor", environment: "CURSOR_CONFIG_DIR"),
                       context.directory(".config", environment: "XDG_CONFIG_HOME").appending(path: "cursor")]
        for config in configs {
            if let data = try? Data(contentsOf: config.appending(path: "auth.json")),
               let auth = try? JSONFields.object(data),
               case .active = parseToken((auth["accessToken"] ?? auth["access_token"]) as? String, plan: nil) {
                return (true, UsageAccountIdentity.safeName(auth["email"]))
            }
        }
        let database = home.appending(path: "Library/Application Support/Cursor/User/globalStorage/state.vscdb")
        let desktop = readDesktopState(database)
        if let token = desktop.storedToken {
            if token.hasPrefix(safeStoragePrefix) { return (true, desktop.email) }
            if case .active = parseToken(token, plan: desktop.plan) { return (true, desktop.email) }
        }
        return (false, nil)
    }

    private static func readDesktopState(_ url: URL) -> DesktopState {
        var state = DesktopState()
        guard FileManager.default.fileExists(atPath: url.path) else { return state }
        var database: OpaquePointer?
        let opened = sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(database) }
        guard opened == SQLITE_OK else { return state }
        sqlite3_busy_timeout(database, 200)

        let sql = "SELECT key, value FROM ItemTable WHERE key IN ('cursorAuth/accessToken','cursorAuth/stripeMembershipType','cursorAuth/cachedEmail')"
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &query, nil) == SQLITE_OK else { return state }
        defer { sqlite3_finalize(query) }
        while sqlite3_step(query) == SQLITE_ROW {
            guard let key = sqlite3_column_text(query, 0), let value = sqlite3_column_text(query, 1) else { continue }
            switch String(cString: key) {
            case "cursorAuth/accessToken": state.storedToken = String(cString: value)
            case "cursorAuth/stripeMembershipType": state.plan = String(cString: value)
            case "cursorAuth/cachedEmail": state.email = UsageAccountIdentity.safeName(String(cString: value))
            default: break
            }
        }
        return state
    }

    // Chromium's macOS OSCrypt v10 format. Key material comes only from macOS Keychain.
    private static func decryptSafeStorage(_ data: Data, password: Data) -> String? {
        let ciphertext = data.dropFirst(3)
        guard data.starts(with: Data("v10".utf8)), !ciphertext.isEmpty,
              ciphertext.count.isMultiple(of: kCCBlockSizeAES128) else { return nil }
        var key = Data(count: kCCKeySizeAES128)
        let salt = Data("saltysalt".utf8)
        let status = key.withUnsafeMutableBytes { keyBytes in
            salt.withUnsafeBytes { saltBytes in
                password.withUnsafeBytes { secret in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2), secret.bindMemory(to: Int8.self).baseAddress, secret.count,
                        saltBytes.bindMemory(to: UInt8.self).baseAddress, saltBytes.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                        keyBytes.bindMemory(to: UInt8.self).baseAddress, keyBytes.count
                    )
                }
            }
        }
        defer { key.resetBytes(in: key.startIndex..<key.endIndex) }
        guard status == kCCSuccess else { return nil }
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var plaintext = Data(count: ciphertext.count + kCCBlockSizeAES128)
        var count = 0
        let decrypted = plaintext.withUnsafeMutableBytes { output in
            ciphertext.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { initial in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, keyBytes.count, initial.baseAddress, input.baseAddress, input.count,
                                output.baseAddress, output.count, &count)
                    }
                }
            }
        }
        defer { plaintext.resetBytes(in: plaintext.startIndex..<plaintext.endIndex) }
        return decrypted == kCCSuccess ? String(data: plaintext.prefix(count), encoding: .utf8) : nil
    }
}
