import AppleArchive
import CryptoKit
import Darwin
import Foundation
import System

extension MiaiDownload {
    func receive(_ source: URL, to file: URL, progress: @escaping MiaiModelStore.Progress,
                 transport: CatalogTransport) async throws {
        try Task.checkCancellation()
        progress(.downloading(received: 0, total: byteCount))
        if source.isFileURL {
            let attributes = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
                  attributes.fileSize == Int(byteCount) else { throw MiaiError.sizeMismatch }
            try FileManager.default.copyItem(at: source, to: file)
        } else {
            let session = CatalogTransport.session()
            defer { session.invalidateAndCancel() }
            let delegate = DownloadProgress(limit: byteCount, notify: progress, transport: transport)
            var request = URLRequest(url: source)
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let temporary: URL
            let reply: URLResponse
            do {
                (temporary, reply) = try await session.download(for: request, delegate: delegate)
            } catch {
                try delegate.rethrowTransfer(error)
            }
            defer { try? FileManager.default.removeItem(at: temporary) }
            try Task.checkCancellation()
            guard !delegate.exceeded else { throw MiaiError.sizeMismatch }
            guard let response = reply as? HTTPURLResponse else { throw MiaiError.invalidURL }
            guard response.statusCode == 200 else { throw MiaiError.response(response.statusCode) }
            guard transport.acceptsResponse(response.url, original: source) else { throw MiaiError.invalidURL }
            try FileManager.default.moveItem(at: temporary, to: file)
        }
        try Task.checkCancellation()
        guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(byteCount)
        else { throw MiaiError.sizeMismatch }
        progress(.downloading(received: byteCount, total: byteCount))
        progress(.verifying)
        try Task.checkCancellation()
        guard try Self.digest(file) == sha256 else { throw MiaiError.badDigest }
    }

    static func digest(_ url: URL) throws -> String {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var hash = SHA256()
        while let part = try input.read(upToCount: 1 << 20), !part.isEmpty {
            try Task.checkCancellation()
            hash.update(data: part)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static let packageFiles: Set<String> = [
        "NOTICE.txt", "MODEL-LICENSE.txt", "Model.mlpackage/Manifest.json",
        "Model.mlpackage/Data/com.apple.CoreML/model.mlmodel",
        "Model.mlpackage/Data/com.apple.CoreML/weights/weight.bin"
    ]
    static let packageDirectories: Set<String> = [
        "", "Model.mlpackage", "Model.mlpackage/Data", "Model.mlpackage/Data/com.apple.CoreML",
        "Model.mlpackage/Data/com.apple.CoreML/weights"
    ]

    // Only called on archives matching the verified signed catalog. Decode the
    // fixed contract directly, never apply arbitrary paths, links or attributes.
    static func extractVerified(_ file: URL, into folder: URL) throws {
        let fs = FileManager.default
        let type = try folder.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard type.isDirectory == true, type.isSymbolicLink == false,
              try fs.contentsOfDirectory(atPath: folder.path).isEmpty else { throw MiaiError.unsafeDirectory }
        var files = packageFiles
        var directories = packageDirectories
        var remaining: UInt64 = 1 << 30
        try ArchiveByteStream.withFileStream(path: FilePath(file.path), mode: .readOnly,
                                             options: [], permissions: []) { bytes in
            try ArchiveByteStream.withDecompressionStream(readingFrom: bytes) { data in
                try ArchiveStream.withDecodeStream(readingFrom: data) { source in
                    while let entry = try source.readHeader() {
                        try Task.checkCancellation()
                        guard case .string(_, let path) = entry.field(forKey: .init("PAT")) else {
                            throw MiaiError.invalidArchive
                        }
                        let out = folder.appendingPathComponent(path)
                        if entry.entryType == .directory {
                            guard entry.count == 2, directories.remove(path) != nil else {
                                throw MiaiError.invalidArchive
                            }
                            if !path.isEmpty { try fs.createDirectory(at: out, withIntermediateDirectories: false) }
                            continue
                        }
                        guard entry.entryType == .regularFile, entry.count == 4,
                              files.remove(path) != nil,
                              case .uint(_, let size) = entry.field(forKey: .init("SIZ")),
                              case .blob(let key, let count, _) = entry.field(forKey: .init("DAT")),
                              size == count, size > 0, size <= remaining else { throw MiaiError.invalidArchive }
                        remaining -= size
                        try writeFile(source, key: key, size: Int(size), to: out)
                    }
                }
            }
        }
        guard files.isEmpty, directories.isEmpty else { throw MiaiError.invalidArchive }
    }

    private static func writeFile(_ source: ArchiveStream, key: ArchiveHeader.FieldKey,
                                  size: Int, to url: URL) throws {
        let fd = Darwin.open(url.path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw MiaiError.unsafeDirectory }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var left = size
        while left > 0 {
            try Task.checkCancellation()
            var data = Data(count: min(left, 1 << 20))
            try data.withUnsafeMutableBytes { try source.readBlob(key: key, into: $0) }
            try handle.write(contentsOf: data)
            left -= data.count
        }
        try handle.close()
    }
}

final class DownloadProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var tooLarge = false
    var exceeded: Bool { lock.withLock { tooLarge } }

    func rethrowTransfer(_ error: Error) throws -> Never {
        if exceeded { throw MiaiError.sizeMismatch }
        try Task.checkCancellation()
        throw error
    }

    let limit: Int64
    let notify: MiaiModelStore.Progress

    let transport: CatalogTransport

    init(limit: Int64, notify: @escaping MiaiModelStore.Progress, transport: CatalogTransport) {
        self.transport = transport
        self.limit = limit
        self.notify = notify
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData count: Int64, totalBytesWritten written: Int64,
                    totalBytesExpectedToWrite expected: Int64) {
        guard written <= limit, expected <= limit else {
            lock.withLock { tooLarge = true }
            downloadTask.cancel()
            return
        }
        notify(.downloading(received: written, total: limit))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let url = request.url, let original = task.originalRequest?.url,
              transport.allowsRedirect(url, original: original)
        else { completionHandler(nil); return }
        completionHandler(request)
    }
}
