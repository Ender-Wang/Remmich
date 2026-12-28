import Foundation

actor PhotonPlaceClient: PlaceLookingUp, PlaceCacheActivityReading {
    private let session: URLSession
    private let transfers: LibraryTransferQueue?

    init(session: URLSession) {
        self.session = session
        transfers = nil
    }

    init(transfers: LibraryTransferQueue? = .shared) {
        self.transfers = transfers
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        session = URLSession(configuration: configuration)
    }

    func lookup(_ coordinate: PlaceCoordinate, endpoint: URL, language: PlaceLanguage) async throws -> PlaceLocation? {
        try await lookup(coordinate, endpoint: endpoint, language: language, automatic: false)
    }

    func lookup(_ coordinate: PlaceCoordinate, endpoint: URL, language: PlaceLanguage, automatic: Bool) async throws -> PlaceLocation? {
        try await lookup(coordinate, endpoint: endpoint, language: language, automatic: automatic, cache: nil)
    }

    func lookup(_ key: PlaceCacheKey, scope: MediaAccountScope, automatic: Bool) async throws -> PlaceLocation? {
        try await lookup(key.coordinate, endpoint: key.endpoint, language: key.language, automatic: automatic,
                         cache: (key, scope))
    }

    func configureCache(scope: MediaAccountScope, preferences: MapsPlacesPreferences, reset: Bool) async throws {
        try await transfers?.configurePlaces(scope: scope, preferences: preferences, reset: reset)
    }

    func prefetchCache(_ keys: [PlaceCacheKey], scope: MediaAccountScope) async throws {
        try await transfers?.prefetchPlaces(keys, scope: scope)
    }

    func finishCacheLookup(_ key: PlaceCacheKey, scope: MediaAccountScope) async {
        try? await transfers?.finishPlaceLookup(key, scope: scope)
    }

    func cacheActivity(scope: MediaAccountScope, key: PlaceCacheKey?) async -> PlaceCacheTransferActivity {
        await transfers?.placeCacheActivity(scope: scope, key: key) ?? .init()
    }

    private func lookup(_ coordinate: PlaceCoordinate, endpoint: URL, language: PlaceLanguage, automatic: Bool,
                        cache: (PlaceCacheKey, MediaAccountScope)?) async throws -> PlaceLocation?
    {
        try Task.checkCancellation()
        let isPublic = PlaceCacheKey.isPublicService(endpoint)
        guard !automatic || !isPublic else { throw PlaceLookupError.automaticPublicService }
        let transfer = automatic ? cache : nil
        let decoded = try await response(Self.request(coordinate, endpoint: endpoint, language: language), automatic: automatic, cache: transfer)
        let initial = decoded.selection(at: coordinate, language: language)
        guard !isPublic, let filter = initial.filter else { return initial.location }
        do {
            try Task.checkCancellation()
            let request = Self.request(coordinate, endpoint: endpoint, language: language, filter: filter)
            // Even a viewer-initiated refinement must never redirect to public Photon.
            let additional = try await response(request, automatic: true, cache: transfer)
            return decoded.selection(at: coordinate, language: language, additional: additional).location
        } catch {
            try Task.checkCancellation()
            if error is CancellationError || error as? PlaceLookupError == .automaticPublicService {
                throw error
            }
            // A failed optional context lookup must not discard a usable address.
            if let fallback = initial.location {
                // The managed cache records a partial result and schedules its normal retry.
                guard cache != nil else { return fallback }
                throw PlaceLookupError.contextFailed(fallback, message: error.localizedDescription, retryAfter: (error as? PlaceLookupError)?.retryDelay)
            }
            throw error
        }
    }

    private func response(_ request: URLRequest, automatic: Bool, cache: (PlaceCacheKey, MediaAccountScope)?) async throws -> PhotonResponse {
        let data: Data
        let response: URLResponse
        if let transfers, let (key, scope) = cache {
            let result = try await transfers.placeData(for: request, key: key, scope: scope)
            data = result.data
            response = result.response
        } else {
            do {
                (data, response) = try await session.data(for: request, delegate: PhotonRedirectPolicy(automatic: automatic))
            } catch let error as NSError where error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled {
                throw CancellationError()
            }
        }
        try Task.checkCancellation()
        guard let response = response as? HTTPURLResponse else { throw PlaceLookupError.invalidResponse }
        // A background URLSession follows server redirects itself. Never accept
        // a public-service result into the automatic queue or request its context.
        if automatic, let url = response.url, PlaceCacheKey.isPublicService(url) {
            throw PlaceLookupError.automaticPublicService
        }
        if automatic, (300 ..< 400).contains(response.statusCode),
           let target = response.value(forHTTPHeaderField: "Location"),
           let url = URL(string: target, relativeTo: response.url), PlaceCacheKey.isPublicService(url)
        {
            throw PlaceLookupError.automaticPublicService
        }
        guard response.statusCode == 200 else {
            throw PlaceLookupError.httpStatus(response.statusCode, retryAfter: Self.retryDelay(response.value(forHTTPHeaderField: "Retry-After")))
        }
        guard data.count <= 1_048_576 else { throw PlaceLookupError.invalidResponse }
        return try JSONDecoder().decode(PhotonResponse.self, from: data)
    }

    nonisolated static func request(_ coordinate: PlaceCoordinate, endpoint: URL, language: PlaceLanguage, filter: PhotonResponse.Filter? = nil) -> URLRequest {
        var components = URLComponents(url: endpoint.appending(path: "reverse"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            .init(name: "lat", value: String(coordinate.latitude)),
            .init(name: "lon", value: String(coordinate.longitude)),
            .init(name: "lang", value: language.photonValue),
            .init(name: "limit", value: filter == .parks ? "10" : "5"),
        ]
        if let filter {
            let tags = filter == .parks ? PhotonResponse.parks : PhotonResponse.venues
            components.queryItems?.append(contentsOf: tags.map { .init(name: "osm_tag", value: $0) })
            components.queryItems?.append(.init(name: "radius", value: "2"))
        }
        var request = URLRequest(url: components.url!)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Remmich/0.5 (+https://github.com/Ender-Wang/Remmich)", forHTTPHeaderField: "User-Agent")
        return request
    }

    nonisolated static func retryDelay(_ header: String?, now: Date = .now) -> TimeInterval? {
        guard let header else { return nil }
        if let seconds = TimeInterval(header), seconds.isFinite {
            return max(0, seconds)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: header).map { max(0, $0.timeIntervalSince(now)) }
    }
}

private final nonisolated class PhotonRedirectPolicy: NSObject, URLSessionTaskDelegate {
    let automatic: Bool
    init(automatic: Bool) {
        self.automatic = automatic
    }

    func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void)
    {
        if automatic, let url = request.url, PlaceCacheKey.isPublicService(url) {
            completionHandler(nil)
        } else {
            completionHandler(request)
        }
    }
}
