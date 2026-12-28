import Foundation

/// Infinite Flight's calls are picked from menus, so their wording is known: a call is a station
/// or callsign, plus fixed phrases with a runway, heading, altitude or frequency filled in.
/// A misread word ("dearcd to iand") is put back to the command word it must have been.
/// Words that are already command words, and all numbers, are never touched, so the meaning of
/// an instruction can't change.
enum CallWording {
    /// "Tum left heaaling 210" → "Turn left heading 210"; "Speedblrd 12, Heathrow Towor" →
    /// "Speedbird 12, Heathrow Tower".
    static func corrected(_ text: String) -> String {
        var parts = text.components(separatedBy: ", ")
        for i in parts.indices {
            var words = parts[i].components(separatedBy: " ")
            let name = i < 2 || i == parts.count - 1 ? isName(words, first: i == 0) : false
            var inStation = false   // "contact Heathrow Tower on 118.5": the station is a name
            for w in words.indices {
                let word = Word(words[w])
                let plain = word.core.lowercased()
                if name || inStation {
                    words[w] = word.with(correctedName(word.core, last: w == words.count - 1 || inStation))
                    if stations.contains(Word(words[w]).core.lowercased()) { inStation = false }
                } else {
                    let before = w > 0 ? Word(words[w - 1]).core.lowercased() : nil
                    let after = w + 1 < words.count ? Word(words[w + 1]).core.lowercased() : nil
                    words[w] = word.with(correctedWord(word.core, before: before, after: after))
                }
                if !name, ["contact", "monitor"].contains(Word(words[w]).core.lowercased()) || ["contact", "monitor"].contains(plain) { inStation = true }
                if ["on", "when"].contains(plain) || word.core.contains(where: \.isNumber) { inStation = false }
            }
            parts[i] = words.joined(separator: " ")
        }
        return parts.joined(separator: ", ")
    }

    /// Remembers the names in a call that was spoken, so a later misread of one can be put right.
    static func learn(_ text: String) {
        let parts = text.components(separatedBy: ", ")
        lock.withLock {
            for (i, part) in parts.enumerated() where i < 2 || i == parts.count - 1 {
                let words = part.components(separatedBy: " ")
                guard isName(words, first: i == 0) else { continue }
                for w in words.map({ Word($0).core.lowercased() }) where w.count >= 4 && w.allSatisfy(\.isLetter) { heard[w, default: 0] += 1 }
            }
            if heard.count > 500 { heard = heard.filter { $0.value > 2 } }
        }
    }

    // MARK: The wording

    /// Every kind of call, from the game's menus for each facility (Jan Polet's lists of the
    /// Infinite Flight ATC commands, helpathand.nl) and the calls themselves. # is a number.
    private static let phrases = """
    request taxi to the active runway
    requesting taxi to active runway # with information
    request taxi to parking
    ready to taxi
    taxiing to runway # at
    taxiing to parking
    taxi to runway # via taxiway
    taxi to parking via
    taxi to gate stand ramp
    hold short of runway #
    holding short of runway #
    continue taxi at your discretion
    continue taxi at pilot's discretion
    expect progressive taxi instructions
    turn left next taxiway
    turn right next taxiway
    turn left on taxiway
    continue straight ahead
    make a 180
    follow aircraft ahead
    follow the aircraft ahead of you
    already cleared to cross
    request pushback
    requesting pushback
    pushback approved
    pushback at your discretion
    pushback and startup approved
    pushback approved tail to the north east south west
    tail to the northeast northwest southeast southwest
    expect runway # for departure
    request to cross runway #
    request runway crossing
    requesting runway crossing
    cross runway #
    crossing runway #
    crossing all runways
    cleared to cross runway # and expedite
    give way to aircraft exiting the runway
    give way to the aircraft on your left
    give way to the aircraft on your right
    giving way to the aircraft ahead
    hold position
    holding position
    please wait for clearance before crossing runways
    wait for clearance before crossing the runway
    please wait for clearance before takeoff
    please wait for clearance before landing
    you are not cleared on the runway
    that is not a taxiway
    please do not taxi through the grass
    please don't cut in line
    please maintain a safe distance
    please check your runway
    please expedite
    please amend your flight plan with a departure procedure
    please file a flight plan before taxi
    no intersection departures
    no pattern work
    no more pattern work please land or divert
    the pattern is full
    no light aircraft allowed
    aircraft too large for this airport
    your aircraft is too large for the airport
    the airport is full
    event in progress
    request departure
    requesting departure
    ready for departure at runway #
    ready for takeoff
    holding short of runway # ready for departure
    request immediate takeoff
    requesting takeoff clearance when first in line
    in sequence
    number # for departure
    you are number # for departure
    departing straight out
    departing to the north east south west
    departing runway #
    departing to the northeast northwest southeast southwest
    taking off runway #
    remaining in the pattern
    staying in the pattern
    cleared for takeoff runway #
    cleared for immediate takeoff
    cancel takeoff clearance
    takeoff clearance cancelled
    line up and wait runway #
    lining up and waiting runway #
    back taxi on runway #
    backtaxi runway #
    after departure
    after takeoff
    straight out departure approved
    left turn approved
    right turn approved
    turn in any direction approved
    make left traffic
    make right traffic
    making left traffic
    exit runway when able
    exiting runway #
    exit the runway to the left
    exit the runway to the right
    please exit the runway
    clear of runway #
    clear of all runways
    contact ground when off the runway
    expedite traffic on final
    expedite traffic on base
    expedite traffic is on short final
    traffic is on final
    traffic is holding in position
    inbound for landing
    inbound on the visual approach
    inbound on the ILS runway #
    inbound on the GPS runway #
    inbound with touch and go
    # miles north of the airport
    # nautical miles northeast northwest southeast southwest of the field at # feet
    inbound for touch and go
    inbound for full stop landing
    announce go around
    going around
    go around
    go around and fly runway heading
    executing missed approach
    announcing missed approach
    request runway change
    request transition through the airspace
    requesting transition to the north east south west
    transition approved at or above # feet
    transition approved at or below
    transitioning through the airspace
    cleared to land runway #
    number # cleared to land runway #
    cleared for the option runway #
    already cleared to land
    number # traffic to follow is on right downwind
    number # traffic to follow is on left downwind
    traffic to follow is on right base
    traffic to follow is on left base
    traffic to follow is on final
    traffic to follow is an aircraft on crosswind
    enter right downwind runway #
    enter left downwind runway #
    enter right base
    enter left base
    enter straight in runway #
    turn base
    turning base
    turning final
    turn crosswind
    turn downwind
    extend downwind
    extend upwind
    i'll call your base
    i will call your base turn
    extending downwind
    continue inbound
    descend to pattern altitude
    descend to pattern altitude and
    cancel landing clearance
    landing clearance cancelled
    make a left 360
    make a right 360
    make left 360
    make right 360
    make one 360 in any direction
    on right downwind runway # for full stop
    on left downwind runway # touch and go
    on right base runway #
    on left base runway #
    on final runway # full stop
    on short final long final
    # mile final runway #
    on crosswind upwind
    landing runway #
    overflying the field midfield
    left the runway
    any traffic please advise
    traffic advisories
    request approach
    request ILS approach runway #
    requesting ILS approach
    requesting GPS approach
    requesting visual approach
    request radar vectors
    requesting radar vectors to
    requesting vectors
    request flight following
    requesting flight following to
    requesting flight following flying VFR
    request altitude change
    requesting altitude change to # feet
    requesting # feet
    requesting flight level
    request frequency change
    requesting frequency change
    frequency change approved
    check in IFR
    checking in with you at # feet
    with you at flight level
    with you passing # for
    level at # feet
    climbing to # feet
    descending to # feet
    climbing through # descending through # feet
    airport in sight
    report airport in sight
    reporting airport in sight
    field in sight
    traffic in sight
    looking for traffic
    negative contact
    radar contact
    radar contact # miles from
    radar services terminated
    radar service terminated
    no radar contact
    squawk VFR
    turn left heading #
    turn right heading #
    turn left heading # climb and maintain # feet
    turn right heading # descend and maintain # feet
    turning left heading #
    turning right heading #
    left heading # right heading #
    fly heading #
    fly runway heading
    flying runway heading
    fly present heading
    fly direct to
    climb and maintain # feet
    climb via the departure
    descend and maintain # feet
    descend via the arrival
    climb and maintain flight level
    maintain # feet
    maintain # until established on the localizer
    maintain # until established
    maintaining # feet
    maintain visual separation
    you are # miles from
    intercept the localizer
    cleared ILS runway # approach
    cleared GPS runway # approach
    cleared visual runway # approach
    cleared visual approach runway #
    cleared for the approach
    cleared ILS approach
    cleared for the visual approach
    expect ILS runway # approach
    expect GPS approach runway #
    expect visual approach runway #
    expect radar vectors
    expect vectors
    expect vectors for the approach
    expecting ILS approach
    continue as filed
    proceed as filed
    proceed direct to
    proceed on course
    resume own navigation
    resuming own navigation
    maintain speed # knots
    maintain # knots or greater
    maintain # knots or below
    maintain # knots until # mile final
    maintain mach
    reduce speed to # knots
    reducing speed
    increase speed to
    speed at your discretion
    resume normal speed
    maintain present speed
    maintain slowest practical speed
    maintain best forward speed
    adjust speed to follow traffic ahead
    adjusting speed to follow
    altitude at your discretion
    please expedite altitude change
    expedite climb descent through
    traffic alert check altitude immediately
    traffic alert
    traffic # o'clock # miles
    hold at present position left turns
    hold at present position right turns
    holding at present position with left turns
    published hold as published
    expect further clearance
    contact on
    contact tower on
    contact approach on
    contact departure center ground on
    switching to
    monitor unicom
    switch to unicom frequency
    please contact me on this frequency
    you are on guard
    service advisory
    please return to frequency
    please stay on frequency
    please stay on this frequency
    remain on this frequency
    say intentions
    please state your intentions
    say approach request
    say altitude heading speed
    say again
    please avoid sending duplicate messages
    please avoid sending duplicate frequency change requests
    frequency is busy please be patient
    frequency busy
    altitude requests are not needed
    flight following request is not required
    please add an arrival to your flight plan
    please do not follow your flight plan
    expect deviation from your flight plan
    expect deviations
    follow your flight plan
    wrong runway
    unable at this time
    unable due to traffic
    unable request denied
    unable please divert to another airport
    you are outside of my airspace
    outside of coverage area
    outside airspace
    entry denied
    remain clear of the airspace
    leaving the airspace
    entering the airspace
    entering controlled airspace
    stand by
    standby
    roger
    wilco
    copy
    affirmative negative
    correction stand by
    correction
    disregard last message
    disregard my last message
    thank you
    thank you good day
    thanks good night
    have a good day
    have a good flight
    good morning good afternoon good evening
    you're welcome
    welcome to
    i'm sorry
    sorry for the delay
    attention all aircraft
    attention all aircraft this facility is closed
    this facility is now closed
    this facility will be closing in # minutes
    closing in # minutes
    closing in one minute
    only ILS approaches are available
    expect delays
    expect delays due to heavy traffic
    please check ATIS
    please check the ATIS before contacting
    check the ATIS for runways in use
    controller change
    controller change in progress
    runway change
    runway change in progress
    airport restrictions apply
    notify airport restrictions
    restrictions in effect
    airport ATIS information
    information is now current
    advise on initial contact you have information
    wind # at # gusting
    wind calm variable
    winds calm
    visibility # miles
    visibility greater than # kilometers
    sky clear few scattered broken overcast clouds at # feet
    ceiling
    temperature # dew point # altimeter #
    temperature dewpoint
    altimeter QNH hectopascals
    landing and departing runway #
    landing runways departing runways
    departing runways in use
    arrivals departures
    remarks learn your controller
    straight out departures only
    no intersection departures allowed
    heavy super
    zulu
    """

    private static let phraseWords = phrases.split(separator: "\n").map { $0.split(separator: " ").map(String.init).filter { $0 != "#" } }
    /// Lower-case word → how it is written ("ils" → "ILS").
    private static let known: [String: String] = Dictionary(phraseWords.joined().map { ($0.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
    /// Words that follow each other in a call: "cleared to", "to land".
    private static let pairs = Set(phraseWords.flatMap { p in zip(p, p.dropFirst()).map { $0.lowercased() + " " + $1.lowercased() } })
    /// The same pairs run together: "clearedto".
    private static let joined = Dictionary(pairs.filter { $0.count >= 6 }.map { (shape($0.filter { $0 != " " }), $0) }, uniquingKeysWith: { a, _ in a })
    private static let shapes = Dictionary(grouping: known.keys, by: shape)
    static let stations: Set<String> = ["ground", "tower", "approach", "departure", "center", "centre", "unicom", "traffic",
                                        "clearance", "delivery", "atis", "radio", "control"]

    private static let lock = NSLock()
    /// Letters-only words from stations and airlines in earlier calls, and how often each was heard.
    nonisolated(unsafe) private static var heard: [String: Int] = [:]

    // MARK: One word

    /// A word without the punctuation around it.
    private struct Word {
        let head: String, core: String, tail: String
        init(_ s: String) {
            let marks = CharacterSet(charactersIn: ".,;:!?()[]\"'")
            let start = s.unicodeScalars.firstIndex { !marks.contains($0) } ?? s.endIndex
            let end = s.unicodeScalars.lastIndex { !marks.contains($0) }.map { s.unicodeScalars.index(after: $0) } ?? start
            head = String(s[..<start]); core = String(s[start..<end]); tail = String(s[end...])
        }
        func with(_ c: String) -> String { head + c + tail }
    }

    private static func correctedWord(_ word: String, before: String?, after: String?) -> String {
        let w = word.lowercased()
        guard w.count >= 3, known[w] == nil,
              word.first?.isUppercase != true || !Airports.known(w) && !isAirline(w) else { return word }
        // Codes and numbers stay: KLAX, 28L, N123AB, FL350, 4,000ft. A word has lower-case letters.
        let lower = word.filter(\.isLowercase).count
        guard lower >= 2, lower * 2 >= word.count, word.first?.isNumber == false || lower >= 4, !word.contains(where: { ".-/".contains($0) }),
              word.range(of: #"^[\d,]+(ft|kts|kt|nm)$"#, options: .regularExpression) == nil else { return word }
        // Letters that look alike on screen: "tum" is "turn", "c1eared" is "cleared".
        if let same = shapes[shape(w)] { return write(best(same, before, after) ?? same[0], like: word) }
        // Two words run together: "clearedto".
        if let two = joined[shape(w)] {
            let ab = two.split(separator: " ").map(String.init)
            return write(ab[0], like: word) + " " + (known[ab[1]] ?? ab[1])
        }
        // Otherwise the nearest command word. A capitalised word may be a place we don't
        // know, unless no name could look like that ("RunvRy").
        let capital = word.first!.isUppercase
        let allowed = w.count < 4 ? 0 : capital ? (w.count >= 5 && garbled(word) ? 2 : w.count >= 6 ? 1 : 0) : w.count <= 5 ? 1 : w.count <= 8 ? 2 : 3
        guard allowed > 0 else { return word }
        var nearest: [String] = [], distance = allowed + 1
        for k in known.keys where k.count >= 4 && abs(k.count - w.count) <= allowed {
            let d = min(edits(w, k), edits(shape(w), shape(k)))
            if d < distance { nearest = [k]; distance = d } else if d == distance, d <= allowed { nearest.append(k) }
        }
        // Several as near: only the one that fits the words around it.
        guard let pick = nearest.count == 1 ? nearest[0] : best(nearest, before, after) else { return word }
        return write(pick, like: word)
    }

    /// A word of a callsign or station. Only names are known here, and only a clear winner counts.
    private static func correctedName(_ word: String, last: Bool) -> String {
        let w = word.lowercased()
        guard w.count >= 5, word.contains(where: \.isLowercase), !word.contains("-"), word.first?.isLetter == true, w.filter(\.isNumber).allSatisfy({ "018".contains($0) }),
              !stations.contains(w), !isAirline(w), !["heavy", "super"].contains(w) else { return word }
        let allowed = w.count >= 8 || garbled(word) ? 2 : 1
        if last, let s = stations.first(where: { $0.count >= 5 && (shape($0) == shape(w) || edits($0, shape(w)) <= (garbled(word) ? 2 : 1)) }) { return s.capitalized }
        if ["heavy", "super"].contains(where: { shape($0) == shape(w) }) { return shape(w) == shape("heavy") ? "Heavy" : "Super" }
        let mine = lock.withLock { heard[w] ?? 0 }
        let candidates = lock.withLock { heard.filter { $0.value >= 3 && $0.value > 3 * mine }.keys.map { $0 } }
        let near = Set(candidates + (Airports.known(w) ? [] : Array(Accents.words)))
            .filter { $0.count >= 5 && abs($0.count - w.count) <= allowed && (shape($0) == shape(w) || edits($0, shape(w)) <= allowed && edits($0, w) <= allowed + 1) }
        guard near.count == 1, let n = near.first else { return word }
        return n.prefix(1).uppercased() + n.dropFirst()
    }

    /// No word is written like this: a capital or a digit after a small letter ("RunvRy", "cl8ared").
    private static func garbled(_ w: String) -> Bool { w.range(of: #"[a-z][A-Z0-9]"#, options: .regularExpression) != nil && !isAirline(w.lowercased()) }

    private static func isAirline(_ w: String) -> Bool { Accents.words.contains(w) }

    /// Is this part of a call a callsign ("Delta 2325 Heavy") or a station ("Heathrow Tower")?
    private static func isName(_ words: [String], first: Bool) -> Bool {
        guard (1...6).contains(words.count), let start = words.first.map({ Word($0).core }), start.first?.isUppercase == true || start.first?.isNumber == true else { return false }
        if first { return true }
        let w = start.lowercased()
        if known[w] != nil && !stations.contains(Word(words.last!).core.lowercased()) || shapes[shape(w)] != nil { return false }
        if known.keys.contains(where: { $0.count >= 5 && edits($0, w) <= 1 }), !isAirline(w) { return false }
        let last = Word(words.last!).core.lowercased()
        if ["contact", "monitor", "switch", "expect", "request", "cleared"].contains(w) { return false }
        return stations.contains { $0.count >= 5 && edits($0, last) <= (garbled(Word(words.last!).core) ? 2 : 1) } || last == "atis"
            || words.count <= 4 && words.contains { $0.contains(where: \.isNumber) }
    }

    private static func best(_ words: [String], _ before: String?, _ after: String?) -> String? {
        let scored = words.map { w in (w, (before.map { pairs.contains($0 + " " + w) } == true ? 1 : 0) + (after.map { pairs.contains(w + " " + $0) } == true ? 1 : 0)) }
        guard let top = scored.map(\.1).max(), top > 0 else { return nil }
        let winners = scored.filter { $0.1 == top }
        return winners.count == 1 ? winners[0].0 : nil
    }

    private static func write(_ w: String, like original: String) -> String {
        let k = known[w] ?? w
        return original.first?.isUppercase == true ? k.prefix(1).uppercased() + k.dropFirst() : k
    }

    /// The same for words that look the same on screen.
    private static func shape(_ w: String) -> String {
        var s = String(w.lowercased().map { ["0": "o", "1": "l", "i": "l", "|": "l", "!": "l", "5": "s", "8": "e"][$0] ?? $0 })
        for (a, b) in [("rn", "m"), ("vv", "w"), ("cl", "d")] { s = s.replacingOccurrences(of: a, with: b) }
        return s
    }

    private static func edits(_ a: String, _ b: String) -> Int {
        let x = Array(a), y = Array(b)
        guard !x.isEmpty, !y.isEmpty else { return max(x.count, y.count) }
        var prev = Array(0...y.count)
        for i in 1...x.count {
            var cur = [i]
            for j in 1...y.count { cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))) }
            prev = cur
        }
        return prev[y.count]
    }
}
