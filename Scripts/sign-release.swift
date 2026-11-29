#!/usr/bin/env swift

import CryptoKit
import Darwin
import Foundation

private enum SigningError: LocalizedError {
    case failure(String)

    var errorDescription: String? {
        if case .failure(let message) = self { return message }
        return nil
    }
}

private let fm = FileManager.default
private let keyVariable = "RELEASE_SIGNING_KEY_PATH"

private func keyLocation() throws -> URL {
    let defaultPath = fm.homeDirectoryForCurrentUser.appending(
        path: "Library/Application Support/Clis-Token-Usage Release Signing/ed25519.key"
    )
    let key = ProcessInfo.processInfo.environment[keyVariable]
        .flatMap { $0.isEmpty ? nil : URL(filePath: ($0 as NSString).expandingTildeInPath) } ?? defaultPath
    let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .resolvingSymlinksInPath().path
    let directory = key.deletingLastPathComponent().resolvingSymlinksInPath().path
    guard directory != root, !directory.hasPrefix(root + "/") else {
        throw SigningError.failure("Store the private release key outside the project checkout.")
    }
    return key
}

private func secureDirectory(_ url: URL, create: Bool = false) throws {
    if create {
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    var attributes = stat()
    guard lstat(url.path, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFDIR,
          attributes.st_uid == geteuid(), attributes.st_mode & 0o7777 == 0o700 else {
        throw SigningError.failure("The release key directory must be owned by this user and have mode 700.")
    }
}

private func createKey() throws -> Curve25519.Signing.PrivateKey {
    let url = try keyLocation()
    try secureDirectory(url.deletingLastPathComponent(), create: true)
    let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
    guard descriptor >= 0 else {
        if errno == EEXIST { throw SigningError.failure("A release key already exists. Use public-key to print its public key.") }
        throw SigningError.failure("Could not create the release key.")
    }
    let key = Curve25519.Signing.PrivateKey()
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    do {
        guard fchmod(descriptor, 0o600) == 0 else { throw SigningError.failure("Could not set release key permissions.") }
        try file.write(contentsOf: key.rawRepresentation)
        try file.synchronize()
        try file.close()
    } catch {
        try? file.close()
        try? fm.removeItem(at: url)
        throw error
    }
    return key
}

private func readKey() throws -> Curve25519.Signing.PrivateKey {
    let url = try keyLocation()
    try secureDirectory(url.deletingLastPathComponent())
    let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard descriptor >= 0 else { throw SigningError.failure("Could not open the release key. Use generate to create one.") }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? file.close() }
    var attributes = stat()
    guard fstat(descriptor, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG,
          attributes.st_uid == geteuid(), attributes.st_mode & 0o7777 == 0o600, attributes.st_size == 32,
          let bytes = try file.read(upToCount: 32), bytes.count == 32 else {
        throw SigningError.failure("The release key must be a 32-byte Ed25519 key owned by this user with mode 600.")
    }
    return try Curve25519.Signing.PrivateKey(rawRepresentation: bytes)
}

private func publicKey(_ text: String) throws -> Curve25519.Signing.PublicKey {
    guard text.count == 44, let bytes = Data(base64Encoded: text), bytes.count == 32 else {
        throw SigningError.failure("The public key must be a base64-encoded Ed25519 public key.")
    }
    return try Curve25519.Signing.PublicKey(rawRepresentation: bytes)
}

private func sign(_ archives: [String], using key: Curve25519.Signing.PrivateKey) throws {
    for archive in archives {
        let url = URL(filePath: archive)
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let signature = try key.signature(for: data)
        let sidecar = url.appendingPathExtension("sig")
        try Data((signature.base64EncodedString() + "\n").utf8).write(to: sidecar, options: .atomic)
    }
}

private func verify(_ archives: [String], using key: Curve25519.Signing.PublicKey) throws {
    for archive in archives {
        let url = URL(filePath: archive)
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let signature = try String(contentsOf: url.appendingPathExtension("sig"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let bytes = Data(base64Encoded: signature), bytes.count == 64,
              key.isValidSignature(bytes, for: data) else {
            throw SigningError.failure("Invalid release signature for \(url.lastPathComponent).")
        }
    }
}

private struct UpdateManifest: Codable {
    let version: String
    let url: URL
    var signatures: [String: String]?
}

private func updateManifest(_ arguments: [String], signing: Bool) throws {
    let expected = try publicKey(arguments[1])
    let destination = URL(filePath: arguments[2])
    let archives = arguments.dropFirst(3).map { URL(filePath: $0) }
    guard Set(archives.map(\.lastPathComponent)).count == archives.count else {
        throw SigningError.failure("Release archives must have distinct filenames.")
    }

    var manifest = try JSONDecoder().decode(UpdateManifest.self, from: Data(contentsOf: destination))
    if signing {
        let key = try readKey()
        guard key.publicKey.rawRepresentation == expected.rawRepresentation else {
            throw SigningError.failure("The release key does not match the public key in the app source.")
        }
        manifest.signatures = try Dictionary(uniqueKeysWithValues: archives.map { archive in
            let bytes = try Data(contentsOf: archive, options: .mappedIfSafe)
            return (archive.lastPathComponent, try key.signature(for: bytes).base64EncodedString())
        })
    }
    guard let signatures = manifest.signatures,
          Set(signatures.keys) == Set(archives.map(\.lastPathComponent)) else {
        throw SigningError.failure("The manifest does not list exactly the requested archives.")
    }
    for archive in archives {
        let name = archive.lastPathComponent
        let bytes = try Data(contentsOf: archive, options: .mappedIfSafe)
        guard let signature = signatures[name].flatMap({ Data(base64Encoded: $0) }), signature.count == 64,
              expected.isValidSignature(signature, for: bytes) else {
            throw SigningError.failure("Invalid manifest signature for \(name).")
        }
    }
    if signing {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var output = try encoder.encode(manifest)
        output.append(0x0a)
        try output.write(to: destination, options: .atomic)
    }
}

private func run(_ arguments: [String]) throws {
    switch arguments {
    case ["generate"]:
        print(try createKey().publicKey.rawRepresentation.base64EncodedString())
    case ["public-key"]:
        print(try readKey().publicKey.rawRepresentation.base64EncodedString())
    default:
        if arguments.count >= 4, let command = arguments.first, command == "manifest" || command == "verify-manifest" {
            try updateManifest(arguments, signing: command == "manifest")
            return
        }
        guard arguments.count >= 3, let command = arguments.first, command == "sign" || command == "verify" else {
            throw SigningError.failure("Usage: swift Scripts/sign-release.swift generate | public-key | manifest <public-key> <update.json> <archive>… | verify-manifest <public-key> <update.json> <archive>… | sign <public-key> <archive>… | verify <public-key> <archive>…")
        }
        let expected = try publicKey(arguments[1])
        let archives = Array(arguments.dropFirst(2))
        if command == "sign" {
            let key = try readKey()
            guard key.publicKey.rawRepresentation == expected.rawRepresentation else {
                throw SigningError.failure("The release key does not match the public key in the app source.")
            }
            try sign(archives, using: key)
        }
        try verify(archives, using: expected)
    }
}

do {
    try run(Array(CommandLine.arguments.dropFirst()))
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
