import Foundation

enum TripStatus: String, Hashable, CaseIterable, Identifiable {
    case all = "全部", wish = "想去", visited = "去过"
    var id: Self { self }
}

struct TrailFilter: Equatable, Hashable {
    var city = ""
    var cityID: String?
    var kind: SpotKind?
    var status = TripStatus.all
    var term = ""
    var nearby = false

    func includes(_ candidate: TrailCity) -> Bool {
        if let cityID { return candidate.id == cityID }
        return city.isEmpty || candidate.matches(city)
    }

    func apply(_ rows: [SpotSummary], fix: LocationSample?, now: Date, notes: Set<UUID> = []) -> [SpotSummary] {
        guard narrowed else { return rows }
        if nearby && fix?.usable(at: now) != true { return [] }
        let needle = term.trailSearchKey
        var cities = [TrailCity: Bool]()
        let chosen = rows.filter { row in
            if let kind, kind != row.spot.kind { return false }
            if status == .wish && row.visited || status == .visited && !row.visited { return false }
            if !city.isEmpty || cityID != nil {
                guard let name = row.spot.city else { return false }
                if cities[name] == nil { cities[name] = includes(name) }
                if cities[name] != true { return false }
            }
            return needle.isEmpty || row.searchKey.contains(needle) || notes.contains(row.id)
        }
        guard nearby, let here = fix?.point.location else { return chosen }
        var measured: [(meters: Double, row: SpotSummary)] = chosen.compactMap {
            let distance = here.distance(from: $0.spot.point.location)
            return distance <= 2_000 ? (distance, $0) : nil
        }
        measured.sort { left, right in
            if left.meters == right.meters {
                if left.row.spot.savedAt == right.row.spot.savedAt { return left.row.id.uuidString < right.row.id.uuidString }
                return left.row.spot.savedAt > right.row.spot.savedAt
            }
            return left.meters < right.meters
        }
        return measured.map { $0.row }
    }

    var narrowed: Bool { self != TrailFilter() }
}

enum FootprintRequest: Hashable {
    case map(TrailFilter = TrailFilter())
    case newHere(String)
    case checkIn
    case review(VisitWindow)
    case spot(UUID)
    case city(String)
    case savedCities
    case search(String)
    case arrival(String)
}

enum TrailIntent: Equatable {
    case show(FootprintRequest)
    case history(VisitHistoryQuery)
    case review(VisitRecapQuery)
    case clarify(String)

    static func parse(_ raw: String) -> Self? {
        let punctuation = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "。！？!?，,、:："))
        var text = raw.trimmingCharacters(in: punctuation)
        for prefix in ["你好小管家", "嘿小管家", "小管家"] where text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: punctuation)
            break
        }
        for prefix in ["麻烦你", "麻烦", "请你", "请"] where text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: punctuation)
            break
        }
        let q = text.trailSearchKey
        guard !q.isEmpty else { return nil }
        let localSearch = ["在我的收藏里搜索", "在我的收藏里搜", "在收藏里搜索", "在收藏里搜", "收藏里搜索",
                           "收藏里搜", "搜一下我的收藏", "搜索我的收藏", "查收藏笔记", "搜收藏笔记", "搜收藏"]
        let hints = CharacterSet(charactersIn: "「」“”\"『』").union(punctuation)
        if let prefix = localSearch.first(where: text.hasPrefix) {
            let term = String(text.dropFirst(prefix.count)).trimmingCharacters(in: hints)
            guard term.legalTrailText(120, required: true), !["转发", "联网", "发给", "清空", "删除", "上传", "分享"].contains(where: term.contains)
            else { return .clarify("可以说「在收藏里搜窗边」。只在本机查店名、地址、标签和笔记。") }
            return .show(.map(TrailFilter(term: term)))
        }
        if localSearch.contains(where: q.contains) || q.contains("收藏笔记") || q.contains("足迹笔记") {
            return .clarify("可以说「在收藏里搜窗边」，也可以在足迹清单搜索。没有把内容发给电脑。")
        }
        let mapSignals = ["足迹地图","我的足迹","附近的收藏","收藏的店","收藏过的店","城市打卡","收藏当前","收藏这里",
                          "收藏一下这里","收藏这个位置","收藏我现在","打卡当前","打卡这座","点亮城市","去过的城市",
                          "打卡城市","收藏地点","店铺收藏","收藏夹里的","当前坐标","我的位置","当前位置","现在的位置",
                          "所在位置","这个位置","我的坐标","当前经纬度","我的经纬度","的足迹","我在哪","我现在在哪","我的定位",
                          "我现在的地址","当前地址","此处的地址","我的实时位置","现在的定位","我的gps","自己的位置","我的收藏地点",
                          "我的到访","我的行踪","我的打卡地点","我的轨迹","我的常去地点","我的地理位置","我所在的城市",
                          "我上次去","我上一次去","我最后一次去","我上次到访","我去过几次","我去过多少次",
                          "我在什么地方","我现在在什么地方","我现在的位置","收藏这家","收藏这儿","收藏这个地方"]
        let visitFilter = ["想去的店","我想去的地方","没去过的","去过的店","想吃的店"].contains(where: q.contains)
        let cityInstruction = q.contains("打卡") && ["去了","到达","我在","来到","地理位置","所在城市"].contains(where: q.contains)
        let local = mapSignals.contains { q.contains($0) } || visitFilter || cityInstruction ||
            (q.contains("收藏") && ["店","地点","吃","玩","咖啡","景点","餐馆","附近","打卡","餐厅","美食","想去","想吃","地图","去过","茶馆","地址","哪里"].contains(where: q.contains))
        let unclear = Self.clarify("这是地点还是生活事项？地点可以说「点亮当前城市」或「收藏当前位置」，记录活动请说「打卡瑜伽」。位置没有外发。")
        if text.utf8.count > 1_024 { return local ? unclear : nil }
        if let recap = VisitRecapQuery.parse(q) { return .review(recap) }
        if VisitRecapQuery.needsClarification(q) {
            return .clarify("可以问「上个月去过哪些城市」或「今年去过哪些店」。按实际到访日期统计，未发送给电脑。")
        }
        if let history = VisitHistoryQuery.parse(q) { return .history(history) }
        if VisitHistoryQuery.looksLikeHistory(q) {
            return .clarify("请单独问一座城市或一家店，例如「我上次去杭州是哪天」。只查询手机上的到访记录。")
        }
        if cityInstruction { return unclear }
        if ["点亮当前城市","打卡当前城市","打卡这座城市","城市打卡","帮我点亮这座城市","点亮这座城市","打卡这个城市","点亮城市","打卡城市"].contains(q) {
            return .show(.checkIn)
        }
        if ["我去过哪些城市","我去过多少个城市","我去过几座城市","我去过多少座城市","我点亮了哪些城市","点亮了几座城市",
            "查看去过的城市","去过的城市","我打卡过哪些城市","我的城市足迹","看看我去过哪些城市","打开我的城市足迹"].contains(q) {
            return .show(.savedCities)
        }

        let collect = ["帮我收藏一下","收藏一下","帮我收藏","帮我记住","给我收藏","收藏","记住"]
        if let prefix = collect.first(where: q.hasPrefix) {
            let rest = String(q.dropFirst(prefix.count))
            let targets = ["这里","这儿","当前的位置","当前位置","我现在的位置","现在的位置","我的位置","这个位置","这个地方",
                           "这家店","这家咖啡店","这家餐馆","这家餐厅","这家面馆","这个店","这个地点","这家商店"]
            if let target = targets.first(where: rest.hasPrefix) {
                let subject = String(rest.dropFirst(target.count))
                if subject.isEmpty { return .show(.newHere("")) }
                if let first = subject.first, "，,。:： ".contains(first),
                   let index = text.firstIndex(where: { "，,。:：".contains($0) }) {
                    let note = String(text[text.index(after: index)...]).trailTrimmed
                    return .show(.newHere(note))
                }
                return unclear
            }
            if local { return .clarify("请在足迹地图搜索店名，或说「收藏当前位置」。不会自动上传地点。") }
        }

        if ["地图","足迹","我的足迹","打开地图","打开足迹","打开我的足迹","我的地图","打开我的地图","打开足迹地图","足迹地图","打开我的足迹地图","看看我的足迹","我的足迹地图","查看足迹地图","查看我的足迹","查看收藏地点","我的收藏地点","我的收藏地图"].contains(q) {
            return .show(.map())
        }
        for prefix in ["在地图上搜索","在地图搜索","地图搜索","地图搜一下"] where q.hasPrefix(prefix) {
            let query = String(q.dropFirst(prefix.count))
            if !query.isEmpty && query.count <= 120 { return .show(.search(query)) }
            return unclear
        }

        if let prefix = ["我想要打卡", "我要打卡", "帮我打卡", "我想打卡", "打卡"].first(where: q.hasPrefix) {
            let subject = String(q.dropFirst(prefix.count))
            if ["北京","上海","杭州","成都","重庆","广州","深圳","天津","南京","武汉","厦门","西安","香港","澳门","苏州","宁波","长沙","青岛","昆明"].contains(subject)
                || subject.hasSuffix("市") || subject.hasSuffix("县") || subject.hasSuffix("城市") {
                return unclear
            }
        }
        guard local || (q.contains("收藏") && ["哪些", "几家", "几个", "多少", "想去"].contains(where: q.contains)) else { return nil }
        var scope = TrailFilter()
        if q.contains("附近") { scope.nearby = true }
        if q.contains("想去") || q.contains("没去过") || q.contains("想吃") { scope.status = .wish }
        else if q.contains("去过") { scope.status = .visited }
        let categories: [(SpotKind,[String])] = [(.food,["美食","吃的","餐馆","餐厅","饭店","好吃"]),
                                      (.coffee,["咖啡"]),(.fun,["游玩","玩的","好玩"]),
                                      (.sight,["景点","公园"]),(.shop,["购物","商场"])]
        let hits = categories.filter { $0.1.contains(where: q.contains) }
        if hits.count > 1 { return .clarify("请先选一个分类，如「杭州收藏的美食」。") }
        scope.kind = hits.first?.0
        var location = q
        for term in ["打开我的","打开","帮我看看","看看","查看","帮我查一下","帮我查","我之前在","我在","以前在","之前在","我的","我","在"] {
            if location.hasPrefix(term) { location.removeFirst(term.count) }
        }
        let cuts = ["足迹地图","收藏","有哪些","还有哪些","的收藏","想去","没去过","去过","附近","的足迹","有几家","有什么"]
        if let first = cuts.compactMap({ location.range(of: $0)?.lowerBound }).min() {
            var city = String(location[..<first])
            if city.hasSuffix("的") { city.removeLast() }
            if !city.isEmpty && !["之前","以前","今天","现在","曾经","有","我"].contains(city) {
                if city.count > 24 || city.contains(where: { "，,。的和、".contains($0) }) { return unclear }
                scope.city = city
            }
        }
        if ["删除","清空","分享","发送","上传","取消","附近有家","你觉得","花了多少","按评分","营业","几公里","最近一个月","昨天"].contains(where: q.contains) {
            return .clarify("请在足迹地图核对地点和操作。当前可按城市、分类、去过或想去筛选。")
        }
        guard q.contains("地图") || q.contains("收藏") || q.contains("足迹") || visitFilter else { return unclear }
        return .show(.map(scope))
    }
}
