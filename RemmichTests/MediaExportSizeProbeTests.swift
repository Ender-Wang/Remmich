import Foundation
import Testing
@testable import Remmich

struct MediaExportSizeProbeTests {
    private let url = URL(string: "https://media.invalid/api/assets/asset/thumbnail?size=fullsize")!

    @Test func sizesExcludeChunksErrorsPlaylistsAndDowngradedFullResponses() {
        func length(_ status: Int, _ fields: [String: String], target: URL? = nil, tier: MediaExportTier = .full) -> Int64? {
            let response = HTTPURLResponse(url: target ?? url, statusCode: status, httpVersion: nil, headerFields: fields)!
            return MediaExportSizeProbe.length(response, tier: tier)
        }
        let fields = ["Content-Length": "321", "Content-Type": "image/jpeg"]
        #expect(length(200, fields) == 321)
        #expect(length(200, [:]) == nil)
        #expect(length(401, fields) == nil)
        #expect(length(206, fields) == nil)
        #expect(length(206, ["Content-Range": "bytes 0-0/*", "Content-Length": "1"]) == nil)
        #expect(length(206, ["Content-Range": "bytes 0-9/5"]) == nil)
        #expect(length(206, ["Content-Range": "bytes 0-0/5123456789", "Content-Length": "1"], tier: .playback) == 5_123_456_789)
        #expect(length(200, ["Content-Length": "9", "Content-Type": "application/vnd.apple.mpegurl"], tier: .playback) == nil)
        #expect(length(200, ["Content-Length": "9", "Content-Type": "text/html"]) == nil)
        #expect(length(200, fields, target: URL(string: "https://media.invalid/thumbnail?size=preview")) == nil)
        #expect(length(200, fields, target: URL(string: "https://media.invalid/original")) == 321)
    }

    @Test func redirectsKeepHeaderProbesBodylessAndCredentialsOnTheOriginalServer() throws {
        var original = URLRequest(url: url)
        original.httpMethod = "HEAD"
        original.setValue("Bearer example", forHTTPHeaderField: "Authorization")
        let redirected = URLRequest(url: url.deletingLastPathComponent().appending(path: "original"))
        let same = try #require(MediaExportSizeProbe.redirect(original: original, proposed: redirected))
        #expect(same.httpMethod == "HEAD")
        #expect(same.value(forHTTPHeaderField: "Authorization") == "Bearer example")
        var foreign = original
        foreign.url = URL(string: "https://cdn.invalid/file")
        let next = try #require(MediaExportSizeProbe.redirect(original: original, proposed: foreign))
        #expect(next.value(forHTTPHeaderField: "Authorization") == nil)
        foreign.url = URL(string: "http://media.invalid/file")
        #expect(MediaExportSizeProbe.redirect(original: original, proposed: foreign) == nil)
    }

    @Test func headAndSingleByteFallbackUseTheAuthenticatedExportRequest() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ExportSizeProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("Bearer example", forHTTPHeaderField: "Authorization")
        #expect(await MediaExportSizeProbe.size(for: request, tier: .full, session: session) == 1200)
        request.url = url.appending(path: "range")
        #expect(await MediaExportSizeProbe.size(for: request, tier: .playback, session: session) == 9876)
        request.url = url.appending(path: "login")
        #expect(await MediaExportSizeProbe.size(for: request, tier: .original, session: session) == nil)
    }
}

private final nonisolated class ExportSizeProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, request.value(forHTTPHeaderField: "Authorization") == "Bearer example" else {
            client?.urlProtocol(self, didFailWithError: URLError(.userAuthenticationRequired))
            return
        }
        let status: Int
        let headers: [String: String]
        if request.httpMethod == "HEAD" {
            status = url.lastPathComponent == "range" ? 405 : 200
            headers = url.lastPathComponent == "login" ? ["Content-Type": "text/html"] : ["Content-Length": "1200"]
        } else if request.httpMethod == "GET", request.value(forHTTPHeaderField: "Range") == "bytes=0-0" {
            status = 206
            headers = ["Content-Range": "bytes 0-0/9876", "Content-Length": "1"]
        } else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
