import CryptoKit
import Foundation

public struct MiaiCatalog: Codable, Sendable, Equatable {
    public static let sdkVersion = "0.1.0"
    public static let endpoint = URL(string: "https://raw.githubusercontent.com/Sunalamye/MiaiCoreML/main/catalog/")!
    static let releaseRoot = URL(string: "https://github.com/Sunalamye/MiaiCoreML/releases/download/")!
    static let verificationKey = Data(base64Encoded: "X/ru2px9P9pHroFInruGXWw1hW3AidSBelo5kBgcFvg=")!
    public let schema: Int
    public let revision: UInt64
    public let minSDK: String
    public let models: [MiaiDownload]

    private static func versionParts(_ value: String) throws -> [Int] {
        let parts = value.components(separatedBy: ".")
        let numbers = parts.compactMap(Int.init)
        guard numbers.count == 3, numbers.allSatisfy({ $0 >= 0 }),
              numbers.map(String.init) == parts else { throw MiaiError.invalidCatalog }
        return numbers
    }

    func validate() throws {
        guard schema == 1,
              !(try Self.versionParts(Self.sdkVersion)).lexicographicallyPrecedes(try Self.versionParts(minSDK)),
              models.allSatisfy({ $0.contract == 1 }) else { throw MiaiError.incompatibleCatalog }
        guard revision > 0, (1...256).contains(models.count),
              Set(models.map({ $0.id.lowercased() })).count == models.count,
              Set(models.map(\.filename)).count == models.count else { throw MiaiError.invalidCatalog }
        for model in models {
            guard model.precision != .automatic,
                  model.modelID.range(of: #"\A[A-Za-z0-9][A-Za-z0-9_-]{0,47}\z"#, options: .regularExpression) != nil,
                  model.version.range(of: #"\A[1-9][0-9]{0,11}\z"#, options: .regularExpression) != nil,
                  (1...1_073_741_824).contains(model.byteCount),
                  [model.sha256, model.checkpointSHA256].allSatisfy({
                      $0.range(of: #"\A[a-f0-9]{64}\z"#, options: .regularExpression) != nil
                  }),
                  model.filename == "Miai-\(model.modelID)-\(model.version)-\(model.precision.rawValue)-\(model.sha256.prefix(12)).aar"
            else { throw MiaiError.invalidCatalog }
        }
        for group in Dictionary(grouping: models, by: { $0.modelID.lowercased() }).values {
            guard let item = group.first, group.allSatisfy({
                $0.modelID == item.modelID && $0.variant == item.variant && $0.version == item.version &&
                $0.checkpointSHA256 == item.checkpointSHA256
            }) else { throw MiaiError.invalidCatalog }
        }
    }
}

/// Sign the exact JSON bytes, including the final newline. Store both halves
/// in one atomic envelope so interruption can never split a catalog and signature.
struct SignedCatalog: Codable, Sendable {
    let payload: Data
    let signature: Data

    func verify(key: Data) throws -> MiaiCatalog {
        guard payload.count <= 1_048_576, signature.count == 64,
              let verifier = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
              verifier.isValidSignature(signature, for: payload) else { throw MiaiError.invalidSignature }
        struct Header: Decodable { let schema: Int }
        let decoder = JSONDecoder()
        guard let info = try? decoder.decode(Header.self, from: payload) else { throw MiaiError.invalidCatalog }
        guard info.schema == 1 else { throw MiaiError.incompatibleCatalog }
        guard let catalog = try? decoder.decode(MiaiCatalog.self, from: payload) else {
            throw MiaiError.invalidCatalog
        }
        try catalog.validate()
        return catalog
    }
}

extension MiaiModelStore {
    var cacheURL: URL { directory.appendingPathComponent("catalog-v1.cache") }

    func cachedEnvelope() throws -> SignedCatalog {
        guard FileManager.default.fileExists(atPath: cacheURL.path) else { throw MiaiError.missingCatalog }
        try checkRoot()
        let type = try cacheURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
        guard type.isSymbolicLink == false, type.isRegularFile == true, (type.fileSize ?? .max) < 2_000_000
        else { throw MiaiError.invalidCatalog }
        return try JSONDecoder().decode(SignedCatalog.self, from: Data(contentsOf: cacheURL))
    }

    /// No network. If the cache file was lost, a signed copy persisted in each
    /// installation still authenticates the last locally usable catalog.
    public var cachedCatalog: MiaiCatalog? {
        currentCatalog()?.catalog
    }

    public var downloads: [MiaiDownload] {
        let available = cachedCatalog?.models ?? []
        let known = Set(available.map(\.id))
        return available + localReceipts().map(\.download).filter { !known.contains($0.id) }
    }

    /// For an exported mirror, point to a directory with v1.json (or catalog.json)
    /// and v1.sig. An import must satisfy the same trust checks as the live endpoint.
    @discardableResult
    public func refreshCatalog(from localFolder: URL? = nil) async throws -> MiaiCatalog {
        let payload: Data
        let signature: Data
        if let folder = localFolder {
            guard folder.isFileURL else { throw MiaiError.invalidURL }
            var json = folder.appendingPathComponent("v1.json")
            if !FileManager.default.fileExists(atPath: json.path) {
                json = folder.appendingPathComponent("catalog.json")
            }
            payload = try Self.localData(json, limit: 1_048_576)
            signature = try Self.localData(folder.appendingPathComponent("v1.sig"), limit: 128)
        } else {
            async let bytes = transport.catalogFile("v1.json", limit: 1_048_576)
            async let sig = transport.catalogFile("v1.sig", limit: 128)
            (payload, signature) = try await (bytes, sig)
        }
        let encoded = String(decoding: signature, as: UTF8.self).trimmingCharacters(in: .newlines)
        guard let raw = Data(base64Encoded: encoded) else { throw MiaiError.invalidSignature }
        return try accept(SignedCatalog(payload: payload, signature: raw))
    }

    private static func localData(_ url: URL, limit: Int) throws -> Data {
        let attr = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attr.isRegularFile == true, attr.isSymbolicLink == false, (attr.fileSize ?? .max) <= limit
        else { throw MiaiError.invalidCatalog }
        return try Data(contentsOf: url)
    }
}
