import Foundation

/// A point on a flat map, in nautical miles east (x) and north (y) of somewhere.
struct Point {
    var x: Double, y: Double
    static func + (a: Point, b: Point) -> Point { Point(x: a.x + b.x, y: a.y + b.y) }
    static func - (a: Point, b: Point) -> Point { Point(x: a.x - b.x, y: a.y - b.y) }
    static func * (a: Point, k: Double) -> Point { Point(x: a.x * k, y: a.y * k) }
    var length: Double { hypot(x, y) }
    /// Direction in degrees from north.
    var bearing: Double { Angle.normal(atan2(x, y) * 180 / .pi) }
    static func toward(_ bearing: Double) -> Point { Point(x: sin(bearing * .pi / 180), y: cos(bearing * .pi / 180)) }
    /// How far to go from `a` along a–b to be nearest (0...1), and how far away that is.
    func nearest(_ a: Point, _ b: Point) -> (along: Double, distance: Double) {
        let d = b - a, l2 = d.x * d.x + d.y * d.y
        let t = l2 == 0 ? 0 : max(0, min(1, ((x - a.x) * d.x + (y - a.y) * d.y) / l2))
        return (t, (self - (a + d * t)).length)
    }
}

enum Angle {
    static func normal(_ a: Double) -> Double { let r = a.truncatingRemainder(dividingBy: 360); return r < 0 ? r + 360 : r }
    /// From a to b the short way: right is positive.
    static func turn(_ a: Double, _ b: Double) -> Double { let d = normal(b - a); return d > 180 ? d - 360 : d }
}

struct Place { var lat: Double, lon: Double }

/// The flat map around a place. Good enough within the hundred miles this is used for.
struct LocalMap {
    let center: Place
    private var squeeze: Double { max(0.02, cos(center.lat * .pi / 180)) }
    func point(_ p: Place) -> Point {
        Point(x: Angle.turn(center.lon, p.lon) * 60 * squeeze, y: (p.lat - center.lat) * 60)
    }
    func place(_ p: Point) -> Place { Place(lat: center.lat + p.y / 60, lon: center.lon + p.x / 60 / squeeze) }
}

/// The airports in runways.tsv, made from OurAirports (public domain) by tools/runways.py.
struct Airport {
    struct Runway {
        let end: String          // "08", "28L"
        let heading: Double      // true
        let length: Double       // ft
        let start: Place?        // nil: the data doesn't say, so no vectors to it
        let elevation: Double    // ft
        let displaced: Double    // ft from the start to where the landing part begins
    }
    let code: String, name: String, accent: String, airlines: Bool
    let place: Place
    let all: [Runway]            // in pairs: the two ends of one runway

    /// Those long enough to be the airport's main ones.
    var runways: [Runway] {
        let longest = all.map(\.length).max() ?? 0
        return all.filter { $0.length >= longest * 0.6 }
    }
    func runway(_ end: String) -> Runway? { all.first { $0.end == end } }

    /// The runway most into the wind; the first listed when it is calm or not known.
    func runway(for wind: GameLink.Wind?) -> Runway? {
        guard let wind, wind.speed > 2 else { return runways.first }
        return runways.max { cos(($0.heading - wind.from) * .pi / 180) < cos(($1.heading - wind.from) * .pi / 180) }
    }

    static func find(_ code: String) -> Airport? { lines[code.uppercased()].flatMap { parse($0, as: code.uppercased()) } }

    static func nearest(to p: Place, within nm: Double) -> Airport? {
        let map = LocalMap(center: p)
        var best: (Double, Substring)?
        for (line, at) in places where abs(at.lat - p.lat) * 60 <= nm {
            let d = map.point(at).length
            if d <= nm, d < best?.0 ?? .infinity { best = (d, line) }
        }
        return best.flatMap { b in parse(b.1, as: String(b.1.prefix { $0 != " " && $0 != "\t" })) }
    }

    /// The nearest first, with a runway of 3,000 ft or more.
    static func near(_ p: Place, within nm: Double, count: Int) -> [Airport] {
        let map = LocalMap(center: p)
        let close = places.filter { abs($0.1.lat - p.lat) * 60 <= nm }.map { ($0.0, map.point($0.1).length) }.filter { $0.1 <= nm }.sorted { $0.1 < $1.1 }
        var found: [Airport] = []
        for (line, _) in close where found.count < count {
            if let a = parse(line, as: String(line.prefix { $0 != " " && $0 != "\t" })), a.all.contains(where: { $0.length >= 3000 && $0.start != nil }) { found.append(a) }
        }
        return found
    }

    private static let text: String = Bundle.main.url(forResource: "runways", withExtension: "tsv")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
    private static let lines: [String: Substring] = {
        var t: [String: Substring] = [:]
        for line in text.split(separator: "\n") {
            for code in line.prefix(while: { $0 != "\t" }).split(separator: " ") where t[String(code)] == nil { t[String(code)] = line }
        }
        return t
    }()
    private static let places: [(Substring, Place)] = text.split(separator: "\n").compactMap { line in
        let f = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard f.count == 7, let lat = Double(f[4]), let lon = Double(f[5]) else { return nil }
        return (line, Place(lat: lat, lon: lon))
    }

    private static func parse(_ line: Substring, as code: String) -> Airport? {
        let f = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard f.count == 7, let lat = Double(f[4]), let lon = Double(f[5]) else { return nil }
        let ends = f[6].split(separator: " ").compactMap { e -> Runway? in
            let p = e.split(separator: ":", omittingEmptySubsequences: false)
            guard p.count >= 3, let heading = Double(p[1]), let length = Double(p[2]) else { return nil }
            let n = p.dropFirst(3).compactMap { Double($0) }
            return Runway(end: String(p[0]), heading: heading, length: length, start: n.count == 4 ? Place(lat: n[0], lon: n[1]) : nil,
                          elevation: n.count == 4 ? n[2] : 0, displaced: n.count == 4 ? n[3] : 0)
        }
        return Airport(code: code, name: String(f[1]), accent: String(f[2]), airlines: f[3] == "1", place: Place(lat: lat, lon: lon), all: ends)
    }
}

/// The highest ground in every 0.05 degree square (about 3 miles), made from NOAA's ETOPO1
/// (public domain) by tools/terrain.py, which describes the file.
enum Terrain {
    private static let file: Data = Bundle.main.url(forResource: "terrain", withExtension: "bin")
        .flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) } ?? Data()
    private static let lock = NSLock()
    nonisolated(unsafe) private static var tiles: [Int: Data] = [:]

    private static func tile(_ i: Int) -> Data {
        lock.lock(); defer { lock.unlock() }
        if let t = tiles[i] { return t }
        func offset(_ n: Int) -> Int { file[(n * 4)..<(n * 4 + 4)].reversed().reduce(0) { $0 << 8 | Int($1) } }
        var t = Data()
        if file.count > 2596 {
            let range = offset(i)..<offset(i + 1)
            if !range.isEmpty { t = (try? (Data(file[range]) as NSData).decompressed(using: .zlib) as Data) ?? Data() }
        }
        if tiles.count >= 40 { tiles = [:] }
        tiles[i] = t
        return t
    }

    /// Feet above sea level; 0 at sea.
    static func highest(at p: Place) -> Double {
        let row = max(0, min(3599, Int((90 - p.lat) / 0.05))), column = Int(Angle.normal(p.lon + 180) / 0.05) % 7200
        let t = tile(row / 200 * 36 + column / 200)
        return t.isEmpty ? 0 : Double(t[row % 200 * 200 + column % 200]) * 128
    }

    /// The highest and the lowest square within `nm` of a place.
    static func range(around p: Place, within nm: Double) -> (high: Double, low: Double) {
        let map = LocalMap(center: p), n = max(1, Int((nm / 1.5).rounded(.up)))
        var high = 0.0, low = Double.infinity
        for i in -n...n {
            for j in -n...n {
                let at = Point(x: Double(i), y: Double(j)) * (nm / Double(n))
                guard at.length <= nm + 0.01 else { continue }
                let h = highest(at: map.place(at))
                high = max(high, h); low = min(low, h)
            }
        }
        return (high, low)
    }

    /// The lowest safe altitude along a straight line: 1,000 ft above everything within 3 miles, 2,000 in the
    /// mountains, and a little more there because the data rounds peaks off (Everest is 1,600 ft low).
    static func safeAltitude(_ map: LocalMap, from a: Point, to b: Point, within nm: Double = 3) -> Double {
        let steps = max(1, Int(((b - a).length / 2).rounded(.up)))
        var high = 0.0, low = Double.infinity
        for i in 0...steps {
            let r = range(around: map.place(a + (b - a) * (Double(i) / Double(steps))), within: nm)
            high = max(high, r.high); low = min(low, r.low)
        }
        return ((high + (high - low > 2500 ? 2000 + (high - low) * 0.08 : 1000)) / 100).rounded(.up) * 100
    }
}
