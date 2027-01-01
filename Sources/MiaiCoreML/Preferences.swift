import CoreML
import Darwin
import Foundation

/// These are permissions given to Core ML, not a claim about the compute device used.
public enum MiaiHardware: String, Codable, CaseIterable, Sendable {
    case all, cpuOnly, cpuAndGPU

    public var computeUnits: MLComputeUnits {
        switch self {
        case .all: return .all
        case .cpuOnly: return .cpuOnly
        case .cpuAndGPU: return .cpuAndGPU
        }
    }
}

/// Fixed archive contract. Device selection never changes the downloaded file.
public enum MiaiPrecision: String, Codable, Sendable {
    case fp32
}

public struct MiaiPreferences: Codable, Sendable, Equatable {
    public var hardware: MiaiHardware

    public init(hardware: MiaiHardware = .all) {
        self.hardware = hardware
    }
}

extension MiaiModelStore {
    private var preferencesURL: URL { directory.appendingPathComponent("preferences.json") }

    private func hasPreferencesFile() throws -> Bool {
        var info = stat()
        if lstat(preferencesURL.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw MiaiError.unsafeDirectory
        }
        try checkRoot()
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size <= 65_536 else { throw MiaiError.unsafeDirectory }
        return true
    }

    /// Preferences are local to this store. Reading defaults creates no files.
    public func preferences() throws -> MiaiPreferences {
        guard try hasPreferencesFile() else { return .init() }
        return try JSONDecoder().decode(MiaiPreferences.self, from: Data(contentsOf: preferencesURL))
    }

    /// Only an explicit change may replace malformed settings. Keep the original
    /// file alongside the new settings, and return the backup URL to the caller.
    @discardableResult
    public func savePreferences(_ value: MiaiPreferences) throws -> URL? {
        try writePreferences(value).backup
    }

    /// A stale repair button must not overwrite settings already fixed by another window.
    package func repairPreferences() throws -> (value: MiaiPreferences, backup: URL?) {
        try writePreferences(nil)
    }

    private func writePreferences(_ replacement: MiaiPreferences?) throws -> (value: MiaiPreferences, backup: URL?) {
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try checkRoot()
        let lease = try Lease(directory, exclusive: true)
        defer { lease.release() }
        var preserved: URL?
        do {
            let existing = try preferences()
            if replacement == nil { return (existing, nil) }
        } catch is DecodingError {
            let backup = directory.appendingPathComponent("Preserved-preferences-" + UUID().uuidString + ".json")
            try FileManager.default.copyItem(at: preferencesURL, to: backup)
            preserved = backup
        }
        let value = replacement ?? MiaiPreferences()
        try JSONEncoder().encode(value).write(to: preferencesURL, options: .atomic)
        return (value, preserved)
    }
}
