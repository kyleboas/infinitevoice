import Foundation

/// An AI controller for one aircraft, yours: taxi to the runway, takeoff, vectors to an approach, the
/// approach and landing clearances, and taxi to parking. It watches where you are and talks; you
/// fly. It never controls the aircraft, and it can't see other aircraft.
///
/// The rules come from the atc-at-home research, which follows FAA Order JO 7110.65: join the final
/// outside the approach gate (5-9-1) at no more than 30 degrees (5-9-2), below the glidepath, with an
/// altitude to keep until established (5-9-4), never below the safe altitude (5-6-3), speed changes only
/// outside 5 miles (5-7-1), taxi clearances with a route (3-7-2) and one runway crossing at a time.
/// That controller knows one airport; this one works out the pattern for any runway.
///
/// Used only on BannerReader's queue.
struct Controller {
    enum Approach: String, CaseIterable {
        case ils, rnav, visual
        var name: String {
            switch self {
            case .ils: "ILS"
            case .rnav: "RNAV"
            case .visual: "Visual"
            }
        }
        /// As said in a call ("cleared visual approach runway 08").
        var said: String { self == .visual ? "visual" : name }
        static let key = "controllerApproach"
    }
    enum Request { case land, taxiToRunway, taxiToParking }
    struct Call: Equatable { let text: String; let fromYou: Bool; let position: String }

    enum Phase: Equatable {
        case vectors, cleared, tower, final, missed, landed   // arriving
        case taxiIn
        case taxiOut, holding, takeoff, airborne              // leaving
        case done
    }

    let airport: Airport, runway: Airport.Runway, approach: Approach
    var callsign: String
    let request: Request
    var stand: String?
    var taxiMap: TaxiMap?
    private(set) var mapTried = false       // taxiMap is nil because there is none, not because it is still on its way
    mutating func found(_ map: TaxiMap?) { taxiMap = map; mapTried = true }

    private(set) var phase: Phase
    private(set) var instruction = ""       // the last thing it told you, for the menu and "say again"
    private(set) var lastPosition = "approach"   // who you are talking to
    private var checkedIn = false
    private var since = Date.distantPast    // when this phase began
    private var saidAt = Date.distantPast   // when it last told you something

    // MARK: Starting

    /// nil `why` and a controller, or the reason it can't help.
    static func start(_ request: Request, _ f: Flight, airport: Airport, runway: Airport.Runway, approach: Approach,
                      callsign: String, stand: String?, now: Date = Date()) -> (Controller?, why: String?) {
        var c = Controller(airport: airport, runway: runway, approach: approach, callsign: callsign, request: request, stand: stand,
                           phase: request == .land ? .vectors : request == .taxiToRunway ? .taxiOut : .taxiIn)
        c.since = now
        if request == .land {
            guard !f.onGround else { return (nil, "You're on the ground") }
            guard let final = Final(runway) else { return (nil, "No position data for runway \(runway.end)") }
            let away = (final.map.point(f.place)).length
            guard away <= 100 else { return (nil, "\(airport.code) is \(Int(away)) miles away. Ask again within 100") }
            guard let (side, pattern) = Self.plan(f, final) else { return (nil, "The ground is too high for vectors to runway \(runway.end)") }
            c.side = side
            c.pattern = pattern
            c.join = pattern.join
        } else {
            guard f.onGround else { return (nil, "You're not on the ground") }
        }
        return (c, nil)
    }

    private init(airport: Airport, runway: Airport.Runway, approach: Approach, callsign: String, request: Request, stand: String?, phase: Phase) {
        self.airport = airport; self.runway = runway; self.approach = approach; self.callsign = callsign
        self.request = request; self.stand = stand; self.phase = phase
        if request != .land { lastPosition = "ground" }
    }

    // MARK: Talking

    /// An instruction and your readback of it.
    private mutating func tell(_ position: String, _ parts: [String], now: Date, before: String? = nil, note: String? = nil, readback: Bool = true) -> [Call] {
        instruction = Self.capital(parts.joined(separator: ", "))
        lastPosition = position
        saidAt = now
        let lead = [callsign, before].compactMap { $0 } + [note].compactMap { $0 }
        var calls = [Call(text: (lead + parts).joined(separator: ", "), fromYou: false, position: position)]
        if readback { calls.append(Call(text: Self.capital(parts.joined(separator: ", ")) + ", " + callsign, fromYou: true, position: position)) }
        return calls
    }
    private func ask(_ position: String, _ text: String) -> Call {
        Call(text: "\(station(position)), \(callsign), \(text)", fromYou: true, position: position)
    }
    private func station(_ position: String) -> String { airport.name + " " + Self.capital(position) }
    private static func capital(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }
    private func enter(_ p: Phase, _ now: Date) -> Controller { var c = self; c.phase = p; c.since = now; c.checkedIn = false; return c }

    func sayAgain() -> [Call] {
        guard !instruction.isEmpty else { return [] }
        let said = instruction.prefix(1).lowercased() + instruction.dropFirst()
        return [Call(text: "Say again for \(callsign)", fromYou: true, position: lastPosition),
                Call(text: "\(callsign), I say again, \(said)", fromYou: false, position: lastPosition)]
    }

    private static func feet(_ a: Double) -> String {
        let n = Int((a / 100).rounded()) * 100
        return n >= 18000 ? "FL\(n / 100)" : n >= 1000 ? "\(n / 1000)," + String(format: "%03d", n % 1000) : "\(n)"
    }
    private static func heading(_ h: Int) -> String { String(format: "%03d", h) }

    /// "wind 240 at 8", magnetic, as Tower says it.
    private func windCheck(_ f: Flight) -> String {
        guard let w = f.wind, w.speed * 1.944 >= 3 else { return "wind calm" }
        let from = Int((Angle.normal(w.from + f.variation) / 10).rounded()) * 10
        return "wind \(Self.heading(from == 0 ? 360 : from)) at \(Int((w.speed * 1.944).rounded()))"
    }

    private static func direction(_ bearing: Double) -> String {
        ["north", "northeast", "east", "southeast", "south", "southwest", "west", "northwest"][Int((bearing / 45).rounded()) % 8]
    }

    // MARK: What you can ask for on the way

    enum Ask { case goAround, newVectors, newRoute, ready, cancel }

    /// What makes sense now.
    func asks(_ f: Flight) -> [Ask] {
        switch phase {
        case .cleared: [.newVectors, .cancel]
        case .tower, .final: f.onGround ? [.cancel] : [.goAround, .cancel]
        case .taxiOut: !checkedIn ? [.cancel] : atRunway(f) ? [.ready, .cancel] : [.newRoute, .cancel]
        case .taxiIn: checkedIn ? [.newRoute, .cancel] : [.cancel]
        case .done: []
        default: [.cancel]
        }
    }

    mutating func ask(_ a: Ask, _ f: Flight, now: Date = Date()) -> [Call] {
        guard asks(f).contains(a) else { return [] }
        switch a {
        case .goAround: return goAround(f, now)
        case .newVectors:
            guard let final = Final(runway) else { return [] }
            return [Call(text: "\(callsign), request vectors for another approach", fromYou: true, position: lastPosition)]
                + breakOff(f, final, now, note: "roger")
        case .newRoute:
            strayed = nil
            return [Call(text: "\(callsign), request new taxi route", fromYou: true, position: "ground")]
                + clearedToTaxi(f, now, note: "revised taxi clearance")
        case .ready: return ready(now)
        case .cancel:
            phase = .done
            let call = Call(text: "\(callsign), cancel my request", fromYou: true, position: lastPosition)
            return [call] + tell(lastPosition, [f.onGround ? "taxi at your discretion" : "resume own navigation"], now: now, note: "roger")
        }
    }

    /// At the holding point of the runway you leave from, or near its start where no taxiways are known.
    private func atRunway(_ f: Flight) -> Bool {
        guard let map = taxiMap, let route, let hold = route.crossings.last else { return nearStart(f) }
        return crossed >= route.crossings.count - 1 && (hold.holdAt - route.progress(map.map.point(f.place)).along) * 1852 < 150
    }

    // MARK: Each second

    /// What is said now. Ask only when your last exchange with the controller has been spoken.
    mutating func step(_ f: Flight, now: Date = Date()) -> [Call] {
        switch phase {
        case .vectors, .missed: return vectors(f, now)
        case .cleared: return intercept(f, now)
        case .tower, .final: return landing(f, now)
        case .landed: return leaveRunway(f, now)
        case .taxiIn, .taxiOut: return taxi(f, now)
        case .holding, .takeoff, .airborne: return departure(f, now)
        case .done: return []
        }
    }

    // MARK: Vectors

    /// The final approach: miles before the threshold and miles right of the centreline, for a landing aircraft.
    struct Final {
        let map: LocalMap, course: Double, elevation: Double, length: Double
        init?(_ r: Airport.Runway) {
            guard let start = r.start else { return nil }
            let m = LocalMap(center: start)
            map = LocalMap(center: m.place(Point.toward(r.heading) * (r.displaced / 6076.1)))
            course = r.heading; elevation = r.elevation; length = (r.length - r.displaced) / 6076.1
        }
        func position(_ p: Point) -> (out: Double, right: Double) {
            let u = Point.toward(course), r = Point.toward(course + 90)
            return (-(p.x * u.x + p.y * u.y), p.x * r.x + p.y * r.y)
        }
        func point(out: Double, right: Double) -> Point { Point.toward(course) * -out + Point.toward(course + 90) * right }
        /// Height of a 3 degree glidepath.
        func glidepath(_ out: Double) -> Double { elevation + 50 + out * 318 }
    }

    /// Downwind, base and intercept on one side of the final.
    struct Pattern {
        var join: Double       // miles out where the final is joined
        let altitude: Double   // to keep until established
        let wide: Double       // downwind's distance from the final
    }
    static let gate = 6.0      // the approach gate: 1 mile outside a final approach fix 5 miles out
    private static let angle = 25.0

    private var side = 1.0                  // the pattern is right (1) or left (-1) of the final
    private var pattern = Pattern(join: 8, altitude: 3000, wide: 4)
    private var join = 8.0                  // moves out when there is height to lose
    private var toBase = false              // on the way to the downwind and base turn, not yet to the final
    private var outbound = false            // sent out again because it was too high or too close
    private var assignedHeading: Int?       // magnetic
    private var assignedAltitude: Double?
    private var assignedSpeed: Int?
    private var headingAt = Date.distantPast
    private var warnedAt = Date.distantPast
    private var altitudeAt = Date.distantPast
    private var climbing = 0
    private var tries = 0
    private var turnedBack = 0              // times it left the base leg without a clearance

    private static func turnRadius(_ knots: Double) -> Double {
        // 3 degrees a second, or a 25 degree bank if that is slower.
        let v = max(70, knots) / 3600
        return v / min(3 * .pi / 180, 9.81 / 1852 * tan(25 * .pi / 180) / v)
    }

    /// The better side, and a place to join the final that keeps the whole pattern above the ground.
    private static func plan(_ f: Flight, _ final: Final) -> (Double, Pattern)? {
        let fast = f.groundSpeed, first = fast < 130 ? 7.0 : fast < 190 ? 9.0 : 11.0
        let wide = min(8, 3 + 2 * turnRadius(min(fast, 250)))
        guard glidepathClear(final, from: first) else { return nil }
        let p = final.map.point(f.place)
        var best: (cost: Double, side: Double, pattern: Pattern)?
        for side in [1.0, -1.0] {
            for join in stride(from: first, through: 17, by: 1) {
                let start = final.point(out: join + 2 / tan(angle * .pi / 180), right: 2 * side)
                let corner = final.point(out: join + 4.3, right: wide * side)
                let highest = ((final.glidepath(join) - 200) / 100).rounded(.down) * 100
                let safe = max(Terrain.safeAltitude(final.map, from: start, to: final.point(out: join, right: 0), within: 2),
                               Terrain.safeAltitude(final.map, from: final.point(out: join, right: 0), to: final.point(out: gate, right: 0), within: 1) - 300)
                guard safe <= highest, glidepathClear(final, from: join) else { continue }
                let even = (highest / 500).rounded(.down) * 500
                let altitude = even >= safe && even >= final.elevation + 1500 ? even : highest
                let base = Terrain.safeAltitude(final.map, from: corner, to: start)
                let q = final.position(p)
                let onThisSide = q.right * side > 0 || q.out > join + 5
                let length = onThisSide && q.out > join + 2 ? (p - start).length : (p - corner).length + (corner - start).length
                let cost = length + join + max(0, base - altitude) / 250 + (onThisSide ? 0 : 2)
                if cost < best?.cost ?? .infinity { best = (cost, side, Pattern(join: join, altitude: altitude, wide: wide)) }
                break
            }
        }
        return best.map { ($0.side, $0.pattern) }
    }

    /// No ground near the glidepath from this many miles out.
    private static func glidepathClear(_ final: Final, from out: Double) -> Bool {
        stride(from: 3.5, through: max(3.5, out), by: 1).allSatisfy {
            Terrain.highest(at: final.map.place(final.point(out: $0, right: 0))) < final.glidepath($0) - ($0 < 5 ? 200 : 500)
        }
    }

    /// The magnetic heading, to the nearest 10 degrees, that makes this track over the ground.
    private func headingFor(track: Double, _ f: Flight) -> Int {
        var h = track
        if let w = f.wind, f.trueAirspeed > 50 {
            h += asin(max(-0.5, min(0.5, w.speed * 1.944 * sin((w.from - track) * .pi / 180) / f.trueAirspeed))) * 180 / .pi
        }
        let m = Int((Angle.normal(h + f.variation) / 10).rounded()) * 10 % 360
        return m == 0 ? 360 : m
    }
    /// The track over the ground a magnetic heading gives.
    private func trackFor(heading: Int, _ f: Flight) -> Double {
        let h = Double(heading) - f.variation
        guard let w = f.wind, f.trueAirspeed > 50 else { return Angle.normal(h) }
        return (Point.toward(h) * f.trueAirspeed - Point.toward(w.from) * (w.speed * 1.944)).bearing
    }

    private static func turning(_ f: Flight, to magnetic: Int) -> String {
        let d = Angle.turn(f.heading + f.variation, Double(magnetic))
        return abs(d) < 8 ? "fly heading \(heading(magnetic))" : "turn \(d > 0 ? "right" : "left") heading \(heading(magnetic))"
    }
    private static func altitude(_ f: Flight, _ a: Double) -> String {
        abs(a - f.altitude) <= 150 ? "maintain \(feet(a))" : "\(a > f.altitude ? "climb" : "descend") and maintain \(feet(a))"
    }

    /// Where a turn to a new track ends, after the seconds it takes to hear the call and start turning.
    private static func rollout(_ p: Point, _ f: Flight, to track: Double) -> Point {
        let r = turnRadius(f.groundSpeed), d = Angle.turn(f.track, track), s = d >= 0 ? 1.0 : -1.0
        let start = p + Point.toward(f.track) * (f.groundSpeed / 3600 * 9)
        return start + Point.toward(f.track + 90 * s) * r - Point.toward(track + 90 * s) * r
    }

    private mutating func vectors(_ f: Flight, _ now: Date) -> [Call] {
        guard let final = Final(runway) else { phase = .done; return [] }
        if f.onGround { self = enter(.landed, now); return [] }
        let p = final.map.point(f.place), at = final.position(p)

        if phase == .missed {   // straight ahead until clear of the runway and climbing away
            guard at.out < -final.length - 1, f.aboveGround > 700 else { return [] }
            self = enter(.vectors, now)
            assignedHeading = nil
            if let (s, pat) = Self.plan(f, final) { side = s; pattern = pat; join = pat.join }
        }
        if let low = tooLow(f, now) { return low }

        // Too far on the other side of the final for this pattern: use the other side.
        if at.right * side < -pattern.wide, at.out > -2, let (s, pat) = Self.plan(f, final) { side = s; pattern = pat; join = max(join, pat.join) }

        if checkedIn, let cleared = clearance(f, final, p, now) { return cleared }

        // Miles needed to get down, at 300 ft a mile: the pattern grows until it has them.
        let inbound = checkedIn && !toBase && assignedHeading != nil
        func length(_ join: Double) -> (Double, direct: Bool, Point) {
            let along = 2 / tan(Self.angle * .pi / 180)
            let start = final.point(out: join + along, right: 2 * side), corner = final.point(out: join + along, right: pattern.wide * side)
            let onto = final.course - Self.angle * side   // from the right of the final you turn in to the left
            let angle = abs(Angle.turn((start - p).bearing, onto)), far = (start - p).length
            // Once turned toward the final, stay with it unless it can no longer work.
            let direct = inbound ? far < 3 && at.out > Self.gate + 2 || angle <= 130 : angle <= 100 && far > Self.turnRadius(f.groundSpeed)
            return direct ? (far + along, true, start) : ((corner - p).length + (start - corner).length + along, false, corner)
        }
        let needed = max(0, f.altitude - pattern.altitude) / 300
        if length(join).0 < needed {
            join = stride(from: join, through: 24, by: 1).first { length($0).0 >= needed + 1 } ?? 24
        } else if toBase, !outbound {
            join = stride(from: pattern.join, through: join, by: 1).first { length($0).0 >= needed + 2 } ?? join
        }
        let (left, direct, target) = length(join)
        if direct { outbound = false }
        let turned = direct == toBase   // a new leg
        toBase = !direct
        if inbound, toBase { turnedBack += 1 }
        if turnedBack > 3 {   // the ground or the height left no way in
            phase = .done
            return tell("approach", ["resume own navigation"], now: now, note: "unable vectors to runway \(runway.end)")
        }

        // Heading: on a new leg, or when drifting off it.
        let wanted = headingFor(track: (target - p).bearing, f)
        var parts: [String] = [], off = 360.0
        if let h = assignedHeading { off = abs(Angle.turn(trackFor(heading: h, f), (target - p).bearing)) }
        let waited = now.timeIntervalSince(headingAt)
        if wanted != assignedHeading, off > 12 || off > 7 && turned, waited > 25 || turned, (target - p).length > (direct ? 2.5 : 1) || turned {
            parts.append(Self.turning(f, to: wanted))
            assignedHeading = wanted
        } else if let h = assignedHeading, notTurning(f, h), waited > 45 {
            parts.append(Self.turning(f, to: h))
        }
        if !parts.isEmpty { headingAt = now }

        // Altitude: down when it is time, but never below what is safe on this leg.
        let leg = target - p, ahead = p + leg * min(1, 30 / max(0.1, leg.length))
        let safe = Terrain.safeAltitude(final.map, from: p, to: ahead)
        let goal: Double
        if f.altitude < pattern.altitude - 150 {
            goal = max(safe, min(pattern.altitude, max((f.altitude / 100).rounded() * 100, final.elevation + 1500)))
        } else {
            // Until then, keep what you have.
            goal = left < needed + 10 ? max(safe, pattern.altitude) : max(safe, min(assignedAltitude ?? .infinity, (f.altitude / 100).rounded() * 100))
        }
        // In steps of 1,000 ft over high ground, so there isn't a new altitude for every hill.
        let step = goal > pattern.altitude + 100 && goal < f.altitude - 500 ? 1000.0 : 100
        let rounded = (goal / step).rounded(.up) * step
        let old = assignedAltitude ?? 0
        if assignedAltitude == nil || rounded <= old - 900 || rounded < old && rounded == pattern.altitude || safe > old + 100 {
            parts.append(Self.altitude(f, rounded))
            assignedAltitude = rounded
            altitudeAt = now
        } else if abs(f.altitude - old) > 400, abs(f.climb) < 200, now.timeIntervalSince(altitudeAt) > 50 {   // not heard, or forgotten
            parts.append(Self.altitude(f, old))
            altitudeAt = now
        }

        // Speed: 250 knots below 10,000 ft, and 210 close in.
        let limit = left < 12 ? 210 : 250
        if f.airspeed > Double(limit) + 12, f.altitude < 10500, limit < assignedSpeed ?? 999 {
            parts.append("reduce speed to \(limit) knots")
            assignedSpeed = limit
        }

        if !checkedIn {
            checkedIn = true
            let q = final.map.point(airport.place) - p
            let miles = Int(q.length.rounded()), where_ = Self.direction(Angle.normal(q.bearing + 180))
            let spot = miles < 2 ? "over the airport" : "\(miles) miles \(where_)"
            let again = tries > 0
            let call = ask("approach", again ? "missed approach runway \(runway.end), request vectors for another approach"
                : "\(spot), \(Self.feet(f.altitude)), request vectors \(approach.said) approach runway \(runway.end)")
            return [call] + tell("approach", parts, now: now, before: station("approach"),
                                 note: "radar contact\(miles < 2 ? " " : ", ")\(spot), expect vectors \(approach.said) approach runway \(runway.end)")
        }
        return parts.isEmpty ? [] : tell("approach", parts, now: now)
    }

    private func notTurning(_ f: Flight, _ magnetic: Int) -> Bool {
        let d = Angle.turn(f.heading + f.variation, Double(magnetic))
        return abs(d) > 20 && abs(f.bank) < 5
    }

    /// 2-1-6: a safety alert, when the ground is close and it isn't the runway.
    private mutating func tooLow(_ f: Flight, _ now: Date) -> [Call]? {
        guard checkedIn, f.aboveGround < 700, now.timeIntervalSince(warnedAt) > 30, now.timeIntervalSince(since) > 20 else { return nil }
        warnedAt = now
        let a = ((f.altitude - f.aboveGround + 1500) / 100).rounded(.up) * 100
        assignedAltitude = max(a, assignedAltitude ?? a)
        return tell("approach", ["climb and maintain \(Self.feet(assignedAltitude!))"], now: now, note: "low altitude alert, check your altitude immediately")
    }

    /// The approach clearance, once a turn now joins the final outside the gate at 30 degrees or less.
    private mutating func clearance(_ f: Flight, _ final: Final, _ p: Point, _ now: Date) -> [Call]? {
        guard !outbound else { return nil }
        let course = final.course, r = Self.turnRadius(f.groundSpeed)
        var best: (heading: Int, out: Double, score: Double)?
        for h in stride(from: 10, through: 360, by: 10) {
            let track = trackFor(heading: h, f), q = final.position(Self.rollout(p, f, to: track))
            let change = abs(Angle.turn(f.track, track))
            guard change <= 115 else { continue }
            let inward = Angle.turn(track, course) * side, away = q.right * side   // degrees toward the final; miles from it
            guard away < 4 && away > (change > 60 ? 0.5 : -0.4) else { continue }
            // Nearly on it already: a small cut, or none. Otherwise about 25 degrees.
            let ideal = away > 0.8 ? 25.0 : away > 0.3 ? 15 : 3
            guard inward <= 31, inward >= (away > 0.3 ? 8 : -6) else { continue }
            let out = away > 0.3 ? q.out - away / tan(inward * .pi / 180) : q.out - 1
            guard out >= ((away < 1.5 + r * 0.6) ? Self.gate : max(Self.gate, pattern.join - 1)), out <= 18 else { continue }
            let score = abs(inward - ideal)
            if score < best?.score ?? .infinity { best = (h, out, score) }
        }
        guard let best else { return nil }
        // Too high to be on the glidepath there: out again for more room.
        let there = f.altitude - (final.position(p).out - best.out) * 300
        if there > final.glidepath(best.out) + 600 {
            outbound = true; toBase = false
            join = min(24, max(join, best.out) + 2 + (there - final.glidepath(best.out)) / 600)
            return nil
        }
        // To keep until established: what was assigned, unless that is above the glidepath where it joins (5-9-1).
        let turned = Self.rollout(p, f, to: trackFor(heading: best.heading, f))
        let safe = max(Terrain.safeAltitude(final.map, from: p, to: turned, within: 2),
                       Terrain.safeAltitude(final.map, from: turned, to: final.point(out: best.out, right: 0), within: 2))
        let top = ((final.glidepath(best.out) - 100) / 100).rounded(.down) * 100
        guard safe <= top, Self.glidepathClear(final, from: best.out) else { return nil }
        let keep = min(max(min(assignedAltitude ?? pattern.altitude, pattern.altitude), safe), top)
        var parts = [Self.turning(f, to: best.heading), "maintain \(Self.feet(keep)) until established",
                     "cleared \(approach.said) approach runway \(runway.end)"]
        if f.airspeed > 185, best.out > 7 { parts.append("maintain 180 knots until 5 mile final"); assignedSpeed = 180 }
        assignedHeading = best.heading
        assignedAltitude = keep
        headingAt = now
        self = enter(.cleared, now)
        checkedIn = true
        return tell("approach", parts, now: now, note: "\(Int((final.position(p).out).rounded())) miles from the runway")
    }

    private mutating func intercept(_ f: Flight, _ now: Date) -> [Call] {
        guard let final = Final(runway) else { return [] }
        if f.onGround { self = enter(.landed, now); return [] }
        let at = final.position(final.map.point(f.place)), crossing = Angle.turn(f.track, final.course)
        if abs(at.right) < max(0.25, at.out * 0.035), abs(crossing) < 15, at.out > 0 {
            self = enter(.tower, now)
            return tell("approach", ["contact tower"], now: now)
        }
        if at.out < 3, abs(at.right) > 0.3 {
            return breakOff(f, final, now, note: "not established on the final approach course")
        }
        if at.right * side < -0.5, abs(crossing) > 15 || abs(at.right) > 1 {   // flew through it: join from the other side
            side = -side
            phase = .vectors
            if let c = clearance(f, final, final.map.point(f.place), now) {
                return [Call(text: c[0].text.replacingOccurrences(of: "\(callsign), ", with: "\(callsign), you've gone through the final approach course, "),
                             fromYou: false, position: "approach")] + c.dropFirst()
            }
            return breakOff(f, final, now, note: "you've gone through the final approach course")
        }
        if at.out > 3, let low = tooLow(f, now) { return low }
        if let h = assignedHeading, at.right * side > 0.5, notTurning(f, h), now.timeIntervalSince(headingAt) > 25 {
            headingAt = now
            return tell("approach", [Self.turning(f, to: h)], now: now)
        }
        return []
    }

    /// The approach isn't working out: back into the pattern.
    private mutating func breakOff(_ f: Flight, _ final: Final, _ now: Date, note: String) -> [Call] {
        let h = headingFor(track: final.course, f)
        let a = max(pattern.altitude, Terrain.safeAltitude(final.map, from: final.map.point(f.place), to: final.point(out: -4, right: 0)))
        phase = .vectors; since = now
        assignedHeading = h; assignedAltitude = a; headingAt = now
        toBase = false; outbound = false
        join = pattern.join
        return tell("approach", ["cancel approach clearance", Self.turning(f, to: h), Self.altitude(f, a)], now: now, note: note)
    }

    // MARK: Tower

    private mutating func landing(_ f: Flight, _ now: Date) -> [Call] {
        guard let final = Final(runway) else { return [] }
        if f.onGround { self = enter(.landed, now); return [] }
        let at = final.position(final.map.point(f.place))
        if phase == .tower {
            guard now.timeIntervalSince(since) > 6 else { return [] }   // changing frequency
            self = enter(.final, now)
            return [ask("tower", at.out > 1.5 ? "\(Int(at.out.rounded())) mile final, \(approach.said) approach runway \(runway.end)" : "short final runway \(runway.end)")]
                + tell("tower", ["runway \(runway.end)", "cleared to land"], now: now, before: station("tower"), note: windCheck(f))
        }
        climbing = f.climb > 400 && at.out < 5 && f.aboveGround > 100 ? climbing + 1 : 0
        guard climbing >= 4 || at.out < -final.length - 0.3 else { return [] }
        return goAround(f, now)
    }

    private mutating func goAround(_ f: Flight, _ now: Date) -> [Call] {
        guard let final = Final(runway) else { return [] }
        climbing = 0
        tries += 1
        self = enter(.missed, now)
        let a = max(pattern.altitude, Terrain.safeAltitude(final.map, from: final.map.point(f.place), to: final.point(out: -6, right: 0)))
        assignedAltitude = a; assignedSpeed = nil; toBase = false; outbound = false
        return [Call(text: "\(callsign), going around", fromYou: true, position: "tower")]
            + tell("tower", ["fly runway heading", "climb and maintain \(Self.feet(a))", "contact approach"], now: now, note: "roger")
    }

    private mutating func leaveRunway(_ f: Flight, _ now: Date) -> [Call] {
        if !f.onGround {   // a touch and go, or a bounce
            if f.aboveGround > 300 { self = enter(.final, now); climbing = 4 }
            return []
        }
        if !checkedIn {
            guard f.groundSpeed < 50 else { return [] }
            checkedIn = true
            return tell("tower", ["exit when able", "contact ground when clear of the runway"], now: now)
        }
        let map = LocalMap(center: airport.place), p = map.point(f.place)
        let off = airport.all.allSatisfy { r in
            guard let s = r.start else { return true }
            let a = map.point(s)
            return p.nearest(a, a + Point.toward(r.heading) * (r.length / 6076.1)).distance * 1852 > 45
        }
        // Clear of it; or stopped on it, as on a strip with no taxiway.
        guard off && f.groundSpeed < 40 || f.groundSpeed < 2 && now.timeIntervalSince(since) > 30 else { return [] }
        self = enter(.taxiIn, now)
        return []
    }

    // MARK: Ground

    private var route: TaxiMap.Route?
    private var crossed = 0
    private var strayed: Date?
    private var stopped: Date?

    private mutating func taxi(_ f: Flight, _ now: Date) -> [Call] {
        let leaving = phase == .taxiOut
        if !f.onGround {
            if f.aboveGround > 300 { self = enter(leaving ? .airborne : .done, now) }
            return []
        }
        stopped = f.groundSpeed < 2 ? stopped ?? now : nil
        let idle = stopped.map { now.timeIntervalSince($0) } ?? 0

        if !checkedIn {
            guard mapTried || now.timeIntervalSince(since) > 25 else { return [] }   // the taxiways are on their way
            checkedIn = true
            let request = leaving ? "ready to taxi, runway \(runway.end)"
                : self.request == .land ? "clear of runway \(runway.end), request taxi to parking" : "request taxi to parking"
            return [ask("ground", request)] + clearedToTaxi(f, now, before: station("ground"))
        }
        guard let map = taxiMap, let route else {   // no taxiways known: your own way
            if leaving { return idle > 4 && nearStart(f) ? ready(now) : rolling(f, now) }
            if f.parkingBrake && idle > 10 { phase = .done }
            return []
        }
        let p = map.map.point(f.place), at = route.progress(p), m = 1852.0

        // Off the route for a while: a new one from here.
        if at.off * m > 70, f.groundSpeed > 3 { strayed = strayed ?? now } else if at.off * m < 50 { strayed = nil }
        if let s = strayed, now.timeIntervalSince(s) > 6, now.timeIntervalSince(saidAt) > 15 {
            strayed = nil
            return clearedToTaxi(f, now, note: "revised taxi clearance")
        }
        if crossed < route.crossings.count {
            let next = route.crossings[crossed], last = crossed == route.crossings.count - 1
            let left = (next.holdAt - at.along) * m
            if leaving && last {
                if left < 60, idle > 3 { return ready(now) }
                return rolling(f, now)
            }
            if left < 130 {
                crossed += 1
                var parts = ["cross runway \(next.runway.end)"]
                if crossed < route.crossings.count, !(leaving && crossed == route.crossings.count - 1) {
                    parts.append("hold short of runway \(route.crossings[crossed].runway.end)")
                } else { parts.append("continue taxi") }
                return tell("ground", parts, now: now)
            }
        }
        if !leaving, (route.length - at.along) * m < 40 && idle > 3 || f.parkingBrake && idle > 15 { phase = .done }
        return []
    }

    private mutating func clearedToTaxi(_ f: Flight, _ now: Date, before: String? = nil, note: String? = nil) -> [Call] {
        let leaving = phase == .taxiOut
        crossed = 0
        var parts: [String], gate: String?
        route = nil
        if let map = taxiMap {
            let p = map.map.point(f.place)
            if leaving { route = map.toRunway(runway.end, from: p, heading: f.heading) }
            else if let r = map.toParking(from: p, heading: f.heading, stand: stand) { route = r.route; gate = r.stand }
        }
        if let r = route, !r.via.isEmpty {
            let via = "via " + r.via.joined(separator: ", ")
            parts = leaving ? ["runway \(runway.end)", "taxi " + via] : ["taxi to \(gate.map { "gate \($0)" } ?? "parking") " + via]
            let stops = leaving ? r.crossings.count - 1 : r.crossings.count   // the last one is the runway you leave from
            // At a runway already, such as the one just landed on: across it, without stopping.
            while crossed < stops, r.crossings[crossed].holdAt * 1852 < 30 {
                parts.append("cross runway \(r.crossings[crossed].runway.end)")
                crossed += 1
            }
            if crossed < stops { parts.append("hold short of runway \(r.crossings[crossed].runway.end)") }
        } else {
            parts = leaving ? ["taxi to runway \(runway.end) at your discretion", "hold short"] : ["taxi to parking at your discretion"]
        }
        return tell("ground", parts, now: now, before: before, note: note)
    }

    private func nearStart(_ f: Flight) -> Bool {
        guard let s = runway.start else { return true }
        return LocalMap(center: s).point(f.place).length * 1852 < 500
    }

    /// Took the runway without stopping: cleared as you go.
    private mutating func rolling(_ f: Flight, _ now: Date) -> [Call] {
        guard let s = runway.start else { return [] }
        let m = LocalMap(center: s), p = m.point(f.place)
        guard p.nearest(Point(x: 0, y: 0), Point.toward(runway.heading) * (runway.length / 6076.1)).distance * 1852 < 20,
              abs(Angle.turn(f.heading, runway.heading)) < 20 else { return [] }
        return ready(now)
    }

    private mutating func ready(_ now: Date) -> [Call] { self = enter(.holding, now); return [] }

    private mutating func departure(_ f: Flight, _ now: Date) -> [Call] {
        switch phase {
        case .holding:
            self = enter(.takeoff, now)
            return [ask("tower", "holding short runway \(runway.end), ready for departure")]
                + tell("tower", ["runway \(runway.end)", "cleared for takeoff"], now: now, note: windCheck(f))
        case .takeoff:
            guard !f.onGround, f.aboveGround > 500 else { return [] }
            self = enter(.airborne, now)
            return tell("tower", ["contact departure"], now: now)
        default:
            guard now.timeIntervalSince(since) > 6 else { return [] }
            phase = .done
            return [ask("departure", "passing \(Self.feet(f.altitude))")]
                + tell("departure", ["resume own navigation"], now: now, before: station("departure"), note: "radar contact")
        }
    }
}
