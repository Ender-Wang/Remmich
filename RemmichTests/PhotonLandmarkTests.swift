import Foundation
import Synchronization
import Testing
@testable import Remmich

struct PhotonLandmarkTests {
    // Synthetic coordinates. The server lists the mall and businesses, but no theatre.
    private let capture = PlaceCoordinate(latitude: 31.1235, longitude: 121.1235)!
    private let road = #"{"properties":{"osm_key":"highway","name":"Road","countrycode":"cn","district":"南京西路街道","city":"上海","country":"中国"},"geometry":{"type":"Point","coordinates":[121.1235,31.1235]}}"#
    private let cafe = #"{"properties":{"osm_key":"amenity","osm_value":"cafe","name":"Manner Coffee","countrycode":"CN"},"geometry":{"type":"Point","coordinates":[121.1235,31.1236]}}"#

    private func area(_ tag: String, _ name: String, _ extent: String = "[121.123,31.124,121.124,31.123]", country: String = "CN") -> String {
        let pair = tag.split(separator: ":")
        return #"{"properties":{"osm_key":"\#(pair[0])","osm_value":"\#(pair[1])","name":"\#(name)","countrycode":"\#(country)","extent":\#(extent)}}"#
    }

    private func decode(_ features: String...) throws -> PhotonResponse {
        let data = Data("{\"features\":[\(features.joined(separator: ","))]}".utf8)
        return try JSONDecoder().decode(PhotonResponse.self, from: data)
    }

    @Test func allSupportedTagsCanWinFromFifthPlaceAndUseTheSameFilter() throws {
        let endpoint = try MapsPlacesPreferences.endpointURL("https://nas.example/proxy/photon")
        let request = PhotonPlaceClient.request(capture, endpoint: endpoint, language: .local, filter: .venues)
        let url = try #require(request.url)
        let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        let tags = query.filter { $0.name == "osm_tag" }.compactMap(\.value)
        #expect(tags.count == 58)
        #expect(Set(tags).count == 58)
        #expect(url.path == "/proxy/photon/reverse")
        #expect(query.contains(.init(name: "lang", value: "default")))
        #expect(query.contains(.init(name: "limit", value: "5")))
        #expect(query.contains(.init(name: "radius", value: "2")))
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        for tag in tags {
            let result = try decode(cafe, road, cafe, road, area(tag, "Destination")).selection(at: capture, language: .local)
            #expect(result.location?.title == "Destination", "\(tag)")
        }
        let beyondLimit = try decode(road, cafe, cafe, cafe, cafe, area("tourism:museum", "Sixth"))
        #expect(beyondLimit.selection(at: capture, language: .local).location?.title == "南京西路街道")
    }

    @Test func shanghaiCentreWithoutTheatreKeepsTheEnclosingMall() throws {
        let nearby = try decode(LandmarkProtocol.mall, area("shop:supermarket", "城市超市"), cafe,
                                area("tourism:hotel", "上海波特曼丽思卡尔顿酒店"), area("amenity:cafe", "星巴克"))
        let initial = nearby.selection(at: capture, language: .local)
        #expect(initial.location?.title == "上海商城")
        #expect(initial.filter == .venues)
        let unrelated = try decode(area("amenity:theatre", "Other", "[121.124,31.124,121.125,31.123]"))
        let result = nearby.selection(at: capture, language: .local, additional: unrelated)
        #expect(result.location == initial.location)
        #expect(result.location?.address == "上海商城 · 南京西路街道 · 上海 · 中国")
        #expect(result.filter == nil)
    }

    @Test func smallerVenuesWinAndEqualAreasPreferSpecificVenues() throws {
        let museum = area("tourism:museum", "Museum")
        let campus = area("amenity:university", "Campus", "[121.1,31.15,121.15,31.1]")
        let airport = area("aeroway:aerodrome", "Airport", "[121.05,31.2,121.2,31.05]")
        let terminal = area("aeroway:terminal", "Terminal")
        let centre = area("shop:mall", "Mall")
        let theatre = area("amenity:theatre", "Theatre")
        let cases = try [
            (decode(cafe, museum), "Museum"), (decode(road, campus), "Campus"),
            (decode(road, campus, museum), "Museum"), (decode(airport, terminal), "Terminal"),
            (decode(centre, theatre), "Theatre"), (decode(theatre, centre), "Theatre"),
        ]
        for (response, expected) in cases {
            let result = response.selection(at: capture, language: .english)
            #expect(result.location?.title == expected)
            #expect(result.filter == nil)
        }
        let primary = try decode(road, LandmarkProtocol.mall)
        let refined = try primary.selection(at: capture, language: .local, additional: decode(theatre))
        #expect(refined.location?.address == "Theatre · 南京西路街道 · 上海 · 中国")
        #expect(refined.location?.administrativePlace == TimelinePlace(city: "上海", country: "中国"))
        let larger = try primary.selection(at: capture, language: .local, additional: decode(campus))
        #expect(larger.location?.title == "上海商城")
    }

    @Test func venueSpanLimitIncludesTheExactDecimalBoundary() throws {
        let exact = try decode(road, area("building:museum", "Museum", "[121.119,31.124,121.129,31.123]"))
        let larger = try decode(road, area("building:museum", "Museum", "[121.119,31.124,121.129001,31.123]"))
        #expect(exact.selection(at: capture, language: .local).location?.title == "Museum")
        #expect(larger.selection(at: capture, language: .local).location?.title == "南京西路街道")
    }

    @Test func invalidEvidenceCannotDisplaceTheAddressOrReturnThroughFirstHit() throws {
        let invalid = ["[121,32,122]", "[121,32,121,31]", "[122,32,121,31]", "[121,31,122,32]",
                       "[121,91,122,31]", "[121,32,122,31]", "[121.124,31.124,121.125,31.123]", #"[121,32,"bad",31]"#]
        for extent in invalid {
            let first = area("tourism:museum", "Wrong", extent)
                .replacingOccurrences(of: "\"extent\"", with: "\"district\":\"District\",\"extent\"")
            let candidates = try decode(first, area("amenity:theatre", "Foreign", country: "DE"),
                                        area("shop:mall", "  "), area("amenity:cafe", "Business"))
            #expect(candidates.selection(at: capture, language: .english).location?.title == "District")
        }
        let missing = try decode(road.replacingOccurrences(of: "\"cn\"", with: "\"\""), area("building:church", "Church"))
        #expect(missing.selection(at: capture, language: .local).location?.title == "南京西路街道")
        let pointMall = try decode(cafe.replacingOccurrences(of: "amenity", with: "shop").replacingOccurrences(of: "cafe", with: "mall"))
        #expect(pointMall.selection(at: capture, language: .local).location == nil)
    }

    @Test func insufficientEvidenceCanRefineARoadButCannotPromoteANearbyPoint() throws {
        let first = try decode(road, cafe)
        #expect(first.selection(at: capture, language: .local).filter == .venues)
        let nearby = try decode(cafe)
        let unchanged = first.selection(at: capture, language: .local, additional: nearby)
        #expect(unchanged.location?.title == "南京西路街道")
        #expect(unchanged.filter == nil)
        let museum = try decode(area("tourism:museum", "Museum"))
        #expect(first.selection(at: capture, language: .local, additional: museum).location?.title == "Museum")
    }

    @Test(arguments: ["theatre", "empty", "failure", "public", "cancel"])
    func refinementUsesAtMostOneCustomRequest(scenario: String) async throws {
        let host = scenario == "public" ? "photon.komoot.io" : "photon-fixture.invalid"
        let endpoint = try MapsPlacesPreferences.endpointURL("https://\(host)/\(UUID().uuidString)/\(scenario)")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LandmarkProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            LandmarkProtocol.counts.withLock { $0[endpoint.path] = nil }
        }
        let client = PhotonPlaceClient(session: session)
        do {
            let result = try await client.lookup(capture, endpoint: endpoint, language: .local)
            #expect(scenario != "cancel")
            #expect(result?.title == (scenario == "theatre" ? "上海商城剧院" : "上海商城"))
        } catch is CancellationError {
            #expect(scenario == "cancel")
        }
        if scenario == "public" {
            await #expect(throws: PlaceLookupError.automaticPublicService) {
                try await client.lookup(capture, endpoint: endpoint, language: .local, automatic: true)
            }
        }
        #expect(LandmarkProtocol.counts.withLock { $0[endpoint.path] } == (scenario == "public" ? 1 : 2))
    }

    @Test func managedLookupKeepsTheOriginalAndRetryAfterOnFailure() async throws {
        let endpoint = try MapsPlacesPreferences.endpointURL("https://photon-fixture.invalid/\(UUID().uuidString)/failure")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LandmarkProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            LandmarkProtocol.counts.withLock { $0[endpoint.path] = nil }
        }
        let key = try PlaceCacheKey(endpoint: endpoint, coordinate: capture, language: .local)
        let scope = MediaAccountScope(session: SavedSessionRegistryTests.session("landmark-failure"))
        do {
            _ = try await PhotonPlaceClient(session: session).lookup(key, scope: scope, automatic: true)
            Issue.record("A failed context request must remain retryable")
        } catch let PlaceLookupError.contextFailed(place, _, delay) {
            #expect(place.title == "上海商城")
            #expect(delay == 120)
        }
    }
}

private final nonisolated class LandmarkProtocol: URLProtocol, @unchecked Sendable {
    static let counts = Mutex<[String: Int]>([:])
    static let mall = #"{"properties":{"name":"上海商城","osm_key":"shop","osm_value":"mall","countrycode":"CN","district":"南京西路街道","city":"上海","country":"中国","extent":[121.1225,31.1243,121.1245,31.1227]}}"#

    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let endpoint = url.deletingLastPathComponent()
        Self.counts.withLock { $0[endpoint.path, default: 0] += 1 }
        let filtered = url.query?.contains("osm_tag") == true
        if filtered, endpoint.lastPathComponent == "cancel" {
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        }
        let theatre = #"{"properties":{"name":"上海商城剧院","osm_key":"amenity","osm_value":"theatre","countrycode":"CN","extent":[121.123,31.124,121.124,31.123]}}"#
        let status = filtered && endpoint.lastPathComponent == "failure" ? 503 : 200
        let feature = filtered ? (endpoint.lastPathComponent == "empty" ? "" : theatre) : Self.mall
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Retry-After": "120"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{\"features\":[\(feature)]}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
