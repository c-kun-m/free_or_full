import SwiftUI
import CoreLocation
import UIKit

struct FootprintPreferences: Equatable, Codable, Sendable {
    var mode = CityMode.confirm
    var monitorVisits = false
    var nearbyAdvice = false
    var researchAdvice = false
    var startHour = 9
    var endHour = 21
    var radius = 800
    var freeMinutes = 45
    var since: Date?
    var automaticFrom: Date?
    var activeAt: Date?
    var researchBinding: String?

    var validLimits: Bool {
        (0..<24).contains(startHour) && (1...24).contains(endHour) && startHour < endHour &&
            (200...2_000).contains(radius) && (15...120).contains(freeMinutes)
    }

    static func restored(from data: Data?) -> Self {
        guard let data else { return Self() }
        // A damaged preference must not enable collection or form an invalid
        // ClosedRange in the settings UI. Preserve independent valid choices.
        guard var saved = try? JSONDecoder().decode(Self.self, from: data), saved.validLimits else {
            return Self(mode: .manual)
        }
        if saved.mode == .manual || !saved.monitorVisits || saved.since == nil {
            saved.monitorVisits = false
            saved.since = nil
        }
        if saved.mode != .automatic { saved.automaticFrom = nil }
        else if saved.automaticFrom == nil { saved.mode = .confirm }
        if !saved.researchAdvice || saved.activeAt == nil || saved.researchBinding?.isEmpty != false {
            saved.researchAdvice = false
            saved.activeAt = nil
            saved.researchBinding = nil
        }
        return saved
    }

    func maySuggest(at now: Date, calendar: Calendar = BookPeriod.calendar) -> Bool {
        (0..<24).contains(startHour) && (1...24).contains(endHour) && startHour < endHour &&
            (startHour..<endHour).contains(calendar.component(.hour, from: now))
    }
}

enum LocationPurpose: Equatable {
    case center, nearby, newSpot, checkIn, quiet
}

struct LocationResponse: Identifiable {
    let id = UUID()
    let sample: LocationSample
    let purpose: LocationPurpose
}

@MainActor
final class TravelAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options:
                     [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Assign the delegate at launch even when the system wakes us only for a visit.
        FootprintHub.shared.restoreMonitoring()
        return true
    }
}

@MainActor
final class FootprintHub: NSObject, ObservableObject, @preconcurrency CLLocationManagerDelegate {
    static let shared = FootprintHub()
    private let manager = CLLocationManager()
    private let inbox = VisitBuffer.shared
    let store = FootprintStore.shared
    @Published private(set) var snapshot = TrailSnapshot()
    @Published private(set) var prefs: FootprintPreferences
    @Published private(set) var auth: CLAuthorizationStatus
    @Published private(set) var reduced = false
    @Published private(set) var locating = false
    @Published private(set) var fix: LocationSample?
    @Published var response: LocationResponse?
    @Published var issue: String?
    @Published var notice: String?
    @Published private(set) var active = false
    private var intent: LocationPurpose?
    private var promptedAlways = false
    private var timeout: Task<Void, Never>?
    private var drainTask: Task<Void, Never>?
    private var scheduledDrain = false
    private var cleanupTask: Task<Void, Never>?
    private var checkedInitialAccess = false
    private var lookup: Task<Void, Never>?
    private var reading = 0
    private var lastDiscovery: LocationSample?
    private var eligibilityVersion = 0
    private var enabledMonitoring = false
    private static let settingsKey = "pa.footprints.preferences.v1"
    private static let cleanupKey = "pa.footprints.clear.v1"
    private var pendingCleanup: ArrivalCleanup {
        get { ArrivalCleanup(rawValue: UserDefaults.standard.integer(forKey: Self.cleanupKey)) ?? .all }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: Self.cleanupKey) }
    }

    override init() {
        prefs = FootprintPreferences.restored(from: UserDefaults.standard.data(forKey: Self.settingsKey))
        auth = manager.authorizationStatus
        super.init()
        reduced = manager.accuracyAuthorization == .reducedAccuracy
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.delegate = self
    }

    var authorized: Bool { auth == .authorizedAlways || auth == .authorizedWhenInUse }
    var receivesVisits: Bool {
        prefs.mode != .manual && prefs.monitorVisits && manager.authorizationStatus == .authorizedAlways && !reduced
    }
    private var cleanupScope: ArrivalCleanup {
        .required(mode: prefs.mode, authorized: authorized && !reduced, monitoring: receivesVisits)
    }
    var permissionText: String {
        switch auth {
        case .notDetermined: "尚未请求位置权限"
        case .denied, .restricted: "目前无法定位，仍可搜索或手动选点"
        case .authorizedAlways: "始终允许"
        case .authorizedWhenInUse: "使用 App 期间"
        @unknown default: "位置权限未知"
        }
    }

    func preference<T: Equatable>(_ key: WritableKeyPath<FootprintPreferences,T>) -> Binding<T> {
        Binding(get: { self.prefs[keyPath: key] }, set: { value in
            var new = self.prefs
            new[keyPath: key] = value
            self.apply(new)
        })
    }

    private func persist(_ value: FootprintPreferences) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: Self.settingsKey)
            prefs = value
        }
    }

    func apply(_ changed: FootprintPreferences) {
        guard changed.validLimits else { return }
        var value = changed
        if value.mode == .manual { value.monitorVisits = false }
        let old = prefs
        if value.mode == .automatic && old.mode != .automatic { value.automaticFrom = Date() }
        if value.mode != .automatic { value.automaticFrom = nil }
        if value.monitorVisits && !old.monitorVisits { value.since = Date() }
        if !value.monitorVisits { value.since = nil }
        if value.researchAdvice && (!old.researchAdvice || value.researchBinding != old.researchBinding) {
            value.activeAt = Date()
        }
        if !value.researchAdvice { value.activeAt = nil; value.researchBinding = nil }
        persist(value)
        if old.mode != value.mode || old.monitorVisits != value.monitorVisits {
            eligibilityVersion += 1
            lookup?.cancel()
            drainTask?.cancel()
            clearPending(cleanupScope)
            if value.monitorVisits && !old.monitorVisits { askForVisits() }
            restoreMonitoring()
            drain()
        }
        if !value.nearbyAdvice && old.nearbyAdvice && intent == .quiet { cancelFix() }
    }

    func askForVisits() {
        guard prefs.monitorVisits else { return }
        switch manager.authorizationStatus {
        case .notDetermined:
            promptedAlways = true
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            promptedAlways = false
            manager.requestAlwaysAuthorization()
        case .denied, .restricted:
            issue = "请在系统设置中为小管家选择「始终」。不开启也可以手动打卡。"
        default: restoreMonitoring()
        }
    }

    func restoreMonitoring() {
        if receivesVisits {
            if !enabledMonitoring { manager.startMonitoringVisits(); enabledMonitoring = true }
        } else {
            if enabledMonitoring || manager.authorizationStatus == .authorizedAlways { manager.stopMonitoringVisits() }
            enabledMonitoring = false
        }
    }

    private func clearPending(_ scope: ArrivalCleanup) {
        guard scope != .none else { return }
        drainTask?.cancel()
        scheduledDrain = false
        pendingCleanup = pendingCleanup.including(scope)
        snapshot.pending.removeAll { scope.hides($0.source) }
        retryCleanup()
    }

    private func retryCleanup() {
        let scope = pendingCleanup
        guard scope != .none, cleanupTask == nil else { return }
        cleanupTask = Task {
            var succeeded = false
            defer {
                cleanupTask = nil
                if succeeded { drain() }
            }
            do {
                try await inbox.clear()
                guard UIApplication.shared.isProtectedDataAvailable else { return }
                try await store.clearArrivals(onlyVisits: scope == .visits)
                if scope == pendingCleanup { pendingCleanup = .none }
                await reload()
                succeeded = true
            } catch { if active { issue = "待核对的城市记录尚未清理，请解锁后重试。" } }
        }
    }

    func resume() {
        active = true
        authorizationChanged()
        drain()
        Task {
            do { try await store.expireEvidence() }
            catch { if active { issue = "到访临时记录清理未完成，下次打开时会重试。" } }
            await reload()
            if active && authorized && !reduced && prefs.nearbyAdvice && !locating && prefs.maySuggest(at: Date()) &&
                snapshot.spots.contains(where: { !$0.visited && !$0.spot.muted }) &&
                fix?.usable(at: Date()) != true {
                locate(.quiet)
            }
        }
    }

    func suspend() {
        active = false
        cancelFix()
        fix = nil
        response = nil
        lookup?.cancel()
        lastDiscovery = nil
        Task { await store.close() }
    }

    func reload() async {
        reading &+= 1
        let ticket = reading
        do {
            var view = try await store.snapshot()
            if ticket == reading {
                let blocked = cleanupScope.including(pendingCleanup)
                view.pending.removeAll { blocked.hides($0.source) }
                snapshot = view
            }
        } catch {
            if active && ticket == reading { issue = error.localizedDescription }
        }
    }

    func cancelFix() {
        timeout?.cancel()
        timeout = nil
        locating = false
        intent = nil
        manager.stopUpdatingLocation()
    }

    func locate(_ purpose: LocationPurpose) {
        guard active else { return }
        cancelFix()
        response = nil
        issue = nil
        intent = purpose
        locating = true
        if manager.authorizationStatus == .notDetermined {
            if purpose == .quiet { cancelFix(); return }
            manager.requestWhenInUseAuthorization()
        } else if authorized {
            request()
        } else {
            if purpose != .quiet { issue = permissionText }
            cancelFix()
        }
    }

    private func request() {
        guard intent != nil, timeout == nil else { return }
        manager.requestLocation()
        timeout = Task {
            try? await Task.sleep(for: .seconds(14))
            guard !Task.isCancelled else { return }
            if intent != .quiet { issue = "定位超时。可以在地图选点或搜索店名。" }
            cancelFix()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { authorizationChanged() }

    private func authorizationChanged() {
        let before = auth
        let wasReduced = reduced
        auth = manager.authorizationStatus
        reduced = manager.accuracyAuthorization == .reducedAccuracy
        let changed = before != auth || wasReduced != reduced
        if changed {
            eligibilityVersion += 1
            lookup?.cancel()
            drainTask?.cancel()
            lastDiscovery = nil
            if receivesVisits {
                var updated = prefs
                updated.since = Date()
                persist(updated)
            }
        }
        if changed || !checkedInitialAccess && active {
            checkedInitialAccess = true
            clearPending(cleanupScope)
        }
        if !authorized && auth != .notDetermined || reduced && !wasReduced && before != .notDetermined {
            if intent != nil && intent != .quiet {
                issue = reduced && authorized ? "现在使用大致位置，请在地图上核对。" : permissionText
            }
            cancelFix()
            fix = nil
            response = nil
            lookup?.cancel()
        }
        if authorized && intent != nil { request() }
        if promptedAlways && auth == .authorizedWhenInUse && prefs.monitorVisits { askForVisits() }
        restoreMonitoring()
        if changed && receivesVisits { drain() }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard active, authorized, let purpose = intent, let last = locations.last else { return }
        cancelFix()
        let sample = LocationSample(point: GeoPoint(last.coordinate), accuracy: last.horizontalAccuracy, date: last.timestamp)
        guard sample.usable(at: Date(), within: 120, radius: 50_000) else {
            if purpose != .quiet { issue = "没有获得新鲜的位置，请稍后再试或手动选点。" }
            return
        }
        if reduced {
            if purpose != .quiet { issue = "当前为大致位置，请手动选点或搜索店名。" }
            if purpose == .center { response = LocationResponse(sample: sample, purpose: .center) }
            return
        }
        fix = sample
        if purpose != .quiet { response = LocationResponse(sample: sample, purpose: purpose) }
        if purpose != .checkIn { discover(sample) }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if let intent, intent != .quiet { issue = "暂时无法定位，仍可使用地图选点和搜索。" }
        cancelFix()
    }

    private func discover(_ sample: LocationSample) {
        guard cleanupScope != .all, pendingCleanup != .all, sample.usable(at: Date(), radius: 500) else { return }
        if let old = lastDiscovery, old.point.meters(to: sample.point) < 2_000,
           sample.date.timeIntervalSince(old.date) < 900 { return }
        lookup?.cancel()
        let version = eligibilityVersion
        lookup = Task {
            guard let place = try? await MapPlaces.reverse(sample.point), let city = place.city, active,
                  !Task.isCancelled, version == eligibilityVersion, authorized else { return }
            lastDiscovery = sample
            let event = ArrivalEvidence(source: .foreground, point: sample.point, city: city, arrival: sample.date,
                                        accuracy: sample.accuracy)
            do {
                try await store.consider(event, mode: prefs.mode, backgroundAllowed: false)
                await reload()
            } catch { if active { issue = error.localizedDescription } }
        }
    }

    func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        guard receivesVisits, visit.arrivalDate != .distantPast,
              let since = prefs.since, visit.arrivalDate >= since else { return }
        let event = ArrivalEvidence(source: .visit, point: GeoPoint(visit.coordinate),
                                    arrival: visit.arrivalDate, departure: visit.departureDate == .distantFuture ? nil : visit.departureDate,
                                    accuracy: visit.horizontalAccuracy)
        guard event.valid else { return }
        let version = eligibilityVersion
        let task = UIApplication.shared.beginBackgroundTask(withName: "保存到访事件")
        Task {
            defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
            guard receivesVisits, version == eligibilityVersion else { return }
            do {
                try await inbox.enqueue(event)
                if receivesVisits && version == eligibilityVersion { drain() }
            } catch { issue = "本次系统到访未能保存，可以手动补记。" }
        }
    }

    func drain() {
        if pendingCleanup != .none { retryCleanup(); return }
        guard receivesVisits, UIApplication.shared.isProtectedDataAvailable else { return }
        if drainTask != nil { scheduledDrain = true; return }
        let version = eligibilityVersion
        drainTask = Task {
            defer {
                drainTask = nil
                if scheduledDrain { scheduledDrain = false; drain() }
            }
            do {
                let result = try await VisitReplay.process(inbox: inbox, store: store, preferences: prefs) {
                    version == self.eligibilityVersion && self.receivesVisits &&
                        UIApplication.shared.isProtectedDataAvailable
                } resolve: { try await MapPlaces.reverse($0)?.city }
                guard version == eligibilityVersion && receivesVisits && !Task.isCancelled else { return }
                if let city = result.lastLit { notice = "已自动点亮\(city.title)，可在城市记录中撤销。" }
                else if result.waitingForMaps && active { notice = "有到访记录暂时无法识别城市，稍后会再试。" }
                if result.hasWork { await reload() }
            } catch is CancellationError {
                return
            } catch { if active { issue = "处理到访时遇到问题，稍后会重试。" } }
        }
    }
}
