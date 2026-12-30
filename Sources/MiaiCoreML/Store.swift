import CoreML
import Darwin
import Foundation

/// Each model has its own lock, receipt and atomic installation.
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
        var info = stat() // A reused URL can cache directory attributes across a rename.
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw MiaiError.unsafeDirectory }
    }

    private func folder(_ item: MiaiDownload) -> URL {
        directory.appendingPathComponent(item.id, isDirectory: true)
    }

    private func parentFolder(_ modelID: String) throws -> URL {
        guard MiaiDownload.validID(modelID) else { throw MiaiError.unsafeDirectory }
        return directory.appendingPathComponent(modelID + "-fp32", isDirectory: true)
    }

    private func active(_ item: MiaiDownload) -> URL {
        folder(item).appendingPathComponent("active", isDirectory: true)
    }

    private func requireOwned(_ url: URL, by item: MiaiDownload) throws {
        try requireOwned(url, id: item.id)
    }

    private func requireOwned(_ url: URL, id: String) throws {
        try requireDirectory(url)
        let marker = url.appendingPathComponent(".miai")
        guard let type = try? marker.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]),
              type.isSymbolicLink == false, type.isRegularFile == true, type.fileSize == id.utf8.count,
              (try? Data(contentsOf: marker)) == Data(id.utf8)
        else { throw MiaiError.unsafeDirectory }
    }

    private func requireManagedTree(_ current: URL, by item: MiaiDownload) throws {
        try requireOwned(current, by: item)
        let names = try fs.contentsOfDirectory(atPath: current.path)
        let managed = [".miai", "receipt.json", "Network.mlmodelc", "NOTICE.txt", "MODEL-LICENSE.txt"]
        guard Set(names) == Set(managed) else { throw MiaiError.unsafeDirectory }
        for name in names {
            let type = try current.appendingPathComponent(name).resourceValues(forKeys: [.isSymbolicLinkKey])
            guard type.isSymbolicLink == false else { throw MiaiError.unsafeDirectory }
        }
    }

    private func readReceipt(_ url: URL) throws -> Receipt {
        let saved = try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: url))
        let signed = try saved.source.verify(key: key)
        guard let original = signed.models.first(where: { $0.id == saved.download.id }),
              original == saved.download || (saved.download.legacy && original.sameAsset(as: saved.download))
        else { throw MiaiError.damaged }
        // SDK 0.1.1 drops unknown fields when writing a receipt. Restore only
        // authenticated metadata, never a local label or a different asset.
        return Receipt(download: original, source: saved.source, files: saved.files)
    }

    private func receipt(_ item: MiaiDownload) throws -> Receipt {
        guard MiaiDownload.validID(item.modelID) else { throw MiaiError.unsafeDirectory }
        let current = active(item)
        guard fs.fileExists(atPath: current.path) else { throw MiaiError.notInstalled }
        try checkRoot()
        try requireOwned(folder(item), by: item)
        try requireManagedTree(current, by: item)
        let url = current.appendingPathComponent("receipt.json")
        let type = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard type.isRegularFile == true, (type.fileSize ?? .max) < 4_000_000,
              let info = try? readReceipt(url),
              info.download.id == item.id, !info.files.isEmpty,
              (try? requireDirectory(current.appendingPathComponent("Network.mlmodelc"))) != nil
        else { throw MiaiError.damaged }
        return info
    }

    func localReceipts() -> [Receipt] {
        guard (try? checkRoot()) != nil,
              let folders = try? fs.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                        options: [.skipsHiddenFiles]) else { return [] }
        return folders.compactMap { parent -> Receipt? in
            let name = parent.lastPathComponent
            guard name.hasSuffix("-fp32"),
                  (try? requireDirectory(parent)) != nil else { return nil }
            let current = parent.appendingPathComponent("active")
            let record = current.appendingPathComponent("receipt.json")
            guard (try? requireDirectory(current)) != nil,
                  let type = try? record.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  type.isRegularFile == true, type.isSymbolicLink == false, (type.fileSize ?? .max) < 4_000_000,
                  let info = try? readReceipt(record),
                  info.download.id == name, (try? requireOwned(parent, by: info.download)) != nil,
                  (try? requireOwned(current, by: info.download)) != nil,
                  !info.files.isEmpty else { return nil }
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
        // A family ID cannot silently switch table or move an installation backwards.
        let previous = (currentCatalog()?.catalog.models ?? []) + localReceipts().map(\.download)
        for item in catalog.models {
            for prior in previous where item.modelID.lowercased() == prior.modelID.lowercased() {
                guard item.modelID == prior.modelID, item.variant == prior.variant else {
                    throw MiaiError.incompatibleCatalog
                }
                guard item.version.compare(prior.version, options: .numeric) != .orderedAscending else {
                    throw MiaiError.staleCatalog
                }
            }
        }
        // fileExists follows symlinks and reports a dangling link as absent.
        var entry = stat()
        if lstat(cacheURL.path, &entry) == 0 {
            guard entry.st_mode & S_IFMT == S_IFREG else { throw MiaiError.unsafeDirectory }
        } else if errno != ENOENT { throw MiaiError.unsafeDirectory }
        try Task.checkCancellation()
        try JSONEncoder().encode(source).write(to: cacheURL, options: .atomic)
        return catalog
    }

    private func checkInstallation(_ info: Receipt, in current: URL) throws {
        try info.check(in: current)
        let network = current.appendingPathComponent("Network.mlmodelc")
        let model = try MiaiModel(compiled: network, descriptor: info.download, hardware: .cpuOnly,
                                  allowFallback: false)
        try model.smokeTest()
    }

    public func status(_ item: MiaiDownload) -> MiaiStatus { inspect(item).status }

    /// Hash and predict once. Only return a descriptor if the installed bytes work.
    public func inspect(_ item: MiaiDownload) -> MiaiInstallation {
        do {
            let parent = try parentFolder(item.modelID)
            guard fs.fileExists(atPath: parent.path) else { return .init(.notInstalled) }
            try checkRoot()
            let lease = try Lease(parent, exclusive: false)
            defer { lease.release() }
            let info = try receipt(item)
            try checkInstallation(info, in: active(item))
            let installed = info.download
            if installed.sameAsset(as: item) {
                let authenticated = cachedCatalog?.models.contains(item) == true
                return .init(.installed(version: installed.version), authenticated ? item : installed)
            }
            return .init(.updateAvailable(installed: installed.version, available: item.version), installed)
        } catch MiaiError.notInstalled { return .init(.notInstalled) }
        catch MiaiError.busy { return .init(.busy) }
        catch { return .init(.damaged) }
    }

    /// Owned entries without a usable receipt or a current listing. No guessed URLs.
    public var unlistedModelIDs: [String] {
        let known = Set(downloads.map(\.modelID))
        guard (try? checkRoot()) != nil,
              let names = try? fs.contentsOfDirectory(atPath: directory.path) else { return [] }
        return names.compactMap { name -> String? in
            guard name.hasSuffix("-fp32") else { return nil }
            let modelID = String(name.dropLast(5))
            guard !known.contains(modelID), let parent = try? parentFolder(modelID),
                  (try? requireOwned(parent, id: name)) != nil,
                  (try? requireOwned(parent.appendingPathComponent("active"), id: name)) != nil else { return nil }
            return modelID
        }.sorted()
    }

    public func resolve(_ variant: MiaiVariant) throws -> MiaiDownload {
        try resolve(modelID: variant.rawValue)
    }

    public func resolve(modelID: String) throws -> MiaiDownload {
        guard let item = downloads.first(where: { $0.modelID == modelID }) else {
            throw cachedCatalog == nil ? MiaiError.missingCatalog : MiaiError.invalidCatalog
        }
        return item
    }

    public func open(_ variant: MiaiVariant, preferences override: MiaiPreferences? = nil,
                     allowFallback: Bool = true) throws -> MiaiModel {
        try open(modelID: variant.rawValue, preferences: override, allowFallback: allowFallback)
    }

    public func open(modelID: String, preferences override: MiaiPreferences? = nil,
                     allowFallback: Bool = true) throws -> MiaiModel {
        let preference = try override ?? preferences()
        try Task.checkCancellation()
        let item = try resolve(modelID: modelID)
        return try open(item, hardware: preference.hardware, allowFallback: allowFallback)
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
        let loaded = info.download.sameAsset(as: item) ? item : info.download
        let model = try MiaiModel(compiled: network, descriptor: loaded, hardware: hardware,
                             allowFallback: allowFallback, reloadCPU: { [self] in
            // Reopen only this exact revision. Another process may have updated
            // or removed the model while the session was in use.
            let lease = try Lease(folder(item), exclusive: false)
            defer { lease.release() }
            guard try receipt(item).download.sameAsset(as: info.download) else { throw MiaiError.wrongModel }
            try info.check(in: current)
            return try MiaiModel.load(network, hardware: .cpuOnly)
        })
        try model.smokeTest()
        return model
    }

    /// The optional directory is a local mirror. Without one, the pinned release URL is used. The
    /// active copy remains available until the candidate passes a prediction.
    @discardableResult
    public func install(_ variant: MiaiVariant,
                        from folder: URL? = nil,
                        progress: @escaping Progress = { _ in }) async throws -> MiaiDownload {
        let item = try resolve(variant)
        return try await install(item, from: folder, progress: progress)
    }

    @discardableResult
    public func install(_ item: MiaiDownload, from localFolder: URL? = nil,
                        redownload: Bool = false,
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
            try requireOwned(current, by: item)
            if !redownload, let saved = try? receipt(item), saved.download.sameAsset(as: item),
               (try? checkInstallation(saved, in: current)) != nil {
                let catalogLock = try Lease(directory, exclusive: false)
                defer { catalogLock.release() }
                guard currentCatalog()?.catalog.models.contains(item) == true else { throw MiaiError.catalogChanged }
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
        if replacing { try requireOwned(current, by: item) }
        let preserve = replacing && needsPreservation(current, id: item.id)
        try Task.checkCancellation()
        if preserve {
            // Move to a non-temporary name *before* swapping. Even a hard stop cannot
            // leave user files in a transaction directory subject to automatic cleanup.
            let backup = preservedLocation(in: parent)
            try renameDirectory(staged, backup, swap: false)
            do {
                try Task.checkCancellation()
                try renameDirectory(backup, current, swap: true)
            } catch {
                try? fs.removeItem(at: backup) // our unpublished candidate
                throw error
            }
        } else {
            try renameDirectory(staged, current, swap: replacing)
        }
        progress(.installed)
        return item
    }

    private func preservedLocation(in parent: URL) -> URL {
        parent.appendingPathComponent("Preserved-" + UUID().uuidString, isDirectory: true)
    }

    /// Never discard untracked files, unexpected links, or a tree whose ownership
    /// can no longer be reconstructed from its signed descriptor and file list.
    private func needsPreservation(_ current: URL, id: String) -> Bool {
        let url = current.appendingPathComponent("receipt.json")
        guard let meta = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              meta.isRegularFile == true, meta.isSymbolicLink == false, (meta.fileSize ?? .max) < 4_000_000,
              let saved = try? readReceipt(url),
              saved.download.id == id,
              (try? requireManagedTree(current, by: saved.download)) != nil,
              let files = try? Receipt.inventory(current) else { return true }
        return !Set(files.keys).isSubset(of: saved.files.keys)
    }

    /// Returns the preservation directory, if removing an installation containing
    /// unrecognized files. Removing one model never removes another or its settings.
    @discardableResult
    public func remove(_ item: MiaiDownload) throws -> URL? {
        guard downloads.contains(item) || localReceipts().contains(where: { $0.download == item })
        else { throw MiaiError.invalidCatalog }
        return try removeLocal(modelID: item.modelID, expected: item)
    }

    /// Also works for a delisted model with a damaged receipt and intact ownership markers.
    @discardableResult
    public func removeLocal(modelID: String) throws -> URL? {
        try removeLocal(modelID: modelID, expected: nil)
    }

    private func removeLocal(modelID: String, expected: MiaiDownload?) throws -> URL? {
        try Task.checkCancellation()
        let parent = try parentFolder(modelID)
        let id = modelID + "-fp32"
        guard fs.fileExists(atPath: parent.path) else { return nil }
        try checkRoot()
        let lease = try Lease(parent, exclusive: true)
        defer { lease.release() }
        try requireOwned(parent, id: id)
        try cleanInterrupted(parent)
        let current = parent.appendingPathComponent("active")
        guard fs.fileExists(atPath: current.path) else { return nil }
        try requireOwned(current, id: id)
        if let expected, let actual = try? receipt(expected).download,
           expected != actual, currentCatalog()?.catalog.models.contains(expected) != true {
            throw MiaiError.catalogChanged
        }
        if needsPreservation(current, id: id) {
            let saved = preservedLocation(in: parent)
            try Task.checkCancellation()
            try renameDirectory(current, saved, swap: false)
            return saved
        }
        let work = try newTransaction(in: parent)
        defer { try? fs.removeItem(at: work) }
        try Task.checkCancellation()
        try renameDirectory(current, work.appendingPathComponent("retired"), swap: false)
        return nil
    }

    private func mark(_ folder: URL, by item: MiaiDownload) throws {
        try Data(item.id.utf8).write(to: folder.appendingPathComponent(".miai"), options: .withoutOverwriting)
    }

    private func newTransaction(in parent: URL) throws -> URL {
        let work = parent.appendingPathComponent(".miai-job-" + UUID().uuidString)
        try fs.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try Data(work.lastPathComponent.utf8).write(to: work.appendingPathComponent(".miai"),
                                                       options: .withoutOverwriting)
            return work
        } catch {
            _ = rmdir(work.path)
            throw error
        }
    }

    private func cleanInterrupted(_ parent: URL) throws {
        for url in try fs.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) {
            let name = url.lastPathComponent
            guard name.hasPrefix(".miai-job-"),
                  UUID(uuidString: String(name.dropFirst(".miai-job-".count))) != nil else { continue }
            // A matching name alone never authorizes deletion. Ignore foreign
            // siblings so they cannot block repair or removal of the active model.
            guard (try? requireOwned(url, id: name)) != nil else { continue }
            if try containsForeignFiles(url, parent: parent) {
                try renameDirectory(url, preservedLocation(in: parent), swap: false)
            } else {
                try fs.removeItem(at: url)
            }
        }
    }

    private func containsForeignFiles(_ work: URL, parent: URL) throws -> Bool {
        for child in try fs.contentsOfDirectory(at: work, includingPropertiesForKeys: nil) {
            let type = try child.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey])
            guard type.isSymbolicLink == false else { return true }
            switch child.lastPathComponent {
            case ".miai", "download.aar":
                guard type.isRegularFile == true else { return true }
            case "retired":
                if needsPreservation(child, id: parent.lastPathComponent) { return true }
            case "candidate":
                guard type.isDirectory == true else { return true }
                let names = try fs.contentsOfDirectory(atPath: child.path)
                if names.contains("receipt.json") {
                    if needsPreservation(child, id: parent.lastPathComponent) { return true }
                } else {
                    let eligible = [".miai", "NOTICE.txt", "MODEL-LICENSE.txt", "Model.mlpackage", "Network.mlmodelc"]
                    guard Set(names).isSubset(of: eligible) else { return true }
                    // Only a partially extracted archive has a known file layout.
                    // Keep an unreceipted compiled tree if interrupted before inventory.
                    if names.contains("Network.mlmodelc") { return true }
                    let paths = try Receipt.inventory(child).keys
                    if !Set(paths).isSubset(of: MiaiDownload.packageFiles.union([".miai"])) { return true }
                }
            default: return true
            }
        }
        return false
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
            let children = try fs.contentsOfDirectory(at: current, includingPropertiesForKeys: nil)
            // Empty subdirectories also carry ownership information. A repair
            // must not silently discard an untracked folder in the compiled tree.
            if children.isEmpty && !prefix.isEmpty { files[prefix] = "directory" }
            for url in children {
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
struct Lease {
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
