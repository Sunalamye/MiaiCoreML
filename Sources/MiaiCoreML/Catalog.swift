import Foundation

/// A package of weights, independent of the A/B/C scoring profile.
public enum MiaiVariant: String, Codable, CaseIterable, Sendable {
    case threePlayer = "3p"
    case fourPlayer = "4p"
    case fourPlayerH = "4p-H"

    public var players: Int { self == .threePlayer ? 3 : 4 }
    public var keys: Int { players == 3 ? 31 : 39 }
    public var slots: Int { players == 3 ? 60 : 72 }
    public var actions: Int { players == 3 ? 409 : 684 }
    public var vocabulary: Int { players == 3 ? 1265 : 1451 }
    public var physicalTiles: Int { players == 3 ? 29 : 37 }
}

public struct MiaiDownload: Codable, Equatable, Identifiable, Sendable {
    static func validID(_ value: String) -> Bool {
        value.range(of: #"\A[A-Za-z0-9][A-Za-z0-9_-]{0,47}\z"#, options: .regularExpression) != nil
    }

    /// A stable family identifier. Multiple families may use the same tensor layout.
    public let modelID: String
    public let contract: Int
    public var id: String { "\(modelID)-\(precision.rawValue)" }
    public var releaseTag: String { "models-" + version }
    public var url: URL {
        MiaiCatalog.releaseRoot.appendingPathComponent(releaseTag).appendingPathComponent(filename)
    }
    public let precision: MiaiPrecision
    public let variant: MiaiVariant
    public let version: String
    public let filename: String
    public let byteCount: Int64
    public let sha256: String
    public let checkpointSHA256: String
    // Decoding optional fields keeps verified revision 1/2 caches and receipts usable.
    public internal(set) var displayName: String? = nil
    public internal(set) var source: MiaiSource? = nil
    public internal(set) var players: Int? = nil
}

public enum MiaiStatus: Equatable, Sendable {
    case notInstalled, busy
    case installed(version: String)
    case updateAvailable(installed: String, available: String)
    case damaged
}

public enum MiaiProgress: Sendable, Equatable {
    case downloading(received: Int64, total: Int64)
    case verifying, compiling, validating, installed
}

public enum MiaiError: Error, LocalizedError, Equatable, Sendable {
    case unreadablePreferences
    case invalidSignature, incompatibleCatalog, staleCatalog, missingCatalog, catalogChanged
    case invalidCatalog, invalidURL, busy, damaged, notInstalled, badDigest, sizeMismatch
    case response(Int), invalidArchive, wrongModel, invalidFrame, invalidOutput, unsafeDirectory

    public var errorDescription: String? {
        switch self {
        case .invalidSignature: return "The model catalog signature is invalid."
        case .incompatibleCatalog: return "This catalog requires a newer SDK or another model format."
        case .staleCatalog: return "An older or conflicting model catalog was rejected."
        case .missingCatalog: return "No verified catalog. Refresh the model list first."
        case .catalogChanged: return "The model list changed. Select the download again."
        case .invalidCatalog: return "Invalid model catalog or unavailable selection."
        case .invalidURL: return "Only the trusted GitHub release or a local folder can supply this model."
        case .busy: return "Another operation is using this model."
        case .damaged: return "Model installation is incomplete or damaged."
        case .notInstalled: return "Download this model first."
        case .unreadablePreferences: return "Cannot read device preferences. Check the settings before selecting a model."
        case .badDigest: return "SHA-256 mismatch. The archive was not opened."
        case .sizeMismatch: return "Unexpected download size."
        case .response(let code): return "Download failed with HTTP \(code)."
        case .invalidArchive: return "Unexpected contents in the model archive."
        case .wrongModel: return "Incompatible Core ML model, release or tensor layout."
        case .invalidFrame: return "Invalid observation, vocabulary ID or legal-action mask."
        case .invalidOutput: return "Invalid Core ML output. No history was committed."
        case .unsafeDirectory: return "The model directory is not owned by this installer."
        }
    }
}
