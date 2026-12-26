import Foundation

/// Reads response headers only. This session never joins the export queue.
final nonisolated class MediaExportSizeProbe: NSObject, URLSessionTaskDelegate {
    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.httpMaximumConnectionsPerHost = 2
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 8
        return URLSession(configuration: configuration, delegate: MediaExportSizeProbe(), delegateQueue: nil)
    }

    static func size(for request: URLRequest, tier: MediaExportTier, session: URLSession) async -> Int64? {
        var request = request
        request.httpMethod = "HEAD"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        guard let response = await headers(request, session: session) else { return nil }
        if let size = length(response, tier: tier) { return size }
        // Some reverse proxies omit the length on HEAD or reject the method.
        guard [405, 501].contains(response.statusCode) ||
            (response.statusCode == 200 && isMedia(response, tier: tier)) else { return nil }
        request.httpMethod = "GET"
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        guard let partial = await headers(request, session: session) else { return nil }
        return length(partial, tier: tier)
    }

    private static func headers(_ request: URLRequest, session: URLSession) async -> HTTPURLResponse? {
        guard !Task.isCancelled, let (bytes, response) = try? await session.bytes(for: request) else { return nil }
        // Stop at the headers even if the server ignored Range.
        bytes.task.cancel()
        return response as? HTTPURLResponse
    }

    private static func isMedia(_ response: HTTPURLResponse, tier: MediaExportTier) -> Bool {
        if let encoding = response.value(forHTTPHeaderField: "Content-Encoding"), encoding.lowercased() != "identity" {
            return false
        }
        // Foundation can infer text/plain when a bodyless response omits Content-Type.
        if response.value(forHTTPHeaderField: "Content-Type") != nil, let mime = response.mimeType?.lowercased() {
            guard mime.hasPrefix("image/") || mime.hasPrefix("video/") || mime == "application/octet-stream",
                  !mime.contains("mpegurl") else { return false }
        }
        if tier == .full, let url = response.url,
           URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "size" && $0.value == "preview" }) == true
        {
            return false
        }
        return true
    }

    static func length(_ response: HTTPURLResponse, tier: MediaExportTier) -> Int64? {
        guard response.statusCode == 200 || response.statusCode == 206, isMedia(response, tier: tier) else { return nil }
        if response.statusCode == 206 || response.value(forHTTPHeaderField: "Content-Range") != nil {
            guard let range = AuthenticatedVideoStreamSource.parsedContentRange(response: response),
                  range.range.upperBound <= range.totalLength else { return nil }
            return range.totalLength
        }
        guard let header = response.value(forHTTPHeaderField: "Content-Length"),
              let bytes = Int64(header), bytes > 0 else { return nil }
        return bytes
    }

    func urlSession(_: URLSession, task: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void)
    {
        completionHandler(Self.redirect(original: task.originalRequest, proposed: request))
    }

    static func redirect(original: URLRequest?, proposed: URLRequest) -> URLRequest? {
        guard let original, let url = proposed.url, ["https", "http"].contains(url.scheme?.lowercased()),
              original.url?.scheme != "https" || url.scheme == "https" else { return nil }
        var next = proposed
        next.httpMethod = original.httpMethod
        next.setValue(nil, forHTTPHeaderField: "Authorization")
        next.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        next.setValue(original.value(forHTTPHeaderField: "Range"), forHTTPHeaderField: "Range")
        return MediaRedirectAuthorizationDelegate.redirectRequest(originalRequest: original, proposedRequest: next)
    }
}
