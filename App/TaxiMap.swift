import Foundation

/// An airport's taxiways, stands and holding positions, from OpenStreetMap (© OpenStreetMap
/// contributors, ODbL). Fetched once per airport, when you ask for the controller there, and kept
/// for a month. The request holds only the airport's position. Made into a graph the way the
/// atc-at-home research does: shortest route, never along a runway unless there is no other way.
struct TaxiMap {
    struct Route {
        var path: [Point]                 // nautical miles on `map`, from the aircraft to the end
        var via: [String]                 // "A", "B3"
        var crossings: [(runway: Airport.Runway, holdAt: Double)]   // miles along the path to stop at
        var length: Double { zip(path, path.dropFirst()).reduce(0) { $0 + ($1.1 - $1.0).length } }

        /// Miles along the path nearest to a position, and how far off it that is.
        func progress(_ p: Point) -> (along: Double, off: Double) {
            var best = (along: 0.0, off: Double.infinity), sofar = 0.0
            for (a, b) in zip(path, path.dropFirst()) {
                let n = p.nearest(a, b), l = (b - a).length
                if n.distance < best.off { best = (sofar + n.along * l, n.distance) }
                sofar += l
            }
            return best
        }
    }
    private enum Kind { case taxi, stand, runway, link }
    private struct Edge { let to: Int, name: String?, kind: Kind, length: Double }
    private static let meter = 1 / 1852.0

    let airport: Airport
    let map: LocalMap
    private var points: [Point] = []
    private var edges: [[Edge]] = []
    private var holds: Set<Int> = []
    private(set) var stands: [(name: String?, node: Int)] = []
    /// Each runway once: its two ends, and where they are.
    private let strips: [(a: Airport.Runway, b: Airport.Runway, from: Point, to: Point)]

    // MARK: Building

    private struct Answer: Decodable {
        struct Element: Decodable {
            let type: String, id: Int
            let lat: Double?, lon: Double?, nodes: [Int]?, tags: [String: String]?
        }
        let elements: [Element]
    }

    init?(_ json: Data, airport: Airport) {
        guard let all = try? JSONDecoder().decode(Answer.self, from: json).elements else { return nil }
        self.airport = airport
        let map = LocalMap(center: airport.place)
        self.map = map
        strips = stride(from: 0, to: airport.all.count - 1, by: 2).compactMap { i in
            let a = airport.all[i], b = airport.all[i + 1]
            guard let p = a.start, let q = b.start else { return nil }
            return (a, b, map.point(p), map.point(q))
        }
        var at: [Int: Point] = [:], index: [Int: Int] = [:]
        for e in all where e.type == "node" { if let lat = e.lat, let lon = e.lon { at[e.id] = map.point(Place(lat: lat, lon: lon)) } }

        func node(_ id: Int) -> Int? {
            if let i = index[id] { return i }
            guard let p = at[id] else { return nil }
            index[id] = points.count
            points.append(p); edges.append([])
            return points.count - 1
        }
        func join(_ a: Int, _ b: Int, _ name: String?, _ kind: Kind) {
            let l = (points[a] - points[b]).length
            edges[a].append(Edge(to: b, name: name, kind: kind, length: l))
            edges[b].append(Edge(to: a, name: name, kind: kind, length: l))
        }
        var standWays: [(name: String?, nodes: [Int])] = [], aprons: [[Point]] = []
        for e in all where e.type == "way" {
            let tags = e.tags ?? [:], ids = e.nodes ?? []
            let kind: Kind
            switch tags["aeroway"] {
            case "taxiway", "taxilane": kind = .taxi
            case "parking_position": kind = .stand
            case "runway": kind = .runway
            case "apron": aprons.append(ids.compactMap { at[$0] }); continue
            default: continue
            }
            let nodes = ids.compactMap(node)
            let name = Self.name(tags["ref"] ?? tags["name"], taxiway: kind == .taxi)
            for (a, b) in zip(nodes, nodes.dropFirst()) where a != b { join(a, b, name, kind) }
            if kind == .stand, nodes.count > 1 { standWays.append((name, nodes)) }
        }
        let taxi = points.indices.filter { edges[$0].contains { $0.kind == .taxi } }
        guard !taxi.isEmpty else { return nil }
        let (spots, lines) = (points, edges)   // as they are now, for the functions below
        func nearestTaxi(_ p: Point, within m: Double) -> Int? {
            taxi.map { ($0, (spots[$0] - p).length) }.min { $0.1 < $1.1 }.flatMap { $0.1 <= m * Self.meter ? $0.0 : nil }
        }
        func onTaxiway(_ n: Int) -> Bool { lines[n].contains { $0.kind == .taxi } }
        var links: [(Int, Int)] = []
        for w in standWays {
            let first = w.nodes.first!, last = w.nodes.last!
            // The stand is the end away from the taxiway.
            let end = onTaxiway(first) ? last : onTaxiway(last) ? first
                : edges[first].count >= edges[last].count && edges[first].count > 1 ? last : first
            if !w.nodes.contains(where: onTaxiway) {
                for n in [first, last] { if let t = nearestTaxi(points[n], within: 90) { links.append((n, t)) } }
            }
            stands.append((w.name, end))
        }
        for e in all where e.type == "node" {
            guard let kind = e.tags?["aeroway"], let p = at[e.id] else { continue }
            if kind == "holding_position", let i = index[e.id] { holds.insert(i) }
            if kind == "gate" || kind == "parking_position", let ref = Self.name(e.tags?["ref"], taxiway: false) {
                if stands.contains(where: { $0.name == ref }) { continue }
                // A gate is on the building: the stand in front of it, or the nearest taxiway.
                let near = stands.filter { $0.name == nil && (points[$0.node] - p).length < 60 * Self.meter }
                    .min { (points[$0.node] - p).length < (points[$1.node] - p).length }
                if let n = near?.node ?? nearestTaxi(p, within: 120) { stands.append((ref, n)) }
            }
        }
        for (a, b) in links { join(a, b, nil, .link) }
        if stands.isEmpty {   // small airports: anywhere on the apron
            stands = taxi.filter { n in aprons.contains { Self.inside(points[n], $0) } }.map { (nil, $0) }
        }
        if stands.isEmpty {   // not even an apron: where a taxiway ends away from the runways
            stands = taxi.filter { n in edges[n].count == 1 && !strips.contains { points[n].nearest($0.from, $0.to).distance < 100 * Self.meter } }
                .map { (nil, $0) }
        }
    }

    /// "Taxiway Alpha" and "A;B" are in the data too.
    private static func name(_ s: String?, taxiway: Bool) -> String? {
        guard var n = s?.split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) else { return nil }
        if taxiway { n = n.replacing(#/(?i)^(taxiway|taxilane|twy)\s+/#, with: "") }
        return n.isEmpty || n.count > 12 ? nil : n
    }

    private static func inside(_ p: Point, _ shape: [Point]) -> Bool {
        var inside = false
        for (a, b) in zip(shape, shape.dropFirst()) where (a.y > p.y) != (b.y > p.y) {
            if p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x { inside.toggle() }
        }
        return inside
    }

    // MARK: Routes

    /// To a stand: the one asked for, or else the nearest to taxi to.
    func toParking(from p: Point, heading: Double, stand: String?) -> (route: Route, stand: String?)? {
        let wanted = stand.map { $0.uppercased().filter { !$0.isWhitespace } } ?? ""
        let named = stands.filter { $0.name?.uppercased().filter { !$0.isWhitespace } == wanted }
        let goals = !named.isEmpty ? named : stands.contains { $0.name != nil } ? stands.filter { $0.name != nil } : stands
        let found = search(from: p, heading: heading, to: Set(goals.map(\.node)), avoiding: nil)
        guard let found, let r = route(found, from: p, entering: nil) else { return nil }
        return (r, named.first?.name)
    }

    func place(_ node: Int) -> Point { points[node] }

    /// To the holding point of a runway, at its start.
    func toRunway(_ end: String, from p: Point, heading: Double) -> Route? {
        guard let strip = strips.first(where: { $0.a.end == end || $0.b.end == end }) else { return nil }
        let start = strip.a.end == end ? strip.from : strip.to, far = strip.a.end == end ? strip.to : strip.from
        // Where taxiways meet the runway, nearest to its start first.
        let entries = points.indices.filter { n in
            edges[n].contains { $0.kind == .taxi } && points[n].nearest(start, far).distance < 20 * Self.meter
        }
        let first = entries.map { (points[$0] - start).length }.min() ?? 0
        let goals = Set(entries.filter { (points[$0] - start).length < first + 120 * Self.meter })
        guard !goals.isEmpty, let found = search(from: p, heading: heading, to: goals, avoiding: end) else { return nil }
        return route(found, from: p, entering: end)
    }

    /// Shortest way over the graph. The aircraft starts on the nearest taxiway, preferring the way it faces.
    private func search(from p: Point, heading: Double, to goals: Set<Int>, avoiding own: String?) -> [(node: Int, edge: Edge?)]? {
        var near: (a: Int, b: Int, edge: Edge, distance: Double)?
        for a in points.indices {
            for e in edges[a] where e.to > a && e.kind != .link {
                // Just off the runway, its taxiway counts; on the runway, the runway does.
                let d = p.nearest(points[a], points[e.to]).distance + (e.kind == .runway ? 15 * Self.meter : 0)
                if d < near?.distance ?? .infinity { near = (a, e.to, e, d) }
            }
        }
        guard let near, near.distance < 400 * Self.meter else { return nil }
        var cost = [Double](repeating: .infinity, count: points.count), before = [(Int, Edge)?](repeating: nil, count: points.count)
        var heap = Heap(), firstEdge: [Int: Edge] = [:]
        for n in [near.a, near.b] {
            let d = points[n] - p
            let behind = d.length > 8 * Self.meter && abs(Angle.turn(heading, d.bearing)) > 100
            cost[n] = d.length + (behind ? 400 * Self.meter : 0)
            firstEdge[n] = near.edge
            heap.push(cost[n], n)
        }
        var end: Int?
        while let (c, n) = heap.pop() {
            if c > cost[n] { continue }
            if goals.contains(n) { end = n; break }
            for e in edges[n] {
                var k: Double
                switch e.kind {
                case .taxi: k = e.length
                case .stand, .link: k = e.length * 4      // only at the ends of a route
                case .runway: k = e.length * 6 + 50 * Self.meter
                }
                // Keep off runways: crossing one costs as much as 400 m of taxiing, crossing your own is a last resort.
                for s in strips where e.kind != .runway {
                    guard points[e.to].nearest(s.from, s.to).distance < 25 * Self.meter, points[n].nearest(s.from, s.to).distance >= 25 * Self.meter else { continue }
                    let mine = s.a.end == own || s.b.end == own
                    if !(mine && goals.contains(e.to)) { k += (mine ? 4000 : 400) * Self.meter }
                }
                if c + k < cost[e.to] { cost[e.to] = c + k; before[e.to] = (n, e); heap.push(c + k, e.to) }
            }
        }
        guard var n = end else { return nil }
        var steps: [(Int, Edge?)] = []
        while let (m, e) = before[n] { steps.append((n, e)); n = m }
        steps.append((n, firstEdge[n]))
        return steps.reversed()
    }

    private func route(_ steps: [(node: Int, edge: Edge?)], from p: Point, entering own: String?) -> Route? {
        var r = Route(path: [p] + steps.map { points[$0.node] }, via: [], crossings: [])
        // Names in order, leaving out pieces of under 25 m where taxiways cross.
        var runs: [(name: String, length: Double)] = []
        for (i, s) in steps.enumerated() {
            guard let e = s.edge, e.kind == .taxi || e.kind == .runway else { continue }
            let length = (r.path[i + 1] - r.path[i]).length
            guard let name = e.kind == .runway ? e.name.map({ "runway " + ($0.split(separator: "/").first.map(String.init) ?? $0) }) : e.name else { continue }
            if runs.last?.name == name { runs[runs.count - 1].length += length } else { runs.append((name, length)) }
        }
        for run in runs where run.length > (run.name.hasPrefix("runway") ? 60 : 25) * Self.meter && r.via.last != run.name { r.via.append(run.name) }
        if r.via.isEmpty, let only = runs.max(by: { $0.length < $1.length }), !only.name.hasPrefix("runway") { r.via = [only.name] }

        // Where it meets runways. The stop is the holding position before it, or the usual distance from the middle.
        var along = 0.0, holdAt: [Double] = []
        let total = r.length
        for (i, (a, b)) in zip(r.path, r.path.dropFirst()).enumerated() {
            let l = (b - a).length
            if i > 0, holds.contains(steps[i - 1].node) { holdAt.append(along) }
            for s in strips {
                let mine = s.a.end == own || s.b.end == own
                guard let t = mine && i == r.path.count - 2 ? 1 : Self.cross(a, b, s.from, s.to) else { continue }
                let meets = along + t * l, gap = (max(s.a.length, s.b.length) >= 6000 ? 85 : 50) * Self.meter
                guard meets > gap * 0.7 || mine else { continue }   // leaving the runway it is on
                if r.crossings.contains(where: { $0.runway.end == s.a.end || $0.runway.end == s.b.end }), !mine { continue }
                var stop = meets
                var x = meets   // back along the path until far enough from the runway
                while x > 0, r.at(x).nearest(s.from, s.to).distance < gap { x -= 5 * Self.meter }
                stop = max(0, x)
                if let h = holdAt.last(where: { $0 > meets - 220 * Self.meter && $0 < meets - 20 * Self.meter }) { stop = h }
                let called = own.flatMap(airport.runway).map { o in
                    abs(Angle.turn(s.a.heading, o.heading)) <= abs(Angle.turn(s.b.heading, o.heading)) ? s.a : s.b
                } ?? s.a
                r.crossings.append((called, min(stop, total)))
            }
            along += l
        }
        return r
    }

    /// How far along a–b (0...1) it crosses c–d.
    private static func cross(_ a: Point, _ b: Point, _ c: Point, _ d: Point) -> Double? {
        let r = b - a, s = d - c, k = r.x * s.y - r.y * s.x
        guard abs(k) > 1e-15 else { return nil }
        let t = ((c.x - a.x) * s.y - (c.y - a.y) * s.x) / k, u = ((c.x - a.x) * r.y - (c.y - a.y) * r.x) / k
        return (0...1).contains(t) && (0...1).contains(u) ? t : nil
    }

    private struct Heap {
        private var items: [(Double, Int)] = []
        mutating func push(_ c: Double, _ n: Int) {
            items.append((c, n))
            var i = items.count - 1
            while i > 0, items[(i - 1) / 2].0 > items[i].0 { items.swapAt(i, (i - 1) / 2); i = (i - 1) / 2 }
        }
        mutating func pop() -> (Double, Int)? {
            guard let top = items.first else { return nil }
            let last = items.removeLast()
            if items.isEmpty { return top }
            items[0] = last
            var i = 0
            while true {
                var m = i
                for c in [2 * i + 1, 2 * i + 2] where c < items.count && items[c].0 < items[m].0 { m = c }
                if m == i { return top }
                items.swapAt(i, m); i = m
            }
        }
    }

    // MARK: Fetching

    /// From the disk, or else OpenStreetMap. nil when neither has the airport's taxiways.
    static func load(_ airport: Airport) async -> TaxiMap? {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("InfiniteVoice/taxiways")
        let file = folder.appendingPathComponent(airport.code + ".json")
        let age = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date).map { Date().timeIntervalSince($0) }
        if let age, age < 30 * 86400, let d = try? Data(contentsOf: file) { return TaxiMap(d, airport: airport) }

        let ends = airport.all.compactMap(\.start) + [airport.place]
        let lat = ends.map(\.lat), lon = ends.map(\.lon), wide = 0.02 / max(0.1, cos(airport.place.lat * .pi / 180))
        let box = String(format: "(%.3f,%.3f,%.3f,%.3f)", locale: Locale(identifier: "en_US_POSIX"),
                         lat.min()! - 0.015, lon.min()! - wide, lat.max()! + 0.015, lon.max()! + wide)
        let query = """
            [out:json][timeout:25];(way["aeroway"~"^(taxiway|taxilane|parking_position|runway|apron)$"]\(box);\
            node["aeroway"~"^(holding_position|parking_position|gate)$"]\(box););out body;>;out skel qt;
            """
        for server in ["https://overpass-api.de/api/interpreter", "https://overpass.private.coffee/api/interpreter"] {
            var request = URLRequest(url: URL(string: server)!, timeoutInterval: 30)
            request.httpMethod = "POST"
            request.setValue("taxi-map/1.0", forHTTPHeaderField: "User-Agent")
            var allowed = CharacterSet.alphanumerics; allowed.insert(charactersIn: "-._~")
            request.httpBody = Data(("data=" + query.addingPercentEncoding(withAllowedCharacters: allowed)!).utf8)
            guard let (d, r) = try? await URLSession.shared.data(for: request), (r as? HTTPURLResponse)?.statusCode == 200,
                  d.count < 30_000_000, (try? JSONDecoder().decode(Answer.self, from: d)) != nil else { continue }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? d.write(to: file)
            return TaxiMap(d, airport: airport)
        }
        return age != nil ? (try? Data(contentsOf: file)).flatMap { TaxiMap($0, airport: airport) } : nil
    }
}

extension TaxiMap.Route {
    /// The point this many miles along the path.
    func at(_ along: Double) -> Point {
        var left = along
        for (a, b) in zip(path, path.dropFirst()) {
            let l = (b - a).length
            if left <= l, l > 0 { return a + (b - a) * (max(0, left) / l) }
            left -= l
        }
        return path.last!
    }
}
