import Foundation

struct RemoteCommand: Sendable {
    let prefix: [String]

    func scan(_ provider: Provider) -> [String] { prefix + ["scan", "--provider", provider.rawValue] }
}

extension RemoteUsage {
    private struct Reply<Value: Decodable>: Decodable {
        let result: Value?
        let error: String?
    }

    private static func decode<Value: Decodable>(_ output: Data, as: Value.Type) throws -> Value {
        let response = try JSONDecoder().decode(Reply<Value>.self, from: output)
        guard let result = response.result else {
            throw UsageError.operation(response.error ?? "The SSH collector returned an invalid response.")
        }
        return result
    }

    static func sshHosts(home: URL, sshConfig: String?) throws -> [String] {
        let request = ["op": "discover", "home": home.path, "config": sshConfig ?? ""]
        let data = try JSONEncoder().encode(request)
        guard let output = RustCollector.run(["__ssh"], stdin: data) else {
            throw UsageError.operation("The Terminal SSH runtime is unavailable.")
        }
        return try decode(output, as: [String].self)
    }

    static func configuration(_ sshConfig: String?) throws -> [String] {
        guard let sshConfig, !sshConfig.isEmpty else { return [] }
        guard sshConfig.hasPrefix("/") else {
            throw UsageError.invalidData("TOKEN_USAGE_SSH_CONFIG must be an absolute path.")
        }
        return ["-F", sshConfig]
    }

    static func deploy(_ host: RemoteHost, sshConfig: String?) async throws {
        _ = try await prepare(host: host, configuration: configuration(sshConfig))
    }

    private static func request(_ data: Data, timeout: TimeInterval) async throws -> Data {
        guard let executable = RustCollector.executableURL else {
            throw UsageError.operation("The Terminal SSH runtime is unavailable.")
        }
        let reply = try await ProcessCapture.run(executable, arguments: ["__ssh"], timeout: timeout, stdin: data)
        guard reply.status == 0 else { throw UsageError.operation("The Terminal SSH runtime failed.") }
        return reply.output
    }

    static func prepare(host: RemoteHost, configuration: [String]) async throws -> RemoteCommand {
        let message = ["op": "prepare", "host": host.destination, "config": configuration.last ?? ""]
        let reply = try await request(JSONEncoder().encode(message), timeout: 185)
        return try RemoteCommand(prefix: decode(reply, as: [String].self))
    }

    static func sourceReadings(host: RemoteHost, providers: [Provider], runner: RemoteCommand, configuration: [String]) async throws -> [RemoteScanResult] {
        let input: [String: Any] = ["op": "fetch", "host": host.destination, "config": configuration.last ?? "",
                                    "runner": runner.prefix, "providers": providers.map(\.rawValue)]
        let reply = try await request(JSONSerialization.data(withJSONObject: input), timeout: 165)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { try Interchange.timestamp(from: $0) }
        let response = try decoder.decode(Reply<[RemoteScanResult]>.self, from: reply)
        guard let rows = response.result else { throw UsageError.operation(response.error ?? "The SSH collector could not read usage.") }
        return rows
    }

    static func connect(host: RemoteHost, configuration: [String], command: [String], timeout: TimeInterval) async throws -> ProcessCapture.Result {
        let length = command.first == "token-usage-agent" ? 1 : 3
        let input: [String: Any] = ["op": "execute", "host": host.destination, "config": configuration.last ?? "",
                                    "runner": Array(command.prefix(length)), "args": Array(command.dropFirst(length)), "timeout": Int(timeout)]
        let data = try await request(JSONSerialization.data(withJSONObject: input), timeout: timeout + 10)
        guard let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = reply["result"] as? [String: Any], let status = result["status"] as? Int32,
              let output = result["output"] else {
            let error = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw UsageError.operation(error ?? "The SSH collector returned an invalid response.")
        }
        return try ProcessCapture.Result(status: status, output: JSONSerialization.data(withJSONObject: output, options: [.fragmentsAllowed]))
    }
}
