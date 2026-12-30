import Foundation

struct CatalogTransport: Sendable {
    #if MIAI_LOOPBACK_TESTS
    static var isTestBuild: Bool { true }
    private var testEndpoint: URL? {
        guard let value = ProcessInfo.processInfo.environment["MIAI_TEST_ENDPOINT"],
              let url = URL(string: value), url.scheme == "http", url.host == "127.0.0.1",
              url.user == nil, url.password == nil, url.port != nil else { return nil }
        return url
    }
    #endif

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 900
        return URLSession(configuration: config)
    }

    func asset(_ item: MiaiDownload, from folder: URL?) throws -> URL {
        if let folder {
            if folder.isFileURL { return folder.appendingPathComponent(item.filename) }
            #if MIAI_LOOPBACK_TESTS
            if loopback(folder) { return folder.appendingPathComponent(item.filename) }
            #endif
            throw MiaiError.invalidURL
        }
        return item.url
    }

    #if MIAI_LOOPBACK_TESTS
    private func loopback(_ url: URL) -> Bool {
        guard let base = testEndpoint else { return false }
        return url.scheme == "http" && url.host == base.host && url.port == base.port &&
               url.user == nil && url.password == nil
    }
    #endif

    func allowsRedirect(_ url: URL, original: URL) -> Bool {
        #if MIAI_LOOPBACK_TESTS
        if loopback(original) { return loopback(url) }
        #endif
        guard original.scheme == "https", original.host == "github.com", url.scheme == "https",
              url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { return false }
        return url.host == "release-assets.githubusercontent.com" || url.host == "objects.githubusercontent.com"
    }

    func acceptsResponse(_ url: URL?, original: URL) -> Bool {
        guard let url else { return false }
        return url == original || allowsRedirect(url, original: original)
    }

    func catalogFile(_ name: String, limit: Int, nonce: String? = nil) async throws -> Data {
        var endpoint = MiaiCatalog.endpoint
        #if MIAI_LOOPBACK_TESTS
        if let testEndpoint { endpoint = testEndpoint }
        #endif
        var url = endpoint.appendingPathComponent(name)
        if let nonce { url.append(queryItems: [URLQueryItem(name: "pair", value: nonce)]) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let session = Self.session()
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(for: request, delegate: NoRedirect())
        guard let http = response as? HTTPURLResponse, http.url == url else { throw MiaiError.invalidURL }
        guard http.statusCode == 200 else { throw MiaiError.response(http.statusCode) }
        guard http.expectedContentLength <= limit else { throw MiaiError.sizeMismatch }
        var data = Data()
        for try await byte in stream {
            guard data.count < limit else { throw MiaiError.sizeMismatch }
            data.append(byte)
        }
        try Task.checkCancellation()
        return data
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
