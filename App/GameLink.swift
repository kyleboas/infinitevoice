import Foundation

/// Where your aircraft is and how it is flying.
struct Flight {
    var place: Place
    var altitude: Double, aboveGround: Double          // ft
    var heading: Double, track: Double, bank: Double   // degrees, true
    var variation: Double                              // add to a true heading to get the magnetic one
    var groundSpeed: Double, airspeed: Double, trueAirspeed: Double   // knots
    var climb: Double                                  // ft a minute
    var onGround: Bool, parkingBrake: Bool
    var destination = ""                               // the flight plan's last waypoint
    var departure = ""                                 // where you last took off
    var wind: GameLink.Wind?
}

/// Reads what your radio is tuned to, the wind, where your aircraft is and the callsigns near it from Infinite Flight Connect: the
/// data link the game offers other apps (Settings → General → Enable Infinite Flight Connect).
/// It only ever asks for values; it never sets one or sends a command.
///
/// Requests are an id (Int32) and a 0 byte; answers are the id, a length and the value, all
/// little-endian. Id -1 asks for the list of values ("823,4,aircraft/0/…/com_1/name").
final class GameLink: @unchecked Sendable {
    static let shared = GameLink()

    enum Radio: Equatable {
        case unknown              // no link: switched off in the game, or not in a flight
        case unicom(String)       // the airport's code
        case controller(String)   // a real one ("KSFO Tower")
        case other                // ATIS, or nothing
    }
    struct Wind { let from: Double, speed: Double }   // degrees true, metres a second

    private let lock = NSLock()
    private var _radio = Radio.unknown, _wind: Wind?, lastUse = Date.distantPast, running = false
    private var _flight: Flight?, lastFlightUse = Date.distantPast
    var wind: Wind? { lock.withLock { _wind } }

    /// The other aircraft around you. The game lists yours first, with no callsign.
    struct Neighbours {
        let callsigns: [String]
        let complete: Bool   // everyone you could hear is in it, and has a callsign
        let at: Date

        init?(_ json: Data, at: Date = Date()) {
            struct One: Decodable { let callsign: String?, latitude: Double?, longitude: Double? }
            guard let all = try? JSONDecoder().decode([One].self, from: json), let me = all.first, (me.callsign ?? "").isEmpty,
                  let lat = me.latitude, let lon = me.longitude else { return nil }
            let map = LocalMap(center: Place(lat: lat, lon: lon))
            func away(_ o: One) -> Double { o.latitude.flatMap { a in o.longitude.map { map.point(Place(lat: a, lon: $0)).length } } ?? 0 }
            let others = all.dropFirst()
            callsigns = others.compactMap(\.callsign).filter { !$0.isEmpty }
            // A long list may be cut off: then it has to reach past radio range.
            complete = !others.contains { ($0.callsign ?? "").isEmpty && away($0) < 100 }
                && (others.count < 20 || (others.map(away).max() ?? 0) > 60)
            self.at = at
        }
    }
    private var _neighbours: Neighbours?
    /// At most about 10 seconds old; nil when not in a flight.
    var neighbours: Neighbours? { lock.withLock { _neighbours.flatMap { Date().timeIntervalSince($0.at) < 25 ? $0 : nil } } }

    /// Your aircraft, about a second old. Read only while this is asked for; nil until the first answer.
    var flight: Flight? {
        lock.withLock { lastFlightUse = Date() }
        _ = radio   // keeps the link open
        return lock.withLock { _flight }
    }

    /// What the radio is tuned to, at most a few seconds old. The link stays open only while this is asked for.
    var radio: Radio {
        lock.lock(); defer { lock.unlock() }
        lastUse = Date()
        if !running {
            running = true
            Thread.detachNewThread { self.run() }
        }
        return _radio
    }

    static func radio(named name: String) -> Radio {
        let words = name.split(separator: " ")
        guard words.count >= 2, let last = words.last?.lowercased() else { return .other }
        if words.count == 2, ["unicom", "traffic"].contains(last) { return .unicom(words[0].uppercased()) }
        let positions = ["ground", "tower", "approach", "departure", "center", "centre"]
        return positions.contains(last) ? .controller(words.joined(separator: " ")) : .other
    }

    private func run() {
        while lock.withLock({ Date().timeIntervalSince(lastUse) < 30 }) {
            session()
            lock.withLock { _radio = .unknown; _wind = nil; _flight = nil; _neighbours = nil }
            Thread.sleep(forTimeInterval: 5)
        }
        lock.withLock { running = false }
    }

    /// One connection, until it breaks. Renewed every minute, as ids can change with the aircraft.
    private func session() {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { return }
        defer { close(s) }
        var wait = timeval(tv_sec: 5, tv_usec: 0), on: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var to = sockaddr_in()
        to.sin_family = sa_family_t(AF_INET)
        to.sin_port = in_port_t(10112).bigEndian
        to.sin_addr.s_addr = inet_addr("127.0.0.1")
        let open = withUnsafePointer(to: &to) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        guard open else { return }

        while true {
            guard let list = ask(s, -1).flatMap(Self.text) else { return }
            var ids: [String: Int32] = [:]
            for line in list.split(separator: "\n") {
                let f = line.split(separator: ",", maxSplits: 2)
                if f.count == 3, let id = Int32(f[0]) { ids[String(f[2]).trimmingCharacters(in: .whitespaces)] = id }
            }
            guard let station = ids["aircraft/0/systems/comm_radios/com_1/name"] else { return }
            func number(_ path: String) -> Double? { ids["aircraft/0/" + path].flatMap { ask(s, $0) }.flatMap(Self.number) }
            let renew = Date() + 60
            var nextLook = Date.distantPast
            while Date() < renew {
                guard lock.withLock({ Date().timeIntervalSince(lastUse) < 30 }), let name = ask(s, station).flatMap(Self.text) else { return }
                let from = ids["environment/wind_direction_true"].flatMap { ask(s, $0) }.flatMap(Self.float)
                let speed = ids["environment/wind_velocity"].flatMap { ask(s, $0) }.flatMap(Self.float)
                lock.withLock {
                    _radio = Self.radio(named: name)
                    // Angles come in radians.
                    _wind = from.flatMap { f in speed.map { Wind(from: f * 180 / .pi, speed: $0) } }
                }
                if Date() >= nextLook, let id = ids["infiniteflight/nearest_airplanes"] {
                    nextLook = Date() + 10
                    let n = ask(s, id).flatMap { Neighbours($0.dropFirst(4)) }
                    lock.withLock { _neighbours = n }
                }
                guard lock.withLock({ Date().timeIntervalSince(lastFlightUse) < 10 }) else {
                    lock.withLock { _flight = nil }
                    Thread.sleep(forTimeInterval: 2)
                    continue
                }
                let degrees = 180 / Double.pi, knots = 3600 / 1852.0
                if let lat = number("latitude"), let lon = number("longitude"), let altitude = number("altitude_msl"),
                   let above = number("altitude_agl"), let heading = number("heading_true"), let magnetic = number("heading_magnetic"),
                   let ground = number("groundspeed"), let air = number("indicated_airspeed"), let onGround = number("is_on_ground") {
                    let f = Flight(place: Place(lat: lat, lon: lon), altitude: altitude, aboveGround: above,
                                   heading: Angle.normal(heading * degrees), track: Angle.normal((number("course") ?? heading) * degrees),
                                   bank: (number("bank") ?? 0) * degrees, variation: Angle.turn(heading * degrees, magnetic * degrees),
                                   groundSpeed: ground * knots, airspeed: air * knots, trueAirspeed: (number("true_airspeed") ?? air) * knots,
                                   climb: (number("vertical_speed") ?? 0) * 196.85, onGround: onGround != 0,
                                   parkingBrake: number("systems/parking_brake/state") ?? 0 != 0,
                                   destination: ids["aircraft/0/flightplan/destination_waypoint_name"].flatMap { ask(s, $0) }.flatMap(Self.text) ?? "",
                                   departure: ids["aircraft/0/last_takeoff_airport"].flatMap { ask(s, $0) }.flatMap(Self.text) ?? "",
                                   wind: lock.withLock { _wind })
                    lock.withLock { _flight = f }
                } else { lock.withLock { _flight = nil } }
                Thread.sleep(forTimeInterval: 0.8)
            }
        }
    }

    private func ask(_ s: Int32, _ id: Int32) -> Data? {
        var request = withUnsafeBytes(of: id.littleEndian) { Data($0) }
        request.append(0)   // 0 = read
        guard request.withUnsafeBytes({ send(s, $0.baseAddress!, 5, 0) }) == 5 else { return nil }
        while true {
            guard let head = receive(s, 8) else { return nil }
            let size = Self.int(head.dropFirst(4))
            guard (0...4_000_000).contains(size), let body = receive(s, Int(size)) else { return nil }
            if Self.int(head) == id { return body }
        }
    }

    private func receive(_ s: Int32, _ n: Int) -> Data? {
        var d = Data(count: n), got = 0
        while got < n {
            let r = d.withUnsafeMutableBytes { recv(s, $0.baseAddress! + got, n - got, 0) }
            if r <= 0 { return nil }
            got += r
        }
        return d
    }

    private static func int(_ d: Data) -> Int32 { Int32(bitPattern: d.prefix(4).reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }) }
    /// Strings start with their length.
    private static func text(_ d: Data) -> String? { d.count >= 4 ? String(decoding: d.dropFirst(4), as: UTF8.self) : nil }
    /// A true/false (1 byte), whole number or float (4) or double (8), by its size. Whole numbers here are only ever small.
    private static func number(_ d: Data) -> Double? {
        switch d.count {
        case 1: return Double(d.first!)
        case 8: return Double(bitPattern: d.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
        default: return float(d)
        }
    }
    private static func float(_ d: Data) -> Double? { d.count == 4 ? Double(Float(bitPattern: UInt32(bitPattern: int(d)))) : nil }
}
