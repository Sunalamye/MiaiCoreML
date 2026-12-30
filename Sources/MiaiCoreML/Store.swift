import CoreML
import Darwin
import Foundation

/// Each variant and precision has its own lock, receipt and atomic installation.
/// Only refreshCatalog() fetches metadata. Only install() downloads weights.
public final class MiaiModelStore: Sendable {
    public typealias Progress = @Sendable (MiaiProgress) -> Void
    let key: Data
    let transport: CatalogTransport
    public let directory: URL
    private var fs: FileManager { .default }

    public convenience init(directory: URL? = nil) throws {
        let root = try directory ?? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false
        ).appendingPathComponent("MiaiCoreML", isDirectory: true)
        try self.init(directory: root, key: MiaiCatalog.verificationKey)
    }

    init(directory: URL, key: Data, transport: CatalogTransport = .init()) throws {
        guard directory.isFileURL else { throw MiaiError.unsafeDirectory }
        self.directory = directory.standardizedFileURL
        self.key = key
        self.transport = transport
    }

    func checkRoot() throws {
        try requireDirectory(directory)
    }

    private func requireDirectory(_ url: URL) throws {
        let type = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard type.isSymbolicLink == false, type.isDirectory == true else { throw MiaiError.unsafeDirectory }
    }

    private func folder(_ item: MiaiDownload) -> URL {
        directory.appendingPathComponent(item.id, isDirectory: true)
    }

    private func active(_ item: MiaiDownload) -> URL {
        folder(item).appendingPathComponent("active", isDirectory: true)
    }

    private func requireOwned(_ url: URL, by item: MiaiDownload) throws {
        try requireDirectory(url)
        let marker = url.appendingPathComponent(".miai")
        guard (try? marker.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              (try? Data(contentsOf: marker)) == Data(item.id.utf8)
        else { throw MiaiError.unsafeDirectory }
    }

    private func requireManagedTree(_ current: URL, by item: MiaiDownload) throws {
        try requireOwned(current, by: item)
        let names = try fs.contentsOfDirectory(atPath: current.path)
        let managed = [".miai", "receipt.json", "Network.mlmodelc", "NOTICE.txt", "MODEL-LICENSE.txt"]
        guard Set(names).isSubset(of: managed) else { throw MiaiError.unsafeDirectory }
        for name in names {
            let type = try current.appendingPathComponent(name).resourceValues(forKeys: [.isSymbolicLinkKey])
            guard type.isSymbolicLink == false else { throw MiaiError.unsafeDirectory }
        }
    }

    private func receipt(_ item: MiaiDownload) throws -> Receipt {
        guard item.modelID.range(of: #"\A[A-Za-z0-9][A-Za-z0-9_-]{0,47}\z"#, options: .regularExpression) != nil
        else { throw MiaiError.unsafeDirectory }
        let current = active(item)
        guard fs.fileExists(atPath: current.path) else { throw MiaiError.notInstalled }
        try checkRoot()
        try requireOwned(folder(item), by: item)
        try requireManagedTree(current, by: item)
        let url = current.appendingPathComponent("receipt.json")
        guard let info = try? JSONDecoder().decode(Receipt.self, from: Data(contentsOf: url)),
              info.download.id == item.id, !info.files.isEmpty,
              (try? info.source.verify(key: key).models.contains(info.download)) == true,
              fs.fileExists(atPath: current.appendingPathComponent("Network.mlmodelc").path)
        else { throw MiaiError.damaged }
        return info
    }

    func localReceipts() -> [Receipt] {
        guard (try? checkRoot()) != nil,
              let folders = try? fs.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                        options: [.skipsHiddenFiles]) else { return [] }
        return folders.compactMap { parent -> Receipt? in
            let name = parent.lastPathComponent
            guard name.hasSuffix("-mixed") || name.hasSuffix("-fp32"),
                  (try? requireDirectory(parent)) != nil else { return nil }
            let current = parent.appendingPathComponent("active")
            let record = current.appendingPathComponent("receipt.json")
            guard (try? requireDirectory(current)) != nil,
                  let type = try? record.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  type.isRegularFile == true, type.isSymbolicLink == false, (type.fileSize ?? .max) < 4_000_000,
                  let info = try? JSONDecoder().decode(Receipt.self, from: Data(contentsOf: record)),
                  info.download.id == name, (try? requireOwned(parent, by: info.download)) != nil,
                  (try? requireOwned(current, by: info.download)) != nil,
                  (try? info.source.verify(key: key).models.contains(info.download)) == true else { return nil }
            return info
        }.sorted { $0.download.id < $1.download.id }
    }

    func currentCatalog() -> (catalog: MiaiCatalog, source: SignedCatalog)? {
        var options = localReceipts().map(\.source)
        if let cached = try? cachedEnvelope() { options.insert(cached, at: 0) }
        return options.compactMap { envelope -> (MiaiCatalog, SignedCatalog)? in
            guard let catalog = try? envelope.verify(key: key) else { return nil }
            return (catalog, envelope)
        }.max { $0.0.revision < $1.0.revision }
    }

    func accept(_ source: SignedCatalog) throws -> MiaiCatalog {
        let catalog = try source.verify(key: key)
        try Task.checkCancellation()
        try fs.createDirectory(at: directory, withIntermediateDirectories: true)
        try checkRoot()
        let lease = try Lease(directory, exclusive: true)
        defer { lease.release() }
        if let old = currentCatalog() {
            guard catalog.revision > old.catalog.revision ||
                  (catalog.revision == old.catalog.revision && source.payload == old.source.payload)
            else { throw MiaiError.staleCatalog }
        }
        if fs.fileExists(atPath: cacheURL.path) {
            let type = try cacheURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard type.isRegularFile == true, type.isSymbolicLink == false else { throw MiaiError.unsafeDirectory }
        }
        try Task.checkCancellation()
        try JSONEncoder().encode(source).write(to: cacheURL, options: .atomic)
        return catalog
    }

    /// Metadata only. open() checks the actual bytes before using the compiled model.
    public func status(_ item: MiaiDownload) -> MiaiStatus {
        do {
            let installed = try receipt(item).download
            if installed != item {
                return .updateAvailable(installed: installed.version, available: item.version)
            }
            return .installed(version: installed.version)
        } catch MiaiError.notInstalled { return .notInstalled }
        catch { return .damaged }
    }

    /// Defaults to the saved precision. Automatic reuses a local copy first and
    /// prefers the FP32 reference on a fresh install or when both are present.
    public func resolve(_ variant: MiaiVariant, precision: MiaiPrecision? = nil) throws -> MiaiDownload {
        try resolve(modelID: variant.rawValue, precision: precision)
    }

    public func resolve(modelID: String, precision: MiaiPrecision? = nil) throws -> MiaiDownload {
        let choice = try precision ?? preferences().precision
        let options = downloads.filter { $0.modelID == modelID }
        guard !options.isEmpty else {
            throw cachedCatalog == nil ? MiaiError.missingCatalog : MiaiError.invalidCatalog
        }
        if choice == .automatic {
            for kind in [MiaiPrecision.fp32, .mixed] {
                guard let item = options.first(where: { $0.precision == kind }) else { continue }
                switch status(item) {
                case .installed, .updateAvailable: return item
                default: break
                }
            }
        }
        let selected: MiaiPrecision = choice == .automatic
            ? (options.contains { $0.precision == .fp32 } ? .fp32 : .mixed) : choice
        guard let item = options.first(where: { $0.precision == selected }) else { throw MiaiError.invalidCatalog }
        return item
    }

    public func open(_ variant: MiaiVariant, preferences override: MiaiPreferences? = nil,
                     allowFallback: Bool = true) throws -> MiaiModel {
        try open(modelID: variant.rawValue, preferences: override, allowFallback: allowFallback)
    }

    public func open(modelID: String, preferences override: MiaiPreferences? = nil,
                     allowFallback: Bool = true) throws -> MiaiModel {
        let preference = try override ?? preferences()
        let preferred = try resolve(modelID: modelID, precision: preference.precision)
        do {
            return try open(preferred, hardware: preference.hardware, allowFallback: allowFallback)
        } catch {
            guard allowFallback, preference.precision == .automatic,
                  !(error is CancellationError), error as? MiaiError != .busy,
                  let other = downloads.first(where: { $0.modelID == modelID && $0.id != preferred.id }),
                  status(other) != .notInstalled else { throw error }
            return try open(other, hardware: preference.hardware, allowFallback: true)
        }
    }

    private func open(_ item: MiaiDownload, hardware: MiaiHardware, allowFallback: Bool) throws -> MiaiModel {
        guard fs.fileExists(atPath: folder(item).path) else { throw MiaiError.notInstalled }
        try checkRoot()
        let lease = try Lease(folder(item), exclusive: false)
        defer { lease.release() }
        let info = try receipt(item)
        let current = active(item)
        try info.check(in: current)
        let network = current.appendingPathComponent("Network.mlmodelc")
        return try MiaiModel(compiled: network, descriptor: info.download, hardware: hardware,
                             allowFallback: allowFallback, reloadCPU: { [self] in
            // Reopen only this exact revision. Another process may have updated
            // or removed the model while the session was in use.
            let lease = try Lease(folder(item), exclusive: false)
            defer { lease.release() }
            guard try receipt(item).download == info.download else { throw MiaiError.wrongModel }
            try info.check(in: current)
            return try MiaiModel.load(network, hardware: .cpuOnly)
        })
    }

    /// The directory may be a local mirror or an HTTPS release directory. The
    /// active copy remains available until the candidate passes a prediction.
    @discardableResult
    public func install(_ variant: MiaiVariant, precision: MiaiPrecision? = nil,
                        from folder: URL? = nil,
                        progress: @escaping Progress = { _ in }) async throws -> MiaiDownload {
        let item = try resolve(variant, precision: precision)
        return try await install(item, from: folder, progress: progress)
    }

    @discardableResult
    public func install(_ item: MiaiDownload, from localFolder: URL? = nil,
                        progress: @escaping Progress = { _ in }) async throws -> MiaiDownload {
        guard let verified = currentCatalog(), verified.catalog.models.contains(item) else {
            throw MiaiError.catalogChanged
        }
        let sourceURL = try transport.asset(item, from: localFolder)
        try Task.checkCancellation()
        let parent = folder(item)
        try fs.createDirectory(at: directory, withIntermediateDirectories: true)
        try checkRoot()
        if mkdir(parent.path, 0o700) != 0 && errno != EEXIST { throw MiaiError.unsafeDirectory }
        let lease = try Lease(parent, exclusive: true)
        defer { lease.release() }
        if try fs.contentsOfDirectory(atPath: parent.path).isEmpty {
            try mark(parent, by: item)
        }
        try requireOwned(parent, by: item)
        var excluded = parent
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
        try cleanInterrupted(parent)

        let current = active(item)
        let replacing = fs.fileExists(atPath: current.path)
        if replacing {
            try requireManagedTree(current, by: item)
            if let saved = try? receipt(item), saved.download == item,
               (try? saved.check(in: current)) != nil {
                try Task.checkCancellation()
                progress(.installed)
                return item
            }
        }
        try Task.checkCancellation()
        let work = try newTransaction(in: parent)
        defer { try? fs.removeItem(at: work) }
        let file = work.appendingPathComponent("download.aar")
        try await item.receive(sourceURL, to: file, progress: progress, transport: transport)
        try Task.checkCancellation()
        let staged = work.appendingPathComponent("candidate")
        try fs.createDirectory(at: staged, withIntermediateDirectories: false)
        try MiaiDownload.extractVerified(file, into: staged)
        try fs.removeItem(at: file)
        progress(.compiling)
        try Task.checkCancellation()
        let source = staged.appendingPathComponent("Model.mlpackage")
        let compiled = try await MLModel.compileModel(at: source)
        defer { try? fs.removeItem(at: compiled) }
        let network = staged.appendingPathComponent("Network.mlmodelc")
        try fs.moveItem(at: compiled, to: network)
        try fs.removeItem(at: source)
        progress(.validating)
        try Task.checkCancellation()
        try autoreleasepool {
            try MiaiModel(compiled: network, descriptor: item, hardware: .cpuOnly).smokeTest()
        }
        try mark(staged, by: item)
        let info = try Receipt(download: item, source: verified.source, files: Receipt.inventory(staged))
        try JSONEncoder().encode(info).write(to: staged.appendingPathComponent("receipt.json"))
        try Task.checkCancellation()
        let catalogLock = try Lease(directory, exclusive: false)
        defer { catalogLock.release() }
        guard currentCatalog()?.catalog.models.contains(item) == true else { throw MiaiError.catalogChanged }
        if replacing { try requireManagedTree(current, by: item) }
        try Task.checkCancellation()
        try renameDirectory(staged, current, swap: replacing)
        progress(.installed)
        return item
    }

    /// Remove only this specific artifact, never its sibling or the user's preferences.
    public func remove(_ item: MiaiDownload) throws {
        guard downloads.contains(item) else { throw MiaiError.invalidCatalog }
        let parent = folder(item)
        guard fs.fileExists(atPath: parent.path) else { return }
        try checkRoot()
        let lease = try Lease(parent, exclusive: true)
        defer { lease.release() }
        try requireOwned(parent, by: item)
        try cleanInterrupted(parent)
        let current = active(item)
        guard fs.fileExists(atPath: current.path) else { return }
        try requireManagedTree(current, by: item)
        let work = try newTransaction(in: parent)
        defer { try? fs.removeItem(at: work) }
        try renameDirectory(current, work.appendingPathComponent("retired"), swap: false)
    }

    private func mark(_ folder: URL, by item: MiaiDownload) throws {
        try Data(item.id.utf8).write(to: folder.appendingPathComponent(".miai"), options: .withoutOverwriting)
    }

    private func newTransaction(in parent: URL) throws -> URL {
        let work = parent.appendingPathComponent(".miai-job-" + UUID().uuidString)
        try fs.createDirectory(at: work, withIntermediateDirectories: false)
        return work
    }

    private func cleanInterrupted(_ parent: URL) throws {
        for url in try fs.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) {
            let name = url.lastPathComponent
            guard name.hasPrefix(".miai-job-"),
                  UUID(uuidString: String(name.dropFirst(".miai-job-".count))) != nil else { continue }
            try requireDirectory(url)
            let files = try fs.contentsOfDirectory(atPath: url.path)
            guard Set(files).isSubset(of: ["download.aar", "candidate", "retired"])
            else { throw MiaiError.unsafeDirectory }
            try fs.removeItem(at: url)
        }
    }

    private func renameDirectory(_ from: URL, _ to: URL, swap: Bool) throws {
        guard renamex_np(from.path, to.path, UInt32(swap ? RENAME_SWAP : RENAME_EXCL)) == 0
        else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

struct Receipt: Codable, Sendable {
    let download: MiaiDownload
    let source: SignedCatalog
    let files: [String: String]

    static func inventory(_ folder: URL) throws -> [String: String] {
        var files: [String: String] = [:]
        let fs = FileManager.default
        func visit(_ current: URL, _ prefix: String) throws {
            for url in try fs.contentsOfDirectory(at: current, includingPropertiesForKeys: nil) {
                let name = prefix + url.lastPathComponent
                if name == "receipt.json" { continue }
                let meta = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey])
                guard meta.isSymbolicLink != true else { throw MiaiError.damaged }
                if meta.isDirectory == true {
                    try visit(url, name + "/")
                } else if meta.isRegularFile == true {
                    files[name] = try MiaiDownload.digest(url)
                } else { throw MiaiError.damaged }
            }
        }
        try visit(folder, "")
        return files
    }

    func check(in folder: URL) throws {
        guard try Self.inventory(folder) == files else { throw MiaiError.damaged }
    }
}

/// Directory locks also coordinate separate stores and CLI processes.
private struct Lease {
    let fd: Int32

    init(_ directory: URL, exclusive: Bool) throws {
        let handle = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard handle >= 0 else { throw MiaiError.unsafeDirectory }
        guard flock(handle, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
            Darwin.close(handle)
            throw MiaiError.busy
        }
        fd = handle
    }

    func release() { Darwin.close(fd) }
}
