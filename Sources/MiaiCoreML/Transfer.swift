import AppleArchive
import CryptoKit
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
            let (temporary, reply) = try await session.download(for: request, delegate: delegate)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try Task.checkCancellation()
            guard let response = reply as? HTTPURLResponse else { throw MiaiError.invalidURL }
            guard response.statusCode == 200 else { throw MiaiError.response(response.statusCode) }
            guard let final = response.url, final == source || transport.allowsRedirect(final, original: source)
            else { throw MiaiError.invalidURL }
            try FileManager.default.moveItem(at: temporary, to: file)
        }
        try Task.checkCancellation()
        progress(.downloading(received: byteCount, total: byteCount))
        progress(.verifying)
        guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(byteCount)
        else { throw MiaiError.sizeMismatch }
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

    // Only called on archives matching the trusted catalog packaged with the app.
    static func extractVerified(_ file: URL, into folder: URL) throws {
        try ArchiveByteStream.withFileStream(path: FilePath(file.path), mode: .readOnly,
                                             options: [], permissions: []) { bytes in
            try ArchiveByteStream.withDecompressionStream(readingFrom: bytes) { data in
                try ArchiveStream.withDecodeStream(readingFrom: data) { source in
                    try ArchiveStream.withExtractStream(extractingTo: FilePath(folder.path)) { sink in
                        _ = try ArchiveStream.process(readingFrom: source, writingTo: sink)
                    }
                }
            }
        }
        let children = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        guard Set(children) == ["Model.mlpackage", "NOTICE.txt", "MODEL-LICENSE.txt"] else {
            throw MiaiError.invalidArchive
        }
    }
}

private final class DownloadProgress: NSObject, URLSessionDownloadDelegate {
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
