import Carbon.HIToolbox
import Combine
import SwiftUI

/// The AI controller's window: a small panel that floats over the game, in full screen too, with the
/// last instruction and a numbered list of what you can ask for now. ⌃⌥A opens it ready for a number
/// key. Clicking a request leaves the keyboard with the game.
final class RadioPanel: NSObject, NSWindowDelegate {
    static let shared = RadioPanel()
    static let shortcut = "⌃⌥A"
    private static let openKey = "radioPanelOpen", placeKey = "radioPanelPlace"

    let model = RadioModel()
    private var panel: Panel?
    private var hotKey: EventHotKeyRef?
    private var timer: Timer?

    private var gameOpen: Bool {
        NSWorkspace.shared.runningApplications.contains { ($0.bundleIdentifier ?? "").hasPrefix("com.infiniteflight") }
    }
    private var wanted: Bool {
        get { UserDefaults.standard.bool(forKey: Self.openKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.openKey) }
    }

    func start() {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { RadioPanel.shared.toggle() }
            return noErr
        }, 1, &type, nil, nil)
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }

    /// Only while the game is open: the shortcut is taken, and a panel left open is back.
    private func tick() {
        let on = gameOpen && BannerReader.shared.enabled
        if on, hotKey == nil {
            RegisterEventHotKey(UInt32(kVK_ANSI_A), UInt32(controlKey | optionKey), EventHotKeyID(signature: 0x49564143, id: 1),
                                GetApplicationEventTarget(), 0, &hotKey)
        } else if !on, let k = hotKey { UnregisterEventHotKey(k); hotKey = nil }
        if on, wanted, panel?.isVisible != true { show(key: false) }
        if !on, panel?.isVisible == true { panel?.orderOut(nil) }
        if panel?.isVisible == true { model.refresh() }
    }

    /// The shortcut: open it, give it the keyboard, or close it.
    private func toggle() {
        if panel?.isVisible == true, panel?.isKeyWindow == true { close() } else { show(key: true) }
    }

    func open() { show(key: true) }

    func close() { wanted = false; panel?.orderOut(nil) }

    private func show(key: Bool) {
        wanted = true
        let p = panel ?? make()
        panel = p
        model.refresh()
        p.orderFrontRegardless()
        guard key else { return }
        p.makeKey()
        // Number keys choose a request, so no text field starts with the keyboard.
        DispatchQueue.main.async { p.makeFirstResponder(nil) }
    }

    /// A request was chosen with a number key: the keyboard goes back to the game.
    fileprivate func letGo() {
        guard let p = panel, p.isKeyWindow else { return }
        p.orderOut(nil)
        p.orderFrontRegardless()
    }

    private func make() -> Panel {
        let p = Panel(contentRect: NSRect(x: 0, y: 0, width: RadioView.width, height: 200),
                      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isMovableByWindowBackground = true
        p.becomesKeyOnlyIfNeeded = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.title = "AI controller"
        p.appearance = NSAppearance(named: .darkAqua)
        let view = FirstClickView(rootView: RadioView(model: model) { [weak p] size in
            guard let p, size.height > 0, p.frame.size != size else { return }
            // It grows and shrinks at the bottom, and stays on the screen.
            var f = NSRect(x: p.frame.minX, y: p.frame.maxY - size.height, width: size.width, height: size.height)
            if let s = p.screen?.visibleFrame, f.minY < s.minY { f.origin.y = s.minY }
            p.setFrame(f, display: true)
        })
        view.sizingOptions = []
        p.contentView = view
        // Where you left it, or the right side, clear of the game's banner at the top.
        let screen = NSScreen.main?.visibleFrame ?? .zero
        var top = NSPoint(x: screen.maxX - RadioView.width - 24, y: screen.maxY - 150)
        if let s = UserDefaults.standard.string(forKey: Self.placeKey) {
            let q = NSPointFromString(s)
            if NSScreen.screens.contains(where: { $0.frame.insetBy(dx: 20, dy: 20).contains(NSPoint(x: q.x + 60, y: q.y - 30)) }) { top = q }
        }
        p.setFrameTopLeftPoint(top)
        p.delegate = self
        return p
    }

    /// Back to the game: a callsign being typed is taken, and the next number key is a request again.
    func windowDidResignKey(_ n: Notification) {
        model.typingCallsign = false
        panel?.makeFirstResponder(nil)
    }

    func windowDidMove(_ n: Notification) {
        guard let f = panel?.frame else { return }
        UserDefaults.standard.set(NSStringFromPoint(NSPoint(x: f.minX, y: f.maxY)), forKey: Self.placeKey)
    }

    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { true }
        /// Keys no text field has taken.
        override func keyDown(with e: NSEvent) {
            if let n = e.charactersIgnoringModifiers.flatMap(Int.init), e.modifierFlags.isDisjoint(with: [.command, .control, .option]) {
                if RadioPanel.shared.model.choose(n) { RadioPanel.shared.letGo() }
            } else if e.keyCode == UInt16(kVK_Escape) { cancelOperation(nil) } else { super.keyDown(with: e) }
        }
        override func cancelOperation(_ sender: Any?) { RadioPanel.shared.letGo() }
    }

    /// A click counts at once, without first bringing the panel forward.
    private final class FirstClickView: NSHostingView<RadioView> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }
}

/// What the panel lists, shared by clicks and number keys.
final class RadioModel: ObservableObject {
    enum Command: Equatable { case request(Controller.Request), ask(Controller.Ask), change, back, sayAgain }
    struct Row: Equatable { let command: Command, title: String }

    private let desk = ControllerDesk.shared
    private var watching: AnyCancellable?
    @Published var menu = ControllerDesk.Menu()
    @Published var airport = "" { didSet { if airport != oldValue { runway = ""; refresh() } } }   // picked; empty = the one it suggests
    @Published var runway = ""      // empty = the best for the wind
    @Published var gate = ""
    @Published var callsign = ControllerDesk.myCallsign
    @Published var typingCallsign = false { didSet { if oldValue, !typingCallsign { saveCallsign() } } }
    @Published var approach = UserDefaults.standard.string(forKey: Controller.Approach.key).flatMap(Controller.Approach.init) ?? .ils {
        didSet { UserDefaults.standard.set(approach.rawValue, forKey: Controller.Approach.key) }
    }
    @Published private var changing = false

    init() {
        watching = desk.$menu.sink { [weak self] m in
            guard let self, self.menu != m else { return }
            if !m.canChange { self.changing = false }
            // A runway or gate chosen earlier doesn't carry over to another airport or the next request.
            if m.airport != self.menu.airport { self.runway = ""; self.gate = "" }
            if self.menu.active, !m.active { self.airport = ""; self.runway = "" }
            self.menu = m
            if m.connected, !self.typingCallsign { self.callsign = m.callsign }
        }
    }

    private func saveCallsign() {
        if callsign != ControllerDesk.myCallsign { BannerReader.typeCallsign(callsign) }
        callsign = ControllerDesk.myCallsign
        refresh()
    }

    func refresh() { desk.refresh(airport: airport) }

    /// The runway, approach and gate are there to choose.
    var choosing: Bool { menu.connected && (!menu.active || changing) }

    var rows: [Row] {
        let m = menu, way = runway.isEmpty ? m.bestRunway : runway
        guard m.connected else { return [] }
        let land = Row(command: .request(.land), title: "Vectors, \(approach.name) runway \(way)")
        let out = Row(command: .request(.taxiToRunway), title: "Taxi to runway \(way)")
        let park = Row(command: .request(.taxiToParking), title: gate.isEmpty ? "Taxi to parking" : "Taxi to gate \(gate)")
        if !m.active { return way.isEmpty ? [] : m.onGround ? [out, park] : [land] }
        if changing {
            return [m.request == .land && !m.onGround ? [land] : [out, park], [Row(command: .back, title: "Back")]].flatMap { $0 }
        }
        var r: [Row] = []
        for a in m.asks where a != .cancel {
            r.append(Row(command: .ask(a), title: Self.title(a)))
        }
        if !m.instruction.isEmpty { r.append(Row(command: .sayAgain, title: "Say again")) }
        if m.canChange { r.append(Row(command: .change, title: m.onGround ? "Change runway or parking" : "Change runway or approach")) }
        if m.asks.contains(.cancel) { r.append(Row(command: .ask(.cancel), title: Self.title(.cancel))) }
        return r
    }

    private static func title(_ a: Controller.Ask) -> String {
        switch a {
        case .goAround: "Going around"
        case .newVectors: "New vectors for another approach"
        case .newRoute: "New taxi route"
        case .ready: "Ready for departure"
        case .cancel: "Cancel request"
        }
    }

    /// The request with this number. True when something was sent.
    func choose(_ n: Int) -> Bool {
        let r = rows
        guard r.indices.contains(n - 1) else { return false }
        send(r[n - 1].command)
        return r[n - 1].command != .change && r[n - 1].command != .back
    }

    func send(_ c: Command) {
        if typingCallsign { saveCallsign() }
        switch c {
        case .request(let q):
            desk.request(q, airport: airport, runway: runway, approach: approach, stand: gate.trimmingCharacters(in: .whitespaces))
            changing = false
        case .ask(let a): desk.ask(a)
        case .sayAgain: desk.sayAgain()
        case .change: runway = menu.runway; changing = true
        case .back: changing = false
        }
        refresh()
    }
}

struct RadioView: View {
    static let width = 300.0
    @ObservedObject var model: RadioModel
    var fit: (CGSize) -> Void = { _ in }
    @FocusState private var typingCallsign: Bool

    var body: some View {
        let m = model.menu
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(m.active ? m.station : "AI controller").font(.headline).lineLimit(1)
                Spacer()
                if m.active { Text("Runway \(m.runway)").font(.callout).foregroundStyle(.secondary) }
                Button { RadioPanel.shared.close() } label: { Image(systemName: "xmark").font(.caption.bold()).frame(width: 20, height: 20).contentShape(Rectangle()) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help("Close (\(RadioPanel.shortcut) opens it again)").accessibilityLabel("Close")
            }
            if m.active {
                Text(m.instruction.isEmpty ? "Calling…" : m.instruction)
                    .font(.title3.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            } else if !m.connected {
                Text("Start a flight, with Infinite Flight Connect on in the game's settings.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if model.choosing { choices(m) }
            if !m.problem.isEmpty {
                Text(m.problem).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if !model.rows.isEmpty {
                VStack(spacing: 6) {
                    ForEach(Array(model.rows.enumerated()), id: \.offset) { i, row in
                        Button { model.send(row.command) } label: {
                            HStack(spacing: 10) {
                                Text("\(i + 1)").font(.callout.monospacedDigit()).foregroundStyle(.secondary).frame(width: 12)
                                Text(row.title).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                        }
                        .buttonStyle(RowStyle())
                    }
                }
            }
            if m.onGround, model.choosing {
                Text("Taxiways © OpenStreetMap contributors").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: Self.width, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(white: 0.11).opacity(0.94), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.12)))
        .background(GeometryReader { g in Color.clear.onChange(of: g.size, initial: true) { _, s in DispatchQueue.main.async { fit(s) } } })
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder private func choices(_ m: ControllerDesk.Menu) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
            GridRow {
                Text("Callsign")
                TextField("Type your callsign", text: $model.callsign)
                    .focused($typingCallsign)
                    .onChange(of: typingCallsign) { _, on in if model.typingCallsign != on { model.typingCallsign = on } }
                    .onChange(of: model.typingCallsign) { _, on in if !on { typingCallsign = false } }
                    .onSubmit { RadioPanel.shared.letGo() }
            }
            if !m.active {
                GridRow {
                    Text("Airport")
                    if m.onGround {
                        Text("\(m.airport) \(m.airportName)").lineLimit(1)
                    } else {
                        Picker("Airport", selection: $model.airport) {
                            Text("\(m.airport) \(m.airportName)").tag(model.airport.isEmpty ? "" : m.airport)
                            ForEach(m.choices.filter { $0.code != m.airport }, id: \.self) { Text("\($0.code) \($0.name)").tag($0.code) }
                        }
                        .labelsHidden()
                    }
                }
            }
            GridRow {
                Text("Runway")
                Picker("Runway", selection: $model.runway) {
                    Text(m.bestRunway.isEmpty ? "Best for the wind" : "\(m.bestRunway), best for the wind").tag("")
                    ForEach(m.runways, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
            }
            if m.onGround {
                GridRow { Text("Gate"); TextField("Nearest parking", text: $model.gate) }
            } else {
                GridRow {
                    Text("Approach")
                    Picker("Approach", selection: $model.approach) {
                        ForEach(Controller.Approach.allCases, id: \.self) { Text($0.name).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden()
                }
            }
        }
        .textFieldStyle(.roundedBorder)
    }

    private struct RowStyle: ButtonStyle {
        @State private var over = false
        func makeBody(configuration c: Configuration) -> some View {
            c.label
                .padding(.horizontal, 10).frame(height: 32)
                .background(.white.opacity(c.isPressed ? 0.28 : over ? 0.18 : 0.10), in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
                .onHover { over = $0 }
        }
    }
}
