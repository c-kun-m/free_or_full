import Foundation

enum CityMode: String, CaseIterable, Identifiable, Sendable, Codable {
    case manual = "手动打卡", confirm = "发现后确认", automatic = "自动点亮"
    var id: Self { self }
}

struct LocationSample: Sendable, Equatable {
    let point: GeoPoint
    let accuracy: Double
    let date: Date
    func usable(at now: Date, within seconds: TimeInterval = 120, radius: Double = 200) -> Bool {
        point.valid && (0...radius).contains(accuracy) && (-5...seconds).contains(now.timeIntervalSince(date))
    }
}

struct ArrivalEvidence: Codable, Equatable, Identifiable, Sendable {
    enum Source: String, Codable { case foreground, visit }
    let source: Source
    let point: GeoPoint
    var city: TrailCity?
    var arrival: Date
    var departure: Date?
    let accuracy: Double
    var uncertain = false
    var id: String {
        // Both notifications for a visit share the arrival time, even if Core
        // Location refines its coordinates before the departure notification.
        let t = arrival.timeIntervalSince1970
        let safe = t.isFinite && abs(t) < 1e11 ? t : 0
        return source == .visit ? "v\(Int64(safe * 1000))" : "f\(Int64(safe / 3600))-\(city?.id ?? "")"
    }
    var duration: TimeInterval? { departure?.timeIntervalSince(arrival) }
    var observed: Date { departure ?? arrival }
    var valid: Bool {
        point.valid && accuracy.isFinite && accuracy >= 0 && arrival.timeIntervalSince1970 > 0 &&
            arrival.timeIntervalSince1970 < 1e11 && (city?.valid ?? true) &&
            (departure.map { $0 >= arrival && $0.timeIntervalSince1970 < 1e11 } ?? true)
    }
    var explanation: String {
        if uncertain { return "城市归属不确定，请核对地点，遇到同名城市可在「地区信息」补充省或州。" }
        if source == .foreground { return "根据刚才的定位发现，点亮前请核对城市。" }
        if let duration { return "系统记录到约 \(Int(duration / 60)) 分钟的停留，可能包含中途换乘。" }
        return "系统检测到到访，暂时还不知道停留了多久。"
    }
}

enum ArrivalDecision: Equatable, Sendable {
    case skip, resolve, ask, light
}

/// A pending cleanup is also a read barrier, including during a locked-device
/// restart. Only unconfirmed evidence is subject to this policy.
enum ArrivalCleanup: Int, Sendable {
    case none, visits, all

    static func required(mode: CityMode, authorized: Bool, monitoring: Bool) -> Self {
        if !authorized || mode == .manual { return .all }
        return monitoring ? .none : .visits
    }
    func including(_ next: Self) -> Self { rawValue >= next.rawValue ? self : next }
    func hides(_ source: ArrivalEvidence.Source) -> Bool {
        self == .all || self == .visits && source == .visit
    }
}

enum ArrivalPolicy {
    static let maximumAge: TimeInterval = 3 * 86_400
    static let minimumStop: TimeInterval = 5 * 60

    static func decide(_ evidence: ArrivalEvidence, now: Date, mode: CityMode, backgroundAllowed: Bool,
                       alreadyLit: Bool = false) -> ArrivalDecision {
        guard mode != .manual, !alreadyLit, evidence.valid,
              evidence.source != .visit || backgroundAllowed,
              evidence.accuracy <= 2_000, evidence.observed <= now.addingTimeInterval(5),
              now.timeIntervalSince(evidence.observed) <= maximumAge else { return .skip }
        if evidence.source == .foreground {
            guard evidence.accuracy <= 500, now.timeIntervalSince(evidence.arrival) <= 120 else { return .skip }
        }
        if let duration = evidence.duration, duration < minimumStop { return .skip }
        guard evidence.city != nil else { return .resolve }
        guard mode == .automatic, evidence.source == .visit, !evidence.uncertain,
              evidence.accuracy <= 200, let duration = evidence.duration,
              duration >= 20 * 60 else { return .ask }
        return .light
    }
}
