#!/usr/bin/env swift
import CryptoKit
import Darwin
import Foundation

// Maintainer tool. Uses a private directory outside all build and release trees.
// Never pass a private key in argv, stdout, an environment variable or a URL.
let directory = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".config/miaicoreml", isDirectory: true)
let key = directory.appendingPathComponent("catalog-v1.ed25519")
typealias SigningKey = Curve25519.Signing.PrivateKey

func fail(_ reason: String) -> Never {
    FileHandle.standardError.write(Data((reason + "\n").utf8))
    exit(1)
}

func validate(_ url: URL, directory: Bool) {
    var info = stat()
    guard lstat(url.path, &info) == 0, info.st_uid == geteuid(),
          (info.st_mode & S_IFMT) == (directory ? S_IFDIR : S_IFREG),
          info.st_mode & 0o077 == 0, directory || info.st_nlink == 1
    else { fail("Missing key material or unsafe owner, type, link count or permissions.") }
}

func run() throws {
    let args = Array(CommandLine.arguments.dropFirst())
    if args == ["generate"] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        validate(directory, directory: true)
        let fd = open(key.path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { fail("Refusing to replace existing key material.") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: SigningKey().rawRepresentation)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? FileManager.default.removeItem(at: key)
            throw error
        }
    }
    validate(directory, directory: true)
    validate(key, directory: false)
    let secret = try SigningKey(rawRepresentation: Data(contentsOf: key))
    if args == ["public-key"] || args == ["generate"] {
        print(secret.publicKey.rawRepresentation.base64EncodedString())
        return
    }
    guard args.count == 3, args[0] == "sign" else {
        fail("Use generate, public-key, or sign <catalog.json> <v1.sig>.")
    }
    let bytes = try Data(contentsOf: URL(fileURLWithPath: args[1]))
    guard let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
          object["schema"] as? Int == 1, let revision = object["revision"] as? Int, revision > 0,
          let models = object["models"] as? [[String: Any]], !models.isEmpty else {
        fail("Expected a versioned v1 model catalog.")
    }
    let signature = try secret.signature(for: bytes)
    guard secret.publicKey.isValidSignature(signature, for: bytes) else { fail("Signing check failed.") }
    try Data((signature.base64EncodedString() + "\n").utf8)
        .write(to: URL(fileURLWithPath: args[2]), options: .withoutOverwriting)
}

do {
    try run()
} catch {
    fail(error.localizedDescription)
}
