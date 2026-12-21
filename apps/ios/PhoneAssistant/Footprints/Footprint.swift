import Foundation
import CoreLocation

struct GeoPoint: Codable, Hashable, Sendable {
    let latitude: Double
    let longitude: Double

    init(_ latitude: Double, _ longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }
    init(_ coordinate: CLLocationCoordinate2D) { self.init(coordinate.latitude, coordinate.longitude) }
    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
    var valid: Bool { CLLocationCoordinate2DIsValid(coordinate) && latitude.isFinite && longitude.isFinite }
    var location: CLLocation { CLLocation(latitude: latitude, longitude: longitude) }
    func meters(to other: GeoPoint) -> Double { location.distance(from: other.location) }
    var label: String { String(format: "%.5f, %.5f", latitude, longitude) }
}

extension String {
    var trailTrimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    private static let trailLocale = Locale(identifier: "zh_CN")
    var trailSearchKey: String {
        folding(options: [.diacriticInsensitive, .widthInsensitive, .caseInsensitive], locale: Self.trailLocale)
            .components(separatedBy: .whitespacesAndNewlines).joined()
    }
    func legalTrailText(_ limit: Int, required: Bool = false) -> Bool {
        !contains("\0") && unicodeScalars.count <= limit && (!required || !trailTrimmed.isEmpty)
    }
}

struct TrailCity: Codable, Hashable, Identifiable, Sendable {
    var name: String
    var province: String
    var country: String
    private static let municipalities = ["北京", "天津", "上海", "重庆"]
    private static let equivalents = ["北京市":"北京", "上海市":"上海", "天津市":"天津", "重庆市":"重庆",
                                      "香港特别行政区":"香港", "澳门特别行政区":"澳门"]
    init(_ name: String = "", province: String = "", country: String = "CN") {
        let raw = name.trailTrimmed, region = province.trailTrimmed
        let nation = country.trailTrimmed.uppercased()
        let direct = Self.equivalents[region] ?? region
        let municipality = nation == "CN" && Self.municipalities.contains(direct)
        self.name = municipality ? direct : Self.equivalents[raw] ?? raw
        self.province = municipality || Self.municipalities.contains(self.name) ? "" : region
        self.country = nation
    }
    var title: String {
        if country == "CN", name.hasSuffix("市"), name.count > 2 { return String(name.dropLast()) }
        return name
    }
    var id: String {
        let p = country == "CN" && province.hasSuffix("省") ? String(province.dropLast()) : province
        return [country, p, title].map { $0.trailSearchKey.replacingOccurrences(of: "|", with: " ") }.joined(separator: "|")
    }
    var valid: Bool {
        name.legalTrailText(80, required: true) && province.legalTrailText(80) &&
            country.count == 2 && country.utf8.allSatisfy { (65...90).contains($0) } &&
            ![name, province].contains(where: { $0.contains("|") })
    }
    func matches(_ text: String) -> Bool {
        let q = text.trailSearchKey
        return q.isEmpty || name.trailSearchKey == q || title.trailSearchKey == q ||
            title.trailSearchKey + "市" == q || (province + title).trailSearchKey == q
    }
}

enum SpotKind: String, Codable, Identifiable, CaseIterable, Sendable {
    case food = "美食", coffee = "咖啡", fun = "游玩", sight = "景点", shop = "购物", other = "其他"
    var id: Self { self }
    var icon: String {
        switch self {
        case .food: "fork.knife"
        case .coffee: "cup.and.saucer.fill"
        case .fun: "ticket.fill"
        case .sight: "mountain.2.fill"
        case .shop: "bag.fill"
        case .other: "mappin"
        }
    }
}

struct SavedSpot: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var revision = 0
    var name: String
    var point: GeoPoint
    var city: TrailCity?
    var address = ""
    var kind = SpotKind.other
    var tags = [String]()
    var mapID: String?
    var savedAt = Date()
    var muted = false

    var valid: Bool {
        name.legalTrailText(120, required: true) && point.valid && address.legalTrailText(300) &&
            (city?.valid ?? true) && tags.count <= 12 && tags.allSatisfy { $0.legalTrailText(24, required: true) } &&
            (mapID?.legalTrailText(512, required: true) ?? true) && savedAt.timeIntervalSince1970.isFinite &&
            (0..<Int.max).contains(revision)
    }
    var matchesKey: String { ([name, address, city?.title ?? "", kind.rawValue] + tags).joined(separator: " ").trailSearchKey }
    func resembles(_ other: Self) -> Bool {
        if let a = mapID, let b = other.mapID { return a == b }
        return name.trailSearchKey == other.name.trailSearchKey && point.meters(to: other.point) < 30
    }
}

enum VisitOrigin: String, Codable, Sendable {
    case manual = "手动打卡", confirmed = "确认到访", automatic = "自动点亮", place = "到店记录"
}

struct TravelNote: Identifiable, Equatable, Codable, Sendable {
    var id = UUID()
    var revision = 0
    var spotID: UUID?
    var date = Date()
    var visited = true
    var text = ""
    var assets = [TripAsset]()
    // A standalone city visit has no spot. Store its pin independently of saved shops.
    var city: TrailCity?
    var point: GeoPoint?
    var origin: VisitOrigin = .place
    var valid: Bool {
        guard (0..<Int.max).contains(revision), date.timeIntervalSince1970.isFinite,
              date.timeIntervalSince1970 >= -2_208_988_800, date.timeIntervalSince1970 < 32_503_680_000,
              text.legalTrailText(5_000), assets.count <= 12, Set(assets.map(\.id)).count == assets.count,
              assets.allSatisfy(\.valid), visited || !text.trailTrimmed.isEmpty || !assets.isEmpty else { return false }
        if spotID != nil { return city == nil && point == nil && origin == .place }
        return city?.valid == true && point?.valid == true && visited && origin != .place
    }
}

struct SpotSummary: Identifiable, Equatable, Sendable {
    let spot: SavedSpot
    // Built by the store actor. Map gestures and search keystrokes reuse it.
    let searchKey: String
    var visits = 0
    var earliest: Date?
    var latest: Date?
    var mediaCount = 0
    var id: UUID { spot.id }
    var visited: Bool { visits > 0 }

    init(spot: SavedSpot, visits: Int = 0, earliest: Date? = nil, latest: Date? = nil, mediaCount: Int = 0) {
        self.spot = spot
        searchKey = spot.matchesKey
        self.visits = visits
        self.earliest = earliest
        self.latest = latest
        self.mediaCount = mediaCount
    }
}

struct CityStamp: Identifiable, Equatable, Sendable {
    let city: TrailCity
    let point: GeoPoint
    let first: Date
    let last: Date
    let count: Int
    var id: String { city.id }
}

struct TrailSnapshot: Sendable {
    let id = UUID()
    var spots = [SpotSummary]()
    var cities = [CityStamp]()
    var pending = [ArrivalEvidence]()
    var window: VisitWindow?
    var visited: Int { spots.lazy.filter(\.visited).count }
    var mediaCount: Int { spots.reduce(0) { $0 + $1.mediaCount } }
    func exactCity(_ id: String) -> CityStamp? { cities.first { $0.id == id } }
    func saved(_ id: UUID) -> SpotSummary? { spots.first { $0.id == id } }
}

enum TrailError: LocalizedError, Equatable {
    case invalid, expired, changed, duplicate, media, missing, unknownCity, unavailable, space, revoked
    var errorDescription: String? {
        switch self {
        case .invalid: "请检查地点、日期、文字长度和附件，再保存。"
        case .expired: "这次到访信息已失效，可手动补记。"
        case .changed: "记录已变更，请重新打开后再试。"
        case .duplicate: "已经收藏过这个地点，可在原收藏追加记录。"
        case .media: "无法读取所选文件。请确认照片或视频已下载且可以播放。"
        case .missing: "附件文件暂不可用，请解锁设备或重新选择原文件。"
        case .unknownCity: "暂时无法确认所在城市，请手动填写。"
        case .unavailable: "无法打开足迹，请解锁设备并检查可用空间。"
        case .space: "手机空间不足，未保存这次更改，请清理后再试。"
        case .revoked: "位置权限或自动打卡设置已改变，本次操作已停止。"
        }
    }
}
