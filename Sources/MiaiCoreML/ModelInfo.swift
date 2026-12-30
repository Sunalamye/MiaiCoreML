import Foundation

public struct MiaiSource: Codable, Equatable, Sendable {
    public let name: String
    public let url: URL

    public init(name: String, url: URL) {
        self.name = name
        self.url = url
    }

    var valid: Bool {
        guard MiaiModelInfo.validLabel(name), url.absoluteString.utf8.count <= 512,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.user == nil, parts.password == nil,
              parts.port == nil, parts.query == nil, parts.fragment == nil,
              let host = parts.host, ["github.com", "riichi.miai.moe"].contains(host)
        else { return false }
        return true
    }
}

/// A snapshot of a model's identity. Preserve this with a loaded session or a
/// decision instead of consulting today's catalog to label a historical result.
public struct MiaiModelInfo: Codable, Equatable, Identifiable, Sendable {
    public var id: String { modelID }
    public let modelID: String
    public let displayName: String
    public let version: String
    public let players: Int
    public let source: MiaiSource

    public var title: String { "\(displayName) · \(version)" }

    public init(modelID: String, displayName: String, version: String, players: Int, source: MiaiSource) {
        self.modelID = modelID
        self.displayName = displayName
        self.version = version
        self.players = players
        self.source = source
    }

    static func validLabel(_ value: String) -> Bool {
        let forbidden = CharacterSet.controlCharacters.union(.newlines)
        return (1...96).contains(value.count) && value.utf8.count <= 384 &&
            value == value.trimmingCharacters(in: .whitespacesAndNewlines) &&
            value.rangeOfCharacter(from: forbidden) == nil
    }
}

extension MiaiDownload {
    /// Only revision 1 and 2 predate signed display metadata.
    public var info: MiaiModelInfo {
        MiaiModelInfo(modelID: modelID, displayName: displayName ?? "Miai \(modelID)",
                      version: version, players: variant.players, source: source ?? MiaiSource(
                        name: "Miai Mahjong by nanomena",
                        url: URL(string: "https://github.com/nanomena/mikiri/releases")!
                            .appendingPathComponent("tag/v\(version)")))
    }

    var legacy: Bool { displayName == nil && source == nil && players == nil }

    func validateMetadata(revision: UInt64) throws {
        if legacy, revision <= 2 { return }
        guard let displayName, MiaiModelInfo.validLabel(displayName),
              source?.valid == true, players == variant.players else { throw MiaiError.invalidCatalog }
    }

    /// Never use this looser comparison to authenticate an unsigned record.
    /// New display strings alone do not invalidate an installed binary.
    func sameAsset(as other: Self) -> Bool {
        var asset = self
        asset.displayName = other.displayName
        asset.source = other.source
        asset.players = other.players
        return asset == other
    }
}

public struct MiaiInstallation: Equatable, Sendable {
    public let status: MiaiStatus
    public let installed: MiaiDownload?

    init(_ status: MiaiStatus, _ installed: MiaiDownload? = nil) {
        self.status = status
        self.installed = installed
    }
}
