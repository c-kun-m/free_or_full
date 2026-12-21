import Foundation
import MapKit

struct FoundPlace: Identifiable, Equatable, Sendable {
    let id = UUID()
    let name: String
    let address: String
    let point: GeoPoint
    let city: TrailCity?
    let mapID: String?
    let kind: SpotKind
    // Local search may return an English display name even for a Chinese
    // query. Resolve only the selected pin with the same locale as visits.
    // Never persist a localized search result as a second city automatically.
    var cityForEditing: TrailCity? {
        guard let city, ["CN", "HK", "MO", "TW"].contains(city.country),
              city.name.unicodeScalars.contains(where: { (0x3400...0x9FFF).contains($0.value) }) else { return nil }
        return city
    }
    var spot: SavedSpot {
        SavedSpot(name: name, point: point, city: cityForEditing, address: address, kind: kind, mapID: mapID)
    }
}

@MainActor
enum MapPlaces {
    static func city(_ name: String?, province: String? = nil, country: String?) -> TrailCity? {
        guard let name, !name.trailTrimmed.isEmpty, let country else { return nil }
        // Newer MapKit returns a city name and country. Make both OS paths
        // use the same city key for an identical domestic search result.
        let direct = ["北京市", "上海市", "天津市", "重庆市", "北京", "上海", "天津", "重庆"]
        let area = country == "CN" && !direct.contains(province ?? "") ? "" : province ?? ""
        let city = TrailCity(name, province: area, country: country)
        return city.valid ? city : nil
    }
    static func details(_ item: MKMapItem) -> FoundPlace {
        let city: TrailCity?, address: String, point: GeoPoint
        if #available(iOS 26.0, *) {
            let representation = item.addressRepresentations
            city = self.city(representation?.cityName, country: representation?.region?.identifier)
            address = item.address?.fullAddress ?? ""
            point = GeoPoint(item.location.coordinate)
        } else {
            let p = item.placemark
            city = self.city(p.locality, province: p.administrativeArea, country: p.isoCountryCode)
            address = p.title ?? ""
            point = GeoPoint(p.coordinate)
        }
        let category: SpotKind
        switch item.pointOfInterestCategory {
        case .cafe: category = .coffee
        case .restaurant, .bakery, .foodMarket: category = .food
        case .amusementPark, .theater, .movieTheater, .nightlife, .stadium: category = .fun
        case .museum, .zoo, .park, .nationalPark, .aquarium, .beach: category = .sight
        case .store: category = .shop
        default: category = .other
        }
        return FoundPlace(name: item.name ?? "", address: address, point: point, city: city,
                          mapID: item.identifier?.rawValue, kind: category)
    }

    static func reverse(_ point: GeoPoint) async throws -> FoundPlace? {
        guard point.valid else { return nil }
        if #available(iOS 26.0, *) {
            guard let request = MKReverseGeocodingRequest(location: point.location) else { return nil }
            request.preferredLocale = Locale(identifier: "zh_CN")
            let result: FoundPlace? = try await withCheckedThrowingContinuation { continuation in
                request.getMapItems { items, error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: items?.first.map(details)) }
                }
            }
            try Task.checkCancellation()
            return result
        } else {
            let geocoder = CLGeocoder()
            let places = try await geocoder.reverseGeocodeLocation(point.location, preferredLocale: Locale(identifier: "zh_CN"))
            try Task.checkCancellation()
            guard let p = places.first else { return nil }
            let city = self.city(p.locality, province: p.administrativeArea, country: p.isoCountryCode)
            return FoundPlace(name: "", address: [p.locality,p.subLocality,p.thoroughfare,p.subThoroughfare]
                .compactMap { $0 }.joined(), point: point, city: city, mapID: nil, kind: .other)
        }
    }

    static func search(_ query: String, near center: GeoPoint?, nearbyOnly: Bool = false) async throws -> [FoundPlace] {
        let operation: MKLocalSearch
        if nearbyOnly, let center, query.trailTrimmed.isEmpty {
            operation = MKLocalSearch(request: MKLocalPointsOfInterestRequest(center: center.coordinate, radius: 300))
        } else {
            guard query.trailTrimmed.legalTrailText(120, required: true) else { throw TrailError.invalid }
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = query.trailTrimmed
            request.resultTypes = [.address, .pointOfInterest]
            if let center {
                let meters = nearbyOnly ? 800.0 : 40_000.0
                request.region = MKCoordinateRegion(center: center.coordinate, latitudinalMeters: meters, longitudinalMeters: meters)
            }
            operation = MKLocalSearch(request: request)
        }
        let response = try await operation.start()
        try Task.checkCancellation()
        let results = response.mapItems.map(details).filter { $0.point.valid && !$0.name.isEmpty }
        if nearbyOnly, let center {
            return results.filter { center.meters(to: $0.point) <= 800 }
                .sorted { center.meters(to: $0.point) < center.meters(to: $1.point) }
        }
        return results
    }

    static func open(_ spot: SavedSpot) -> Bool {
        let item: MKMapItem
        if #available(iOS 26.0, *) {
            item = MKMapItem(location: spot.point.location, address: nil)
        } else {
            item = MKMapItem(placemark: MKPlacemark(coordinate: spot.point.coordinate))
        }
        item.name = spot.name
        return item.openInMaps(launchOptions: [MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeWalking])
    }
}
