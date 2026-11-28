import CryptoKit
import Darwin
import Foundation

extension RemoteUsage {
    static func sshHosts(home: URL, sshConfig: String?) throws -> [String] {
        let arguments = try configuration(sshConfig)
        let directory = home.appending(path: ".ssh", directoryHint: .isDirectory)
        let config = arguments.last.map { URL(filePath: $0) } ?? directory.appending(path: "config")
        var visited = Set<URL>()
        var aliases = Set<String>()
        collectAliases(config, home: home, includeDirectory: directory, visited: &visited, aliases: &aliases)
        return aliases.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private static func collectAliases(
        _ source: URL, home: URL, includeDirectory: URL, visited: inout Set<URL>, aliases: inout Set<String>
    ) {
        let file = source.resolvingSymlinksInPath()
        guard visited.count < 128, visited.insert(file).inserted,
              let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true, (values.fileSize ?? 0) <= 1_048_576,
              let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        for line in text.split(whereSeparator: \.isNewline) {
            let words = configWords(line)
            guard let keyword = words.first?.lowercased() else { continue }
            if keyword == "host" {
                for word in words.dropFirst()
                    where !word.contains("@") && (try? RemoteHost(destination: word)) != nil {
                    aliases.insert(word)
                }
            } else if keyword == "include" {
                for pattern in words.dropFirst() {
                    let path: String
                    if pattern.hasPrefix("~/") {
                        path = home.appending(path: String(pattern.dropFirst(2))).path
                    } else if pattern.hasPrefix("/") {
                        path = pattern
                    } else {
                        path = includeDirectory.appending(path: pattern).path
                    }
                    for match in includedFiles(path) {
                        collectAliases(match, home: home, includeDirectory: includeDirectory, visited: &visited, aliases: &aliases)
                    }
                }
            }
        }
    }

    private static func configWords(_ line: Substring) -> [String] {
        var words: [String] = []
        var token = ""
        var inQuote = false
        var escaped = false
        for character in line {
            if escaped {
                token.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" {
                inQuote.toggle()
            } else if !inQuote && character == "#" {
                break
            } else if !inQuote && (character.isWhitespace || character == "=" && words.isEmpty) {
                if !token.isEmpty {
                    words.append(token)
                    token = ""
                }
            } else {
                token.append(character)
            }
        }
        if !token.isEmpty { words.append(token) }
        return words
    }

    private static func includedFiles(_ path: String) -> [URL] {
        var expansion = glob_t()
        let status = glob(path, 0, nil, &expansion)
        defer { globfree(&expansion) }
        guard status == 0, let entries = expansion.gl_pathv else { return [] }
        return (0..<min(Int(expansion.gl_pathc), 128)).compactMap { index in
            guard let name = entries[index] else { return nil }
            return URL(filePath: String(cString: name))
        }
    }

    static func configuration(_ sshConfig: String?) throws -> [String] {
        guard let sshConfig, !sshConfig.isEmpty else { return [] }
        guard sshConfig.hasPrefix("/") else {
            throw UsageError.invalidData("TOKEN_USAGE_SSH_CONFIG must be an absolute path.")
        }
        return ["-F", sshConfig]
    }

    static func deploy(_ host: RemoteHost, sshConfig: String?) async throws {
        let arguments = try configuration(sshConfig)
        let remote = try RemoteHost(destination: host.destination)
        guard let payload = RemotePayload.load() else {
            throw UsageError.operation("The bundled server collector is unavailable.")
        }
        _ = try await prepare(host: remote, configuration: arguments, payload: payload)
    }

    static func prepare(
        host: RemoteHost, configuration: [String], payload: RemotePayload
    ) async throws -> RemoteCommand {
        for python in [["python3"], ["py", "-3"], ["python"]] {
            let probe = payload.command(
                python: python,
                script: """
                    if valid():
                        print("TOKEN_USAGE_READY")
                    else:
                        print("TOKEN_USAGE_INSTALL")
                    """
            )
            let response = try await connect(host: host, configuration: configuration, command: probe, timeout: 20)
            if response.status == 255 {
                throw UsageError.operation("SSH authentication or host verification failed (exit 255).")
            }
            guard response.status == 0 else { continue }
            let answer = String(decoding: response.output, as: UTF8.self)
                .split(whereSeparator: \.isNewline).last?.trimmingCharacters(in: .whitespaces)
            if answer == "TOKEN_USAGE_INSTALL" {
                let installation = payload.command(python: python, script: RemotePayload.installScript)
                let result = try await connect(
                    host: host, configuration: configuration, command: installation,
                    timeout: 35, stdin: payload.wire
                )
                let installed = String(decoding: result.output, as: UTF8.self)
                    .split(whereSeparator: \.isNewline).last?.trimmingCharacters(in: .whitespaces)
                guard result.status == 0, installed == "TOKEN_USAGE_READY" else {
                    throw UsageError.operation("SSH connected, but the remote collector could not be installed.")
                }
            } else if answer != "TOKEN_USAGE_READY" {
                continue
            }
            return RemoteCommand(prefix: payload.command(python: python, script: RemotePayload.runScript))
        }
        throw UsageError.operation("SSH connected, but Python 3.9 or later could not be found on the remote host.")
    }

    static func connect(
        host: RemoteHost, configuration: [String], command: [String], timeout: TimeInterval, stdin: Data? = nil
    ) async throws -> ProcessCapture.Result {
        try await ProcessCapture.run(
            URL(filePath: "/usr/bin/ssh"),
            arguments: configuration + [
                "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "StrictHostKeyChecking=yes",
                "--", host.destination,
            ] + command,
            timeout: timeout, stdin: stdin
        )
    }
}

struct RemoteCommand: Sendable {
    let prefix: [String]

    func scan(_ provider: Provider) -> [String] { prefix + ["scan", "--provider", provider.rawValue] }
}

struct RemotePayload: Sendable {
    let wire: Data
    let fingerprint: String

    static func load() -> Self? {
        let paths = AppPaths()
        let environments = ProcessInfo.processInfo.environment
        let override = environments["TOKEN_USAGE_REMOTE_AGENT_DIR"]
            .flatMap { $0.hasPrefix("/") ? URL(filePath: $0, directoryHint: .isDirectory) : nil }
        let candidates = [
            override,
            Bundle.main.resourceURL?.appending(path: "RemoteAgent", directoryHint: .isDirectory),
            Bundle.main.executableURL?.deletingLastPathComponent().appending(path: "RemoteAgent", directoryHint: .isDirectory),
            paths.dataDirectory.appending(path: "RemoteAgent", directoryHint: .isDirectory),
        ].compactMap { $0 }
        for directory in candidates {
            var files: [String: Data] = [:]
            for name in ["token_usage_agent.py", "token_usage.py", "portable_accounts.py", "portable_profiles.py", "extended_scan.py", "extended_logs.py", "extended_sqlite.py", "extended_hooks.py", "lmstudio_reader.py"] {
                let url = directory.appending(path: name)
                if let data = try? Data(contentsOf: url), !data.isEmpty, data.count < 2_000_000 {
                    files[name] = data
                }
            }
            guard files["token_usage_agent.py"] != nil else { continue }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard let wire = try? encoder.encode(files) else { continue }
            let fingerprint = SHA256.hash(data: wire).map { String(format: "%02x", $0) }.joined()
            return Self(wire: wire, fingerprint: fingerprint)
        }
        return nil
    }

    func command(python: [String], script: String) -> [String] {
        let prelude = """
            import hashlib, pathlib, sys
            if sys.version_info < (3, 9):
                sys.exit(91)
            if sys.platform == "darwin":
                import platform
                if platform.machine() != "arm64" or int(platform.mac_ver()[0].split(".")[0]) < 26:
                    sys.exit(91)
            digest = '\(fingerprint)'
            base = pathlib.Path.home() / '.cli-token-usage' / 'ssh'
            target = base / digest
            def valid():
                try:
                    return (target / '.verified').read_text(encoding='ascii') == digest and (target / 'token_usage_agent.py').is_file()
                except OSError:
                    return False

            """
        let encoded = Data((prelude + script).utf8).base64EncodedString()
        return python + ["-c", "\"exec(__import__('base64').b64decode('\(encoded)'))\""]
    }

    static let installScript = """
        import base64, json, shutil, tempfile
        wire = sys.stdin.buffer.read(8000000)
        if hashlib.sha256(wire).hexdigest() != digest:
            sys.exit(92)
        names = {'token_usage_agent.py', 'token_usage.py', 'portable_accounts.py', 'portable_profiles.py','extended_scan.py','extended_sqlite.py','extended_logs.py','extended_hooks.py','lmstudio_reader.py'}
        files = json.loads(wire)
        if 'token_usage_agent.py' not in files or not files.keys() <= names:
            sys.exit(93)
        base.mkdir(parents=True, exist_ok=True, mode=0o700)
        stage = pathlib.Path(tempfile.mkdtemp(prefix='install-', dir=base))
        try:
            for name, value in files.items():
                (stage / name).write_bytes(base64.b64decode(value, validate=True))
                (stage / name).chmod(0o600)
            (stage / '.verified').write_text(digest, encoding='ascii')
            try:
                stage.rename(target)
            except OSError:
                if not valid():
                    raise
        finally:
            if stage.exists():
                shutil.rmtree(stage)
        print("TOKEN_USAGE_READY")
        """

    static let runScript = """
        import runpy
        if not valid():
            sys.exit(94)
        runner = target / 'token_usage_agent.py'
        sys.path.insert(0, str(target))
        sys.argv[0] = str(runner)
        runpy.run_path(str(runner), run_name='__main__')
        """
}
