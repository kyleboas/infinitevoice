import Foundation

/// Runs the AI controller: takes your requests from the menu, feeds it where you are (GameLink)
/// and has its calls, and your side of them, spoken.
final class ControllerDesk: ObservableObject, @unchecked Sendable {
    static let shared = ControllerDesk()

    /// What the menu shows.
    struct Menu: Equatable {
        var connected = false        // the game says where you are
        var onGround = false
        var airport = "", airportName = ""   // the one picked, or else the one it takes you mean
        struct Choice: Hashable { let code: String, name: String }
        var choices: [Choice] = []   // others you could go to
        var callsign = ""            // "" until it is typed or learned
        var runways: [String] = []
        var bestRunway = ""
        var station = ""             // "Goose Bay Approach", while active
        var runway = ""              // the one in use, while active
        var request: Controller.Request?   // what you asked for, while active
        var asks: [Controller.Ask] = []    // what else you can ask for now
        var canChange = false        // another runway, approach or gate can still be asked for
        var active = false
        var instruction = ""         // the last one, to read again
        var problem = ""             // why it couldn't help, or stopped
    }
    @Published private(set) var menu = Menu()

    private let queue = DispatchQueue(label: "controller")
    private var timer: DispatchSourceTimer?
    private var controller: Controller?
    private var problem = ""
    private var waiting = 0                       // calls not spoken yet
    private var waitingSince = Date.distantPast
    private var lastFlight = Date.distantPast
    private var choices: [Menu.Choice] = [], choicesAt = Date.distantPast
    private let lock = NSLock()
    private var _active = false
    /// Talking to you now, so there is no Unicom traffic.
    var active: Bool { lock.withLock { _active } }

    /// Your callsign as it is said, typed or learned from the radio; "" until then.
    static var myCallsign: String { BannerReader.spokenCallsign ?? "" }
    /// Stands for a callsign not known yet. It is left out of what is said.
    private static let unknown = "\u{00A7}"
    private static var callsign: String { myCallsign.isEmpty ? unknown : myCallsign }
    static func spoken(_ text: String) -> String {
        guard text.contains(unknown) else { return text }
        let t = text.replacingOccurrences(of: " for " + unknown, with: "").components(separatedBy: ", ").filter { $0 != unknown }.joined(separator: ", ")
        return t.prefix(1).uppercased() + t.dropFirst()
    }

    // MARK: From the menu

    /// Brings the menu up to date. It is asked every second while the menu is open.
    func refresh(airport typed: String) { queue.async { self.publish(typed) } }

    func request(_ r: Controller.Request, airport typed: String, runway: String, approach: Controller.Approach, stand: String) {
        queue.async { [self] in
            problem = ""
            defer { publish(typed) }
            guard let f = GameLink.shared.flight else { problem = "Infinite Flight isn't answering"; return }
            if case .controller(let name) = GameLink.shared.radio { problem = "You're talking to \(name)"; return }
            guard let airport = airport(typed, f) else { problem = "No airport near you"; return }
            guard let way = airport.runway(runway) ?? airport.runway(for: f.wind) else { problem = "No runways known at \(airport.code)"; return }
            let (c, why) = Controller.start(r, f, airport: airport, runway: way, approach: approach, callsign: Self.callsign, stand: stand.isEmpty ? nil : stand)
            guard let c else { problem = why ?? ""; return }
            controller = c   // it speaks once anything still being said is over
            BannerReader.atcAccent = airport.accent
            NSLog("InfiniteVoice controller: started at %@, runway %@", airport.code, way.end)
            let id = airport.code
            Task {
                let map = await TaxiMap.load(airport)
                NSLog("InfiniteVoice controller: taxiways of %@ %@", id, map == nil ? "not available" : "loaded")
                self.queue.async { if self.controller?.airport.code == id { self.controller?.found(map) } }
            }
            lastFlight = Date()
            run()
        }
    }

    func sayAgain() { queue.async { [self] in if let c = controller, waiting == 0 { say(c.sayAgain()) } } }

    /// Something asked for on the way, such as to go around. Said at once.
    func ask(_ a: Controller.Ask) {
        queue.async { [self] in
            guard controller != nil, let f = GameLink.shared.flight else { return }
            say(controller!.ask(a, f))
        }
    }

    func stop() { queue.async { self.end("") } }

    // MARK: Working

    private func run() {
        lock.withLock { _active = true }
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 1)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func end(_ why: String) {
        guard controller != nil else { return }
        NSLog("InfiniteVoice controller: ended %@", why)
        controller = nil
        problem = why
        timer?.cancel()
        timer = nil
        lock.withLock { _active = false }
    }

    private func tick() {
        guard controller != nil else { return }
        guard BannerReader.shared.enabled else { return end("") }
        if case .controller(let name) = GameLink.shared.radio { return end("Stopped: you're talking to \(name)") }
        guard let f = GameLink.shared.flight else {
            if Date().timeIntervalSince(lastFlight) > 20 { end("Stopped: Infinite Flight isn't answering") }
            return
        }
        lastFlight = Date()
        // One exchange at a time. If the voices have stopped working, don't wait for them for ever.
        if waiting > 0, Date().timeIntervalSince(waitingSince) < 45 { return }
        waiting = 0
        controller!.callsign = Self.callsign   // it may have been learned since
        let calls = controller!.step(f)
        say(calls)
        if calls.isEmpty, controller?.phase == .done { end("") }
    }

    private func say(_ calls: [Controller.Call]) {
        guard let c = controller, !calls.isEmpty else { return }
        waiting += calls.count
        waitingSince = Date()
        for call in calls {
            let text = Self.spoken(call.text), station = "\(c.airport.name) \(call.position)".lowercased()
            BannerReader.shared.speaker.enqueue(
                BannerReader.phraseology(text), voice: call.fromYou ? BannerReader.myVoice : BannerReader.atcVoice(station),
                first: true, cockpit: call.fromYou ? BannerReader.cockpit(for: text) : .init()
            ) { [weak self] in self?.queue.async { self.map { $0.waiting = max(0, $0.waiting - 1) } } }
        }
    }

    /// The airport picked; or the one you're at, the one you're flying to, or the nearest. Just after
    /// takeoff on a longer flight it is the one you left, as the destination is too far for vectors.
    private func airport(_ typed: String, _ f: Flight) -> Airport? {
        let code = typed.trimmingCharacters(in: .whitespaces)
        if !code.isEmpty { return Airport.find(code) }
        if let c = controller { return c.airport }
        if f.onGround { return Airport.nearest(to: f.place, within: 5) }
        func away(_ a: Airport) -> Double { LocalMap(center: a.place).point(f.place).length }
        let to = Airport.find(f.destination)
        if let to, away(to) <= 100 { return to }
        if let from = Airport.find(f.departure), away(from) <= 50 { return from }
        return to ?? Airport.nearest(to: f.place, within: 50)
    }

    private func publish(_ typed: String) {
        var m = Menu(active: controller != nil, instruction: controller?.instruction ?? "", problem: problem)
        if let c = controller {
            m.station = "\(c.airport.name) \(c.lastPosition.capitalized)"
            m.runway = c.runway.end
            m.request = c.request
            m.canChange = [.vectors, .missed, .cleared, .taxiIn, .taxiOut].contains(c.phase)
            if let f = GameLink.shared.flight { m.asks = c.asks(f) }
        }
        if let f = GameLink.shared.flight {
            m.connected = true
            m.onGround = f.onGround
            m.callsign = Self.myCallsign
            if !f.onGround {
                if Date().timeIntervalSince(choicesAt) > 30 {
                    choicesAt = Date()
                    let planned = [f.destination, f.departure].compactMap { Airport.find($0) }
                        .filter { LocalMap(center: $0.place).point(f.place).length <= 100 }
                    var seen = Set<String>()
                    choices = (planned + Airport.near(f.place, within: 100, count: 8)).filter { seen.insert($0.code).inserted }
                        .map { .init(code: $0.code, name: $0.name) }
                }
                m.choices = choices
            }
            if let a = airport(typed, f) {
                m.airport = a.code; m.airportName = a.name
                m.runways = a.all.map(\.end)
                m.bestRunway = a.runway(for: f.wind)?.end ?? ""
            }
        }
        DispatchQueue.main.async { if self.menu != m { self.menu = m } }
    }
}
