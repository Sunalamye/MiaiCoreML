import CoreML
import Foundation

/// These are permissions given to Core ML, not a claim about the compute device used.
public enum MiaiHardware: String, Codable, CaseIterable, Sendable {
    case all, cpuOnly, cpuAndGPU, cpuAndNeuralEngine

    public var computeUnits: MLComputeUnits {
        switch self {
        case .all: return .all
        case .cpuOnly: return .cpuOnly
        case .cpuAndGPU: return .cpuAndGPU
        case .cpuAndNeuralEngine: return .cpuAndNeuralEngine
        }
    }
}

public enum MiaiPrecision: String, Codable, CaseIterable, Sendable {
    case automatic, fp32, mixed
}

public struct MiaiPreferences: Codable, Sendable, Equatable {
    public var precision: MiaiPrecision
    public var hardware: MiaiHardware

    public init(precision: MiaiPrecision = .automatic, hardware: MiaiHardware = .all) {
        self.precision = precision
        self.hardware = hardware
    }
}

extension MiaiModelStore {
    private var preferencesURL: URL { directory.appendingPathComponent("preferences.json") }

    /// Preferences are local to this store. Reading defaults creates no files.
    public func preferences() throws -> MiaiPreferences {
        if !FileManager.default.fileExists(atPath: preferencesURL.path) { return .init() }
        try checkRoot()
        let info = try preferencesURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink == false else { throw MiaiError.unsafeDirectory }
        return try JSONDecoder().decode(MiaiPreferences.self, from: Data(contentsOf: preferencesURL))
    }

    /// Explicit settings change only. Never downloads or removes any weights.
    public func savePreferences(_ value: MiaiPreferences) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try checkRoot()
        _ = try preferences()
        try JSONEncoder().encode(value).write(to: preferencesURL, options: .atomic)
    }
}
