import Foundation

/// Made-up aircraft on Unicom, where there is no controller and often no one else. Each one flies
/// a plausible arrival, departure or circuit and reports it in Infinite Flight's own wording, on
/// the runway the real pilots are using. They are only heard: nothing is added to the game.
///
/// Real calls come first. A made-up aircraft waits for a runway a real pilot has called, goes
/// around if it was already on base or final, and stays quiet while real pilots keep the
/// frequency busy. Used only on BannerReader's queue.
struct UnicomTraffic {
    /// The choices in the menu.
    enum Level: String, CaseIterable {
        case off, light, busy
        var name: String {
            switch self {
            case .off: "Off"
            case .light: "Light"
            case .busy: "Busy"
            }
        }
        static let key = "unicomTraffic"
        static var chosen: Level { UserDefaults.standard.string(forKey: key).flatMap(Level.init) ?? .off }

        var mostPlanes: Int { self == .busy ? 4 : 2 }
        var newPlaneEvery: ClosedRange<Double> { self == .busy ? 25...70 : 90...210 }
    }

    struct Call { let text: String; let voice: String; let cockpit: RadioSound.Cockpit }

    /// What an aircraft says next.
    enum Report { case inbound, downwind, base, final, clear, crosswind, goAround, taxi, departing }

    struct Plane {
        let callsign: String
        let voice: String
        let airliner: Bool     // flies straight in and never stays in the circuit
        let runway: String
        var next: Report
        var at: Date           // when it is said
        var circuits = 0       // touch and goes still to fly
        var landing = false    // has called base or final and not yet left the runway
        var extended = false   // has said it is extending downwind
    }

    private(set) var tunedTo: String?   // the airport's code, when the game tells us (GameLink)
    private(set) var station: String?   // "Toronto City Traffic", as the game writes it
    private(set) var runway: String?
    private(set) var planes: [Plane] = []
    private var side = "left"
    private var airliners = false       // a real flight number was heard here, so the airport takes jets
    private var lastReal = Date.distantPast
    private var realCalls: [Date] = []
    private var runwayBusyUntil = Date.distantPast
    private var nextPlane = Date.distantPast
    private var early = 0               // aircraft still to come quickly after tuning in
    private var nextCall = Date.distantPast

    /// Without GameLink nothing says you left the frequency, so it goes quiet this long after the last real call.
    static let forgetAfter: TimeInterval = 15 * 60

    mutating func stop() { self = UnicomTraffic() }

    /// You tuned to this airport's Unicom: there is traffic from the start, without waiting for a real call.
    mutating func tune(to code: String, _ airport: Airport?, wind: GameLink.Wind?, now: Date = Date()) {
        self = UnicomTraffic()
        tunedTo = code
        guard let airport else { return }   // not in the table: real calls tell us the rest
        station = airport.name + " Traffic"
        runway = airport.runway(for: wind)?.end
        airliners = airport.airlines
        early = 2
        nextPlane = now + .random(in: 3...7)
    }

    /// A real call, from you or another pilot.
    mutating func heard(_ text: String, now: Date = Date()) {
        let name = text.prefix { $0 != "," }.trimmingCharacters(in: .whitespaces)
        guard ["traffic", "unicom"].contains(name.split(separator: " ").last?.lowercased() ?? ""), name.contains(" ") else {
            // A controller or another station: you are no longer on Unicom.
            // (When the game tells us what you are tuned to, that decides instead.)
            if tunedTo == nil, BannerReader.facility(in: text) != nil { stop() }
            return
        }
        if tunedTo == nil, let old = station, !BannerReader.sameFacility(name.lowercased(), old.lowercased()) { stop() }
        station = name
        lastReal = now
        realCalls = realCalls.filter { now.timeIntervalSince($0) < 120 } + [now]
        if !BannerReader.cockpit(for: text).propeller { airliners = true }
        if let m = text.firstMatch(of: #/(?i)\b(left|right) (?:downwind|base|traffic|crosswind)\b/#) { side = m.output.1.lowercased() }

        if text.firstMatch(of: #/(?i)\bcross/#) == nil,
           let m = text.firstMatch(of: #/(?i)\brunway (\d{1,2})([LRC])?\b/#), let n = Int(m.output.1), (1...36).contains(n) {
            let new = String(m.output.1) + (m.output.2.map { $0.uppercased() } ?? "")
            if let old = runway, old.filter(\.isNumber) != new.filter(\.isNumber) { planes = [] }   // the other way round now
            if runway == nil { nextPlane = now + .random(in: 8...20) }
            runway = new
        }
        if text.firstMatch(of: #/(?i)\bclear of\b/#) != nil {
            runwayBusyUntil = now
        } else if text.firstMatch(of: #/(?i)\b(departing|taking off|lining up|final|(left|right) base)\b/#) != nil {
            runwayBusyUntil = now + 80
            for i in planes.indices where planes[i].landing {
                planes[i].next = .goAround
                planes[i].at = now + .random(in: 5...9)
            }
        }
    }

    /// The next made-up call, if one is due. Ask only when nothing else is being said.
    mutating func due(_ level: Level, now: Date = Date()) -> Call? {
        guard level != .off else { planes = []; return nil }
        guard let station, let runway else { return nil }
        guard tunedTo != nil || now.timeIntervalSince(lastReal) < Self.forgetAfter else { stop(); return nil }
        guard now >= nextCall, now.timeIntervalSince(lastReal) > 4 else { return nil }

        if now >= nextPlane {
            // The first two come quickly, as if they were there before you tuned in.
            early -= 1
            nextPlane = now + .random(in: early > 0 ? 15...30 : level.newPlaneEvery)
            realCalls.removeAll { now.timeIntervalSince($0) >= 120 }
            if planes.count < level.mostPlanes, realCalls.count < 6 { planes.append(newPlane(runway, now)) }
        }
        for i in planes.indices.sorted(by: { planes[$0].at < planes[$1].at }) where planes[i].at <= now {
            guard let said = report(i, now) else { continue }
            let p = planes[i]
            let ground = said.hasPrefix("taxiing") || said.hasPrefix("clear of")
            if p.at == .distantFuture { planes.remove(at: i) }
            nextCall = now + .random(in: 6...14)
            return Call(text: "\(station), \(p.callsign), \(said)", voice: p.voice,
                        cockpit: .init(propeller: !p.airliner, ground: ground))
        }
        return nil
    }

    /// What plane `i` says now, moving it on to its next report (distantFuture = it has gone).
    /// nil when it has to wait for the runway.
    private mutating func report(_ i: Int, _ now: Date) -> String? {
        var p = planes[i]
        defer { planes[i] = p }
        let rwy = "runway \(p.runway)", landing = p.circuits > 0 ? "touch and go" : "full stop"
        let free = now >= runwayBusyUntil && !planes.indices.contains { $0 != i && planes[$0].landing }
        func then(_ next: Report, _ wait: ClosedRange<Double>) { p.next = next; p.at = now + .random(in: wait) }

        switch p.next {
        case .inbound:
            then(p.airliner ? .final : .downwind, p.airliner ? 110...170 : 90...150)
            let miles = p.airliner ? Int.random(in: 10...15) : Int.random(in: 5...10)
            return "\(miles) miles \(Self.direction()) of the airport, inbound for landing, \(rwy)"
        case .downwind:
            then(.base, 45...70)
            return "on \(side) downwind, \(rwy), \(landing)"
        case .base:
            guard free else {
                p.at = now + 12
                if p.extended { return nil }
                p.extended = true
                return "extending \(side) downwind, \(rwy)"
            }
            p.landing = true; p.extended = false
            then(.final, 22...32)
            return "on \(side) base, \(rwy), \(landing)"
        case .final:
            guard p.landing || free else { p.at = now + 12; return nil }
            p.landing = true
            if p.circuits > 0 { then(.crosswind, 55...75) } else { then(.clear, p.airliner ? 90...120 : 50...70) }
            return p.airliner ? "on \(Int.random(in: 4...6)) mile final, \(rwy), full stop" : "on final, \(rwy), \(landing)"
        case .clear:
            p.landing = false
            p.at = .distantFuture
            return "clear of \(rwy), taxiing to parking"
        case .crosswind:
            p.landing = false
            p.circuits = max(0, p.circuits - 1)
            then(.downwind, 30...45)
            return "on \(side) crosswind, \(rwy), remaining in the pattern"
        case .goAround:
            p.landing = false
            then(p.airliner ? .final : .downwind, p.airliner ? 240...300 : 60...80)
            return "going around, \(rwy)"
        case .taxi:
            then(.departing, 80...160)
            return "taxiing to \(rwy)"
        case .departing:
            guard free else { p.at = now + 12; return nil }
            runwayBusyUntil = now + 50
            if p.circuits > 0 {
                then(.crosswind, 55...75)
                p.circuits += 1   // the crosswind after takeoff is not a touch and go
                return "departing \(rwy), remaining in the pattern"
            }
            p.at = .distantFuture
            return "departing \(rwy), to the \(Self.direction())"
        }
    }

    private func newPlane(_ runway: String, _ now: Date) -> Plane {
        let accent = BannerReader.atcAccent.flatMap { $0.isEmpty ? nil : $0 } ?? "american"
        let airliner = airliners && Double.random(in: 0..<1) < 0.6
        var callsign: String
        repeat { callsign = Self.callsign(accent, airliner: airliner) } while isTaken(callsign)
        // Never your voice or a controller's, and no two of these aircraft alike while there are enough.
        let reserved = Set(BannerReader.atcVoices() + [BannerReader.myVoice]), used = Set(planes.map(\.voice))
        let all = InfiniteVoices.all.map(\.speaker).filter { !reserved.contains($0) }
        let group = all.filter { $0.hasPrefix(accent + "_") }
        let voice = group.filter { !used.contains($0) }.randomElement() ?? group.randomElement() ?? all.randomElement()!
        // The first may already be in the circuit, as if you had just tuned in.
        let start: Report = Bool.random() ? .taxi : airliner || Bool.random() ? .inbound : .downwind
        let circuits = airliner || Bool.random() ? 0 : Int.random(in: 1...3)
        return Plane(callsign: callsign, voice: voice, airliner: airliner, runway: runway, next: start, at: now, circuits: circuits)
    }

    private func isTaken(_ callsign: String) -> Bool {
        guard let c = BannerReader.callsign(callsign) else { return true }
        return (planes.compactMap { BannerReader.callsign($0.callsign) } + [BannerReader.myCallsign].compactMap { $0 })
            .contains { CallsignVoices.sameCallsign($0, c) }
    }

    private static func direction() -> String {
        ["north", "northeast", "east", "southeast", "south", "southwest", "west", "northwest"].randomElement()!
    }

    /// Registration prefix (and how many letters follow), and airlines, of the country you're in.
    private static let fleets: [String: (prefix: String, letters: Int, airlines: [String])] = [
        "canadian": ("C-G", 3, ["Air Canada", "WestJet", "Jazz", "Porter"]),
        "british": ("G-", 4, ["Speedbird", "Easy", "Channex"]),
        "welsh": ("G-", 4, ["Speedbird", "Easy"]),
        "scottish": ("G-", 4, ["Loganair", "Speedbird", "Easy"]),
        "irish": ("EI-", 3, ["Shamrock", "Ryanair"]),
        "australian": ("VH-", 3, ["Qantas", "Jetstar", "Velocity"]),
        "new_zealand": ("ZK-", 3, ["New Zealand"]),
        "south_african": ("ZS-", 3, ["Springbok", "Airlink", "Safair"]),
        "german": ("D-E", 3, ["Lufthansa", "Condor", "Eurowings"]),
        "french": ("F-G", 3, ["Airfrans"]),
        "dutch": ("PH-", 3, ["KLM", "Transavia"]),
        "spanish": ("EC-", 3, ["Iberia", "Vueling"]),
        "italian": ("I-", 4, ["Itarrow", "Neos"]),
        "swedish": ("SE-", 3, ["Scandinavian", "Norwegian", "Finnair"]),
        "japanese": ("JA", 0, ["Japan Air", "All Nippon"]),
        "indian": ("VT-", 3, ["Air India", "Indigo"]),
        "arab": ("HZ-", 3, ["Emirates", "Saudia", "Etihad"]),
        "brazilian": ("PT-", 3, ["Azul", "Gol"]),
        "mexican": ("XB-", 3, ["Aeromexico", "Volaris"]),
    ]

    static func callsign(_ accent: String, airliner: Bool) -> String {
        func letters(_ n: Int) -> String { String((0..<n).map { _ in "ABCDEFGHJKLMNPQRSTUVWXYZ".randomElement()! }) }
        let fleet = fleets[accent]
        if airliner {
            let names = fleet?.airlines ?? ["Delta", "United", "American", "Southwest", "JetBlue"]
            return "\(names.randomElement()!) \(Int.random(in: 101...2899))"
        }
        guard let fleet else { return "N\(Int.random(in: 101...999))\(letters(2))" }
        return fleet.letters == 0 ? "\(fleet.prefix)\(Int.random(in: 2100...4399))" : fleet.prefix + letters(fleet.letters)
    }
}
