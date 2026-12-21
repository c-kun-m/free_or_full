import SwiftUI
import MapKit

struct FootprintMarker: Identifiable {
    enum Target {
        case city(TrailCity)
        case place(UUID)
        case cluster([FootprintMarker])
    }
    let id: String
    let point: GeoPoint
    let title: String
    let symbol: String
    let visited: Bool
    let kind: SpotKind?
    let count: Int
    let target: Target
    var firstVisit: Date?

    var caption: String {
        guard case .city = target else { return title }
        return count > 0 ? "\(title) · \(count)" : title
    }

    var accessibilityName: String {
        switch target {
        case .city:
            let when = firstVisit.map { "，首次到访" + $0.travelDate() } ?? "，尚未到访"
            return title + when + "，\(count) 个收藏"
        case .cluster: return title + "，轻点展开"
        case .place: return title + (visited ? "，去过" : "，想去")
        }
    }
}

enum MarkerLayout {
    static func visible(_ point: GeoPoint, region: MKCoordinateRegion) -> Bool {
        let lng = abs(point.longitude - region.center.longitude)
        return abs(point.latitude - region.center.latitude) <= abs(region.span.latitudeDelta) * 0.60 &&
            min(lng, 360 - lng) <= abs(region.span.longitudeDelta) * 0.60
    }

    static func markers(for spots: [SpotSummary], stamps: [CityStamp], region: MKCoordinateRegion?,
                        useCities: Bool) -> [FootprintMarker] {
        var pins = [FootprintMarker]()
        let grouped = useCities && (region?.span.latitudeDelta ?? 0) > 1.3
        if grouped {
            var ids = [TrailCity: String]()
            var counts = [String: Int]()
            for row in spots {
                guard let city = row.spot.city else { continue }
                if ids[city] == nil { ids[city] = city.id }
                if let id = ids[city] { counts[id, default: 0] += 1 }
            }
            var rendered = Set<String>()
            for mark in stamps {
                rendered.insert(mark.id)
                pins.append(FootprintMarker(id: "city-" + mark.id, point: mark.point, title: mark.city.title,
                    symbol: "flag.fill", visited: true, kind: nil, count: counts[mark.id] ?? 0, target: .city(mark.city),
                    firstVisit: mark.first))
            }
            for row in spots {
                guard let city = row.spot.city, let id = ids[city], rendered.insert(id).inserted else { continue }
                pins.append(FootprintMarker(id: "wish-" + id, point: row.spot.point, title: city.title,
                    symbol: "bookmark", visited: false, kind: nil, count: counts[id] ?? 0, target: .city(city)))
            }
        } else {
            let included = Set(spots.map { $0.spot.point })
            for mark in stamps where !included.contains(mark.point) {
                pins.append(FootprintMarker(id: "stamp-" + mark.id, point: mark.point, title: mark.city.title,
                    symbol: "flag.fill", visited: true, kind: nil, count: 0, target: .city(mark.city), firstVisit: mark.first))
            }
        }
        for row in spots where !grouped || row.spot.city == nil {
            pins.append(FootprintMarker(id: row.id.uuidString, point: row.spot.point,
                title: row.spot.name, symbol: row.spot.kind.icon, visited: row.visited,
                kind: row.spot.kind, count: 1, target: .place(row.id)))
        }
        guard let region else { return Array(pins.prefix(90)) }
        let visible = pins.filter { Self.visible($0.point, region: region) }
        if visible.count < 2 { return visible }
        let xStep = max(abs(region.span.longitudeDelta) / 8, 0.00001)
        let yStep = max(abs(region.span.latitudeDelta) / 10, 0.00001)
        let cells = Dictionary(grouping: visible) { pin in
            var delta = pin.point.longitude - region.center.longitude
            if delta > 180 { delta -= 360 }
            if delta < -180 { delta += 360 }
            let x = Int(floor(delta / xStep))
            let y = min(5, max(-6, Int(floor((pin.point.latitude - region.center.latitude) / yStep))))
            return "\(x)/\(y)"
        }
        return cells.keys.sorted().compactMap { key in
            guard let group = cells[key], let first = group.first else { return nil }
            if group.count < 2 { return first }
            return FootprintMarker(id: "cluster-" + key, point: first.point, title: "\(group.count) 个标记",
                symbol: "square.stack.3d.up.fill", visited: false, kind: nil, count: group.count, target: .cluster(group))
        }
    }

    static func overview(_ pins: [GeoPoint]) -> MKCoordinateRegion {
        guard let first = pins.first else {
            return MKCoordinateRegion(center: .init(latitude: 34, longitude: 108),
                                      span: .init(latitudeDelta: 48, longitudeDelta: 65))
        }
        let lat = pins.map(\.latitude)
        let lon = pins.map(\.longitude)
        let low = lat.min() ?? first.latitude, high = lat.max() ?? first.latitude
        let left = lon.min() ?? first.longitude, right = lon.max() ?? first.longitude
        let wrap = right - left > 180 && !lon.contains(where: { abs($0) < 90 })
        let shifted = wrap ? lon.map { $0 < 0 ? $0 + 360 : $0 } : lon
        let x = shifted.min() ?? left, y = shifted.max() ?? right
        let mid = (x + y) * 0.5
        return MKCoordinateRegion(center: .init(latitude: (low + high) / 2, longitude: mid > 180 ? mid - 360 : mid),
              span: .init(latitudeDelta: min(175, max(0.018, (high - low) * 1.65, (y - x) * 1.2)),
                          longitudeDelta: min(360, max(0.016, (y - x) * 1.6))))
    }
}

struct FootprintPin: View {
    let marker: FootprintMarker
    let action: () -> Void
    private var color: Color { marker.kind?.accent ?? (marker.visited ? .teal : .indigo) }
    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                ZStack(alignment: .bottomTrailing) {
                    if marker.kind == nil {
                        HStack(spacing: 5) {
                            Image(systemName: marker.symbol)
                            Text(marker.caption).lineLimit(1)
                        }.font(.caption.bold()).foregroundStyle(.white).padding(.horizontal, 10).padding(.vertical, 7)
                            .background(color, in: Capsule()).overlay(Capsule().stroke(.white, lineWidth: 2))
                    } else {
                        Image(systemName: marker.symbol).font(.system(size: 15, weight: .semibold))
                            .frame(width: 36, height: 36)
                            .foregroundStyle(marker.visited ? Color.white : color)
                            .background(marker.visited ? color : Color(uiColor:.systemBackground), in: Circle())
                            .overlay(Circle().stroke(marker.visited ? .white : color, lineWidth: 2))
                        if marker.visited {
                            Image(systemName: "checkmark.circle.fill").font(.system(size: 14))
                                .symbolRenderingMode(.palette).foregroundStyle(.white, Color.teal)
                                .background(.white, in: Circle()).offset(x: 2, y: 1)
                        }
                    }
                }
                Image(systemName: "triangle.fill").font(.system(size: 8))
                    .rotationEffect(.degrees(180)).foregroundStyle(color).offset(y: -3)
            }.shadow(color: .black.opacity(0.20), radius: 2, y: 2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(marker.accessibilityName)
        .accessibilityIdentifier("footprintPin")
    }
}

struct MapHold: UIGestureRecognizerRepresentable {
    let action: (CGPoint) -> Void
    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let gesture = UILongPressGestureRecognizer()
        gesture.minimumPressDuration = 0.55
        gesture.allowableMovement = 12
        gesture.cancelsTouchesInView = false
        return gesture
    }
    func handleUIGestureRecognizerAction(_ gesture: UILongPressGestureRecognizer, context: Context) {
        guard gesture.state == .began else { return }
        action(context.converter.location(in: .local))
    }
}
