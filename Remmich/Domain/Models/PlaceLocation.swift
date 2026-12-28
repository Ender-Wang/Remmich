import Foundation

nonisolated struct AssetMapStyles: Codable, Hashable, Sendable {
    let light: URL
    let dark: URL
    let enabled: Bool
}

nonisolated enum PlaceLanguage: String, Codable, CaseIterable, Hashable, Sendable {
    case english = "English"
    case local = "Local"

    var photonValue: String {
        self == .english ? "en" : "default"
    }
}

nonisolated struct PlaceCoordinate: Codable, Hashable, Sendable {
    let latitude: Double
    let longitude: Double

    init?(latitude: Double?, longitude: Double?) {
        guard let latitude, let longitude, latitude.isFinite, longitude.isFinite,
              (-90 ... 90).contains(latitude), (-180 ... 180).contains(longitude) else { return nil }
        self.latitude = latitude
        self.longitude = longitude
    }
}

nonisolated struct PlaceLocation: Codable, Hashable, Sendable {
    let title: String
    let address: String
    let countryCode: String
    let language: PlaceLanguage
    var administrativePlace: TimelinePlace? = nil

    func directoryAdministrativePlace(for place: TimelinePlace, english: Self?) -> TimelinePlace? {
        guard language == .local else { return administrativePlace }
        let paired = english.flatMap { legacyLocalAdministrativePlace(for: place, english: $0) }
        let country = administrativePlace?.country ?? paired?.country
        guard place.city != nil else { return TimelinePlace(city: nil, country: country ?? address) }

        let parts = address.components(separatedBy: " · ")
        let matchedCity: String?
        if countryCode == "CN", let city = place.city {
            let key = Self.chineseLocalityKey(city)
            matchedCity = parts.first { !key.isEmpty && Self.chineseLocalityKey($0) == key }
        } else {
            matchedCity = nil
        }
        // The old cache may only have a formatted Photon address. Keep that
        // source language when the administrative component cannot be matched.
        let fallback = parts.filter { $0 != country }.joined(separator: " · ")
        return TimelinePlace(city: paired?.city ?? matchedCity ?? administrativePlace?.city ?? fallback, country: country)
    }

    func legacyLocalAdministrativePlace(for place: TimelinePlace, english: Self) -> TimelinePlace? {
        guard language == .local, english.language == .english, !countryCode.isEmpty, english.countryCode == countryCode else { return nil }
        let englishParts = english.address.components(separatedBy: " · ")
        let localParts = address.components(separatedBy: " · ")
        // The legacy formatter appended country last. Match that boundary before
        // using the matching position of a known city in the paired Photon result.
        let knownCountry = place.country ?? Locale(identifier: "en_US").localizedString(forRegionCode: countryCode)
        guard let knownCountry, englishParts.last?.caseInsensitiveCompare(knownCountry) == .orderedSame else { return nil }
        let chineseKey = countryCode == "CN" ? place.city.map(Self.chineseLocalityKey) : nil
        let city: String? = if let knownCity = place.city, englishParts.count == localParts.count,
                               let index = englishParts.dropLast().firstIndex(where: {
                                   if let chineseKey, !chineseKey.isEmpty {
                                       return Self.chineseLocalityKey($0) == chineseKey
                                   }
                                   return $0.caseInsensitiveCompare(knownCity) == .orderedSame
                               })
        {
            localParts[index]
        } else {
            nil
        }
        return TimelinePlace(city: city, country: localParts.last)
    }

    private static func chineseLocalityKey(_ name: String) -> String {
        let lower = name.lowercased()
        let suffix = ["街道办事处", "街道", "新区", "镇", "乡", "区", "市", " subdistrict", " township", " district", " town", " city"]
            .first { lower.hasSuffix($0) && lower.count > $0.count }
        let base = suffix.map { String(lower.dropLast($0.count)) } ?? lower
        return (base.applyingTransform(.toLatin, reverse: false) ?? base)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .filter(\.isLetter)
    }
}

nonisolated struct MapsPlacesPreferences: Codable, Equatable, Sendable {
    static let defaultEndpoint = "https://photon.komoot.io"
    var endpoint = defaultEndpoint
    var localCountries: Set<String> = []

    func language(countryCode: String) -> PlaceLanguage {
        localCountries.contains(countryCode.uppercased()) ? .local : .english
    }

    static func endpointURL(_ text: String) throws -> URL {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: value),
              ["https", "http"].contains(components.scheme?.lowercased() ?? ""),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { throw PlaceLookupError.invalidEndpoint }
        while components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        guard let url = components.url else { throw PlaceLookupError.invalidEndpoint }
        return url
    }
}

nonisolated enum PlaceLookupError: LocalizedError, Equatable {
    case invalidEndpoint
    case invalidResponse
    case automaticPublicService
    case httpStatus(Int, retryAfter: TimeInterval?)
    case contextFailed(PlaceLocation, message: String, retryAfter: TimeInterval?)

    var retryDelay: TimeInterval? {
        if case let .httpStatus(_, delay) = self {
            return delay
        }
        if case let .contextFailed(_, _, delay) = self {
            return delay
        }
        return nil
    }

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint: "Enter an HTTP or HTTPS instance URL without credentials, a query, or a fragment."
        case .invalidResponse: "The instance did not return a valid Photon response."
        case .automaticPublicService: "The public Photon service allows viewer lookups only; automatic place caching was skipped."
        case let .httpStatus(status, _): "Photon returned HTTP \(status)."
        case let .contextFailed(_, message, _): "The address is available, but landmark context failed: \(message)"
        }
    }
}

nonisolated protocol PlaceCacheActivityReading: Sendable {
    func cacheActivity(scope: MediaAccountScope, key: PlaceCacheKey?) async -> PlaceCacheTransferActivity
}

nonisolated protocol PlaceLookingUp: Sendable {
    func lookup(_ coordinate: PlaceCoordinate, endpoint: URL, language: PlaceLanguage) async throws -> PlaceLocation?
    func lookup(_ coordinate: PlaceCoordinate, endpoint: URL, language: PlaceLanguage, automatic: Bool) async throws -> PlaceLocation?
    func lookup(_ key: PlaceCacheKey, scope: MediaAccountScope, automatic: Bool) async throws -> PlaceLocation?
    func configureCache(scope: MediaAccountScope, preferences: MapsPlacesPreferences, reset: Bool) async throws
    func prefetchCache(_ keys: [PlaceCacheKey], scope: MediaAccountScope) async throws
    func finishCacheLookup(_ key: PlaceCacheKey, scope: MediaAccountScope) async
}

extension PlaceLookingUp {
    nonisolated func lookup(_ key: PlaceCacheKey, scope _: MediaAccountScope, automatic: Bool) async throws -> PlaceLocation? {
        try await lookup(key.coordinate, endpoint: key.endpoint, language: key.language, automatic: automatic)
    }

    nonisolated func configureCache(scope _: MediaAccountScope, preferences _: MapsPlacesPreferences, reset _: Bool) async throws {}
    nonisolated func prefetchCache(_: [PlaceCacheKey], scope _: MediaAccountScope) async throws {}
    nonisolated func finishCacheLookup(_: PlaceCacheKey, scope _: MediaAccountScope) async {}

    nonisolated func lookup(_ coordinate: PlaceCoordinate, endpoint: URL, language: PlaceLanguage, automatic _: Bool) async throws -> PlaceLocation? {
        try await lookup(coordinate, endpoint: endpoint, language: language)
    }
}

/// Decode all address components from one language-specific response.
nonisolated struct PhotonResponse: Decodable, Sendable {
    struct Feature: Decodable, Sendable {
        struct Geometry: Decodable, Sendable {
            let type: String
            let coordinates: [Double]?

            private enum CodingKeys: String, CodingKey { case type, coordinates }

            init(from decoder: any Decoder) throws {
                let values = try? decoder.container(keyedBy: CodingKeys.self)
                type = (try? values?.decode(String.self, forKey: .type)) ?? ""
                coordinates = type == "Point" ? try? values?.decode([Double].self, forKey: .coordinates) : nil
            }
        }

        struct Properties: Decodable, Sendable {
            let name: String?
            let osm_key: String?
            let osm_value: String?
            var tag: String { "\(osm_key ?? ""):\(osm_value ?? "")" }
            var isComplex: Bool { PhotonResponse.complexes.contains(tag) }
            var isPark: Bool { PhotonResponse.parks.contains(tag) }
            var isVenue: Bool { PhotonResponse.venues.contains(tag) }
            var maximumSpan: Double {
                switch tag {
                case "boundary:national_park": 0.5
                case "aeroway:aerodrome": 0.2
                case "amenity:university", "amenity:college", "tourism:zoo", "tourism:theme_park",
                     "leisure:resort", "tourism:resort", "leisure:water_park", "natural:beach",
                     "historic:archaeological_site": 0.1
                default: isPark ? 0.1 : 0.01
                }
            }

            /// A malformed area is not proof that this is a point landmark.
            private struct Extent: Decodable, Sendable {
                let values: [Double]
                init(from decoder: Decoder) throws {
                    values = (try? [Double](from: decoder)) ?? []
                }
            }

            private let extent: Extent?
            var boundsValues: [Double]? { extent?.values }

            var code: String {
                countrycode?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
            }

            var hasName: Bool {
                name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            }

            let district: String?
            let locality: String?
            let city: String?
            let county: String?
            let state: String?
            let country: String?
            let countrycode: String?
        }

        let properties: Properties
        let geometry: Geometry?
    }

    let features: [Feature]
    private static let landmarkKeys: Set<String> = ["tourism", "leisure", "historic", "amenity", "man_made", "natural"]
    enum Filter { case parks, venues }

    // Use the same tags for Photon filters and local ranking. Botanical gardens and
    // opera houses often arrive under the primary garden and theatre tags.
    static let parks = ["leisure:park", "leisure:garden", "leisure:nature_reserve", "boundary:national_park"]
    private static let complexes = [
        "shop:mall", "amenity:conference_centre", "amenity:exhibition_centre", "leisure:sports_centre",
        "aeroway:aerodrome", "leisure:resort", "tourism:resort", "tourism:theme_park", "leisure:water_park",
    ]
    static let venues = [
        "aeroway:terminal", "railway:station", "public_transport:station", "building:train_station", "amenity:ferry_terminal",
        "amenity:place_of_worship", "building:temple", "building:church", "building:cathedral",
        "building:chapel", "building:mosque", "building:shrine", "building:synagogue",
        "amenity:cinema", "amenity:library", "amenity:theatre", "amenity:opera_house", "amenity:arts_centre",
        "amenity:concert_hall", "amenity:events_venue", "building:theatre", "building:opera_house",
        "building:museum", "tourism:museum", "tourism:gallery", "tourism:zoo", "tourism:aquarium",
        "tourism:attraction", "tourism:viewpoint", "natural:beach", "leisure:amusement_arcade",
        "leisure:stadium", "building:stadium", "amenity:university", "building:university", "amenity:college",
        "amenity:research_institute", "amenity:research_institution", "office:research",
        "historic:castle", "historic:monument", "historic:memorial", "historic:archaeological_site",
        "historic:ruins", "historic:building",
    ] + parks + complexes

    private typealias Bounds = (west: Double, north: Double, east: Double, south: Double, area: Double)

    private func enclosingBounds(_ p: Feature.Properties, _ capture: PlaceCoordinate) -> Bounds? {
        // Subtracting two decimal endpoints can round an exact limit upward.
        // Bound the tolerance by one representable step at the largest longitude.
        let limit = p.maximumSpan + Double(180).ulp
        guard let box = bounds(p.boundsValues), contains(capture, in: box),
              max(box.east - box.west, box.north - box.south) <= limit else { return nil }
        return box
    }

    /// Rank the two batches together, keeping Photon order for otherwise equal matches.
    /// Only the primary result can contribute a point name or supply the country.
    func selection(at coordinate: PlaceCoordinate, language: PlaceLanguage,
                   additional: PhotonResponse? = nil) -> (location: PlaceLocation?, filter: Filter?)
    {
        guard let first = features.first else { return (nil, nil) }
        let primary = first.properties
        let country = primary.code
        let candidates = features.prefix(5) + (additional?.features.prefix(5) ?? [])
        var best: (index: Int, value: Feature.Properties, area: Double)?
        for (index, feature) in candidates.enumerated() {
            let value = feature.properties
            guard !country.isEmpty, value.code == country, value.isVenue, value.hasName,
                  let box = enclosingBounds(value, coordinate) else { continue }
            if let best {
                let winsTie = box.area == best.area && best.value.isComplex && !value.isComplex
                guard box.area < best.area || winsTie else { continue }
            }
            best = (index, value, box.area)
        }

        // Never restore a rejected footprint through the first-hit address fallback.
        let canUsePoint = primary.boundsValues == nil && !primary.isComplex
            && (first.geometry == nil || point(first) != nil)
        let usePrimaryArea = !primary.isVenue && enclosingBounds(primary, coordinate) != nil
        let result = location(language: language, value: best?.value ?? primary,
                              includeName: best != nil || canUsePoint || usePrimaryArea)
        guard !country.isEmpty else { return (result, nil) }
        if needsParkContext, best == nil || best?.value.isPark == true || best?.index == 0 {
            if let parent = enclosingPark(in: self, coordinate: coordinate, language: language) {
                return (parent, nil)
            }
            if let additional, let parent = enclosingPark(in: additional, coordinate: coordinate, language: language, limit: 10) {
                return (parent, nil)
            }
            return (result, additional == nil ? .parks : nil)
        }
        if let best {
            return (result, additional == nil && best.value.isComplex ? .venues : nil)
        }
        let knownPoint = canUsePoint && primary.isVenue && primary.hasName
        let hasGeometry = point(first) != nil || bounds(primary.boundsValues) != nil
        return (result, additional == nil && !knownPoint && hasGeometry ? .venues : nil)
    }

    var needsParkContext: Bool {
        guard let feature = features.first, !feature.properties.code.isEmpty, feature.properties.hasName else { return false }
        let value = feature.properties
        if bounds(value.boundsValues) != nil {
            return value.isPark
                || (value.osm_key == "amenity" && value.osm_value == "shelter")
                || (value.osm_key == "tourism" && ["artwork", "attraction", "viewpoint"].contains(value.osm_value ?? ""))
                || (value.osm_key == "historic" && ["memorial", "monument"].contains(value.osm_value ?? ""))
        }
        // A point POI may be a statue or scenic stop within a larger park.
        // Malformed area extents must not be treated as point-only evidence.
        let scenic = ["historic", "natural", "man_made"].contains(value.osm_key ?? "")
            || ["tourism:artwork", "tourism:attraction", "tourism:viewpoint", "amenity:shelter"].contains(value.tag)
        return value.boundsValues == nil && scenic && point(feature) != nil
    }

    /// Photon extents are bounding boxes, not exact boundaries. Require a nested
    /// park extent or landmark point as well as GPS, rather than any nearby park.
    func enclosingPark(in candidates: PhotonResponse, coordinate: PlaceCoordinate, language: PlaceLanguage, limit: Int = 5) -> PlaceLocation? {
        guard needsParkContext, let original = features.first?.properties,
              !original.code.isEmpty else { return nil }
        let inner = bounds(original.boundsValues)
        let originalPoint = features.first.flatMap(point)
        let parents = candidates.features.prefix(limit).filter { feature in
            let value = feature.properties
            guard value.isPark,
                  value.code == original.code,
                  let outer = enclosingBounds(value, coordinate),
                  value.hasName else { return false }
            if let inner {
                return outer.west <= inner.west && outer.east >= inner.east
                    && outer.south <= inner.south && outer.north >= inner.north
                    && outer.area > inner.area
            }
            return originalPoint.map { contains($0, in: outer) } ?? false
        }
        // Prefer the closest enclosing level, rather than an unrelated large area.
        guard let parent = parents.min(by: { bounds($0.properties.boundsValues)!.area < bounds($1.properties.boundsValues)!.area }) else { return nil }
        return location(language: language, value: parent.properties, detailName: original.name)
    }

    private func point(_ feature: Feature) -> PlaceCoordinate? {
        guard feature.geometry?.type == "Point", let coordinates = feature.geometry?.coordinates,
              coordinates.count == 2 else { return nil }
        return PlaceCoordinate(latitude: coordinates[1], longitude: coordinates[0])
    }

    private func contains(_ coordinate: PlaceCoordinate, in bounds: Bounds) -> Bool {
        bounds.west <= coordinate.longitude && coordinate.longitude <= bounds.east
            && bounds.south <= coordinate.latitude && coordinate.latitude <= bounds.north
    }

    private func bounds(_ extent: [Double]?) -> Bounds? {
        guard let extent, extent.count == 4, extent.allSatisfy(\.isFinite),
              extent[0] < extent[2], extent[3] < extent[1],
              extent[0] >= -180, extent[2] <= 180, extent[3] >= -90, extent[1] <= 90 else { return nil }
        return (extent[0], extent[1], extent[2], extent[3], (extent[2] - extent[0]) * (extent[1] - extent[3]))
    }

    func location(language: PlaceLanguage, value candidate: Feature.Properties? = nil,
                  detailName: String? = nil, includeName: Bool = true) -> PlaceLocation?
    {
        guard let primary = features.first?.properties else { return nil }
        let value = candidate ?? primary
        let named = Self.landmarkKeys.contains(value.osm_key ?? "") || value.isVenue
        let name = includeName && named ? value.name : nil
        let city = value.city ?? primary.city
        let country = value.country ?? primary.country
        let names = [detailName, name]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let parts = [detailName, name, value.locality ?? primary.locality, value.district ?? primary.district,
                     city, value.county ?? primary.county, value.state ?? primary.state, country]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var unique: [String] = []
        for part in parts where !unique.contains(part) {
            unique.append(part)
        }
        guard let fallbackTitle = unique.first else { return nil }
        let title = unique.prefix(Set(names).count).joined(separator: " · ")
        return .init(title: title.isEmpty ? fallbackTitle : title, address: unique.joined(separator: " · "),
                     countryCode: value.code, language: language,
                     administrativePlace: TimelinePlace(city: city, country: country))
    }
}
