import AVFoundation
import CoreML
import Foundation
import ScreenCaptureKit
import Vision
import os

/// Reads the message banner Infinite Flight shows at the top of its window and speaks each
/// new message with an AI voice. Nothing touches the game: it only captures the top strip
/// of the game's window (Screen Recording permission) and reads the text with Apple's
/// on-device text recognition. With the game's ATC volume at zero, only our voices are heard.
final class BannerReader: @unchecked Sendable {
    static let shared = BannerReader()
    private let log = Logger(subsystem: "com.kyleboas.qwenvoice", category: "banner")
    private let queue = DispatchQueue(label: "banner")
    private var timer: DispatchSourceTimer?
    private var busy = false
    private(set) var status = "Off" {
        didSet { if status != oldValue { NSLog("InfiniteVoice banner: %@", status) } }
    }
    let speaker = BannerSpeaker()

    static let enabledKey = "bannerReaderEnabled"
    static let myCallsignKey = "bannerLearnedCallsign"
    static let myVoiceKey = "bannerMyVoice"
    static var myVoice: String { UserDefaults.standard.string(forKey: myVoiceKey) ?? InfiniteVoices.all[1].speaker }

    var enabled: Bool { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }

    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            NSLog("InfiniteVoice banner: reader started (enabled=%d)", enabled ? 1 : 0)
            if enabled { reader.load() }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 1, repeating: .milliseconds(150))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
        }
    }

    private func tick() {
        guard enabled, !busy else { return }
        busy = true
        Task {
            let text = await readBanner()
            queue.async { [self] in
                busy = false
                handle(text)
                addTraffic()
            }
        }
    }

    private var traffic = UnicomTraffic()
    private var lastWindow = Date.distantPast   // when the game's window was last there to read

    /// On Unicom, fills the silence with made-up aircraft if that is switched on in the menu.
    private func addTraffic() {
        guard status.hasPrefix("Reading") else {
            if Date().timeIntervalSince(lastWindow) > 60 { traffic.stop() }   // the game was closed
            return
        }
        lastWindow = Date()
        _ = GameLink.shared.radio   // keeps the link open, to know whose calls are yours
        guard UnicomTraffic.Level.chosen != .off, !ControllerDesk.shared.active else { traffic.stop(); return }
        switch GameLink.shared.radio {
        case .unicom(let code) where code != traffic.tunedTo:
            let airport = Airport.find(code)
            traffic.tune(to: code, airport, wind: GameLink.shared.wind)
            if let airport, let name = traffic.station {
                Self.atcAccent = airport.accent
                frequency = name.lowercased()
                speaker.switchFrequency(to: frequency)
            }
            NSLog("InfiniteVoice unicom: tuned to %@, runway %@", code, traffic.runway ?? "not known yet")
        case .controller, .other: traffic.stop(); return
        case .unicom, .unknown: break   // unknown: go by the calls in the banner
        }
        guard speaker.idle, let call = traffic.due(.chosen) else { return }
        speaker.enqueue(Self.phraseology(call.text), voice: call.voice, frequency: frequency, cockpit: call.cockpit)
    }

    // The message on screen: its best read so far, how many reads agreed, whether it is queued.
    private var current = ""
    private var agreeing = 0
    private var queued = false
    private var currentYellow = false   // shown in yellow: a call addressed to you
    private var lastYellow = false      // whether the latest read was yellow
    private var lastRadioAt = Date.distantPast
    private var recent: [(text: String, at: Date)] = []   // calls already queued, to skip re-reads of them

    /// Each message is caught from its first read, so a banner that fades quickly is not lost.
    /// Later reads of the same banner replace it with a fuller read; it is queued once two reads
    /// agree, or as soon as the banner changes or clears. Queued messages wait until spoken.
    private func handle(_ text: String?) {
        guard let text else { return }
        guard Self.looksLikeRadioCall(text) else {
            // Banner gone (or only cockpit/menu text showing): queue what was read; forget it
            // once no radio call has been seen for 2 s, so a repeat of it later is spoken again.
            commit()
            if text.isEmpty || Date().timeIntervalSince(lastRadioAt) > 2 { current = ""; agreeing = 0; queued = false }
            return
        }
        lastRadioAt = Date()
        if !current.isEmpty, Self.sameMessage(text, current) {
            if Self.similar(text, current) { agreeing += 1 } else { agreeing = 1 }
            if text.count >= current.count, !queued { current = text }
            currentYellow = currentYellow || lastYellow
            if agreeing >= 2 { commit() }
        } else {
            commit()
            current = text; agreeing = 1; queued = false; currentYellow = lastYellow
            // A call to or from you: read the banner again straight away instead of half a
            // second later, so it is confirmed and spoken as soon as possible.
            if currentYellow || Self.involvesMe(text) { readNow = true }
        }
        if !queued { prepareCurrent() }
    }

    /// Start making the voice from the first read, while the second read confirms it. If the
    /// text turns out different, commit() queues the right text and this one is thrown away.
    private func prepareCurrent() {
        // The first call on a new frequency can change the controller's accent; a re-read of a
        // call already spoken is not spoken again.
        if let f = Self.facility(in: current), !Self.sameFacility(f, frequency) { return }
        if recent.contains(where: { Date().timeIntervalSince($0.at) <= 10 && Self.roughlySame($0.text, current) }) { return }
        speaker.prepare(Self.phraseology(current), voice: Self.voice(for: current, keep: false))
    }

    /// Set to read the banner on the next tick (every 150 ms) even if the picture hasn't changed.
    private var readNow = false

    /// Your callsign, learned from yellow calls (Infinite Flight's colour for calls to you) and from
    /// your own calls (see isMine), and remembered, so your first call of the next flight is known too if you keep the callsign.
    static var myCallsign: String? { UserDefaults.standard.string(forKey: myCallsignKey) }
    nonisolated(unsafe) private static var learnedThisRun = false
    nonisolated(unsafe) private static var candidate: String?

    /// The first yellow call since the app opened sets your callsign. After that a different one
    /// needs two yellow calls in a row, so one false yellow can't make another pilot "you".
    /// sure: from a yellow call. Otherwise it only replaces another callsign when heard twice.
    static func learnCallsign(_ c: String, sure: Bool = true) {
        // What you typed is better than a read that is one letter off.
        if let t = typedCallsign, let mine = myCallsign, spokenCallsign == t, CallsignVoices.sameCallsign(c, mine) { candidate = nil; return }
        if learnedThisRun || !sure, let mine = myCallsign {
            if CallsignVoices.sameCallsign(c, mine) { candidate = nil; return }
            guard let seen = candidate, CallsignVoices.sameCallsign(c, seen) else { candidate = c; return }
        }
        candidate = nil
        learnedThisRun = true
        UserDefaults.standard.set(c, forKey: myCallsignKey)
    }

    /// As you typed it in the AI controller's window: "Air Canada 70 Heavy".
    private(set) static var typedCallsign: String? {
        get { UserDefaults.standard.string(forKey: "bannerTypedCallsign") }
        set { UserDefaults.standard.set(newValue, forKey: "bannerTypedCallsign") }
    }

    /// Your callsign as you typed it. It holds until two calls in a row show another one (one call
    /// after the app is opened again). Empty forgets it.
    static func typeCallsign(_ text: String) {
        // A comma would split the call it is said in.
        var t = text.replacingOccurrences(of: ",", with: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if !t.contains(" "), t.contains(where: \.isNumber) || t.contains("-") { t = t.uppercased() }
        let key = callsign(t) ?? t.uppercased().filter { $0.isLetter || $0.isNumber }
        candidate = nil
        learnedThisRun = !key.isEmpty
        typedCallsign = key.isEmpty ? nil : t
        UserDefaults.standard.set(key.isEmpty ? nil : key, forKey: myCallsignKey)
    }

    /// Your callsign as it is said; nil until it is typed or heard.
    static var spokenCallsign: String? {
        guard let mine = myCallsign else { return nil }
        if let t = typedCallsign, (callsign(t) ?? t.uppercased().filter { $0.isLetter || $0.isNumber }) == mine { return t }
        return Accents.written(mine)
    }

    /// The callsign of a pilot's call that must be your own: none of the aircraft around you has it,
    /// or one close enough to be the same misread. The game gives everyone's callsign but yours.
    static func isMine(_ text: String, among n: GameLink.Neighbours?) -> String? {
        guard let n, n.complete, let who = pilotSpeaking(in: text), let c = callsign(who), c.contains(where: \.isNumber) else { return nil }
        let digits = c.filter(\.isNumber)
        return n.callsigns.contains { o in
            let k = callsign(o) ?? o.uppercased().filter { $0.isLetter || $0.isNumber }
            return CallsignVoices.sameCallsign(k, c) || k.filter(\.isNumber) == digits || abs(k.count - c.count) <= 2 && Self.changes(k, c) <= 2
        } ? nil : c
    }

    /// Letters to add, drop or swap to make one the other.
    private static func changes(_ a: String, _ b: String) -> Int {
        let b = Array(b)
        var row = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var last = row[0]
            row[0] = i + 1
            for j in b.indices { (last, row[j + 1]) = (row[j + 1], min(row[j + 1] + 1, row[j] + 1, last + (x == b[j] ? 0 : 1))) }
        }
        return row[b.count]
    }

    /// The callsign a call is from or to: "Heathrow Ground, Speedbird 12, …" (pilot calling),
    /// "Speedbird 12, Heathrow Ground, …" (controller calling), "…, Speedbird 12" (readback).
    static func callsignIn(_ text: String) -> String? {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 2 else { return nil }
        if facility(in: parts[0] + ",") != nil || facilityWords.contains(where: { parts[0].lowercased().hasSuffix($0) }) {
            return callsign(parts[1])
        }
        if isSignOff(parts[0]), let c = callsign(parts[0]) { return c }
        return isSignOff(parts.last!) ? callsign(parts.last!) : nil
    }

    /// A call you made or one made to you.
    static func involvesMe(_ text: String) -> Bool {
        guard let mine = myCallsign, let c = callsignIn(text) else { return false }
        return CallsignVoices.sameCallsign(c, mine)
    }

    private func commit() {
        guard !queued, !current.isEmpty else { return }
        queued = true
        if currentYellow { if let c = Self.callsignIn(current) { Self.learnCallsign(c) } }
        else if let c = Self.isMine(current, among: GameLink.shared.neighbours) { Self.learnCallsign(c, sure: false) }
        let priority = currentYellow || Self.involvesMe(current)
        // The same call read again within a few seconds (the banner blinked, a noisy read like
        // "tum left heaaling", or the "Turn Left Heading 030, N123AB" echo) is not a new call.
        recent.removeAll { Date().timeIntervalSince($0.at) > 10 }
        if let i = recent.firstIndex(where: { Self.roughlySame($0.text, current) }) {
            recent[i].at = Date()
            speaker.discardPrepared()
            return
        }
        recent.append((current, Date()))
        // A call naming a different facility means you changed frequency: calls still waiting
        // from the old one are dropped. The facility's airport sets the controller's accent.
        if let f = Self.facility(in: current) {
            if !Self.sameFacility(f, frequency) {
                frequency = f
                speaker.switchFrequency(to: f)
            }
            // Looked up on every call, so a misread airport name is put right by the next one.
            if let a = Airports.accent(forFacility: f) { Self.atcAccent = a }
        }
        CallWording.learn(current)
        traffic.heard(current)
        let spoken = Self.phraseology(current)
        let id = history.add(current)
        speaker.enqueue(spoken, voice: Self.voice(for: current), frequency: frequency, first: priority,
                        cockpit: Self.cockpit(for: current)) { [history] in history.spoken(id) }
    }

    /// The frequency being heard, as the facility the latest calls name ("heathrow ground").
    private var frequency = "" { didSet { Self.atcFacility = frequency } }
    /// The same, for atcVoice().
    nonisolated(unsafe) private static var atcFacility = ""
    /// Accent of the airport you're talking to ("british" at EGLL); "" = a country we have no voice for.
    nonisolated(unsafe) static var atcAccent: String?

    /// "heathrow tower" and "london heathrow tower" (or a misread "heathrow towor") are one frequency;
    /// "heathrow ground" and "heathrow tower" are not.
    static func sameFacility(_ a: String, _ b: String) -> Bool {
        if a.isEmpty || b.isEmpty { return a == b }
        if similar(a, b) { return true }
        let x = a.split(separator: " "), y = b.split(separator: " ")
        guard x.last == y.last else { return false }
        let (short, long) = x.count <= y.count ? (Set(x.dropLast()), Set(y.dropLast())) : (Set(y.dropLast()), Set(x.dropLast()))
        return short.isSubset(of: long)
    }

    private static let notFacility: Set<String> = ["contact", "monitor", "switch", "call", "on", "to", "with", "your", "the"]

    /// "Heathrow Ground" in "Heathrow Ground, Speedbird 12, ready to taxi" (a pilot calling) or
    /// "Speedbird 12, Heathrow Ground, taxi to…" (the controller). Only the first two parts are
    /// looked at, so "contact Heathrow Tower 118.5" later in a call does not count.
    /// ATIS ("London Heathrow airport, ATIS information Alpha…") gives "london heathrow airport atis".
    static func facility(in text: String) -> String? {
        let parts = text.split(separator: ",").prefix(2).map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.count == 2, parts[1].lowercased().hasPrefix("atis") { return parts[0].lowercased() + " atis" }
        for part in parts {
            let words = part.lowercased().split(separator: " ").map(String.init)
            guard words.count >= 2, words.count <= 5, let last = words.last, facilityWords.contains(last),
                  !notFacility.contains(words[0]), !words.contains(where: { $0.contains(where: \.isNumber) }) else { continue }
            return words.joined(separator: " ")
        }
        return nil
    }

    let history = BannerHistory()

    /// Same words in the same order, allowing text-recognition slips.
    static func roughlySame(_ a: String, _ b: String) -> Bool {
        func words(_ s: String) -> [String] {
            s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        }
        let x = words(a), y = words(b)
        // Different numbers (heading 030 / 170, 230 knots / 210) make it a different call.
        if x.filter({ $0.allSatisfy(\.isNumber) }) != y.filter({ $0.allSatisfy(\.isNumber) }) { return false }
        // Word order counts: "Pushback approved, tail to the north, Delta 2325" is the pilot's
        // readback of "Delta 2325, pushback approved, tail to the north", a call of its own.
        return close(x.joined(separator: " "), y.joined(separator: " "))
    }

    private static func close(_ a: String, _ b: String) -> Bool {
        let x = Array(a), y = Array(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        var prev = Array(0...y.count), cur = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            cur[0] = i
            for j in 1...y.count { cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1)) }
            swap(&prev, &cur)
        }
        return Double(prev[y.count]) <= Double(max(x.count, y.count)) * 0.2
    }

    /// Infinite Flight's radio calls are sentences split by commas ("Toronto City Traffic,
    /// N123AB, taxiing to Runway 26"). Cockpit labels, map lists and menus are not: they are
    /// mostly capitals with no commas (VNAV, AP/YD, CLOSE KBGM), so they are never spoken.
    static func looksLikeRadioCall(_ text: String) -> Bool {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard parts.count >= 2, text.split(separator: " ").count >= 3 else { return false }
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        let lower = letters.filter { CharacterSet.lowercaseLetters.contains($0) }
        guard letters.count >= 8, Double(lower.count) >= Double(letters.count) * 0.3 else { return false }
        // Only Latin letters: text recognition turns some cockpit glyphs into Cyrillic (АР).
        guard !text.unicodeScalars.contains(where: { $0.value >= 0x0400 && $0.value <= 0x04FF }) else { return false }
        // Every call names an aircraft or a facility. Printed text inside the cockpit (the
        // "Utility Category: no acrobatic maneuvers, including spins…" placard) names neither.
        return namesSomeone(text)
    }

    private static let notNames: Set<String> = ["runway", "heading", "gate", "taxiway", "stand", "temperature", "wind",
        "visibility", "point", "information", "level", "altimeter", "squawk", "time", "at", "of", "and", "maintain",
        "climb", "descend", "to", "speed", "final", "miles", "mile", "flight", "parking", "spot", "via", "approach",
        "departure", "center", "until", "on", "in", "is", "for", "with", "than", "within", "by", "below", "above",
        "behind", "after", "number"]

    /// A callsign (Delta 2225, JetBlue 104, CX 831, N123AB, OK-KRAL), a facility (Kennedy Ground,
    /// Toronto City Traffic) or a broadcast ("Attention all aircraft", ATIS).
    static func namesSomeone(_ t: String) -> Bool {
        if t.firstMatch(of: #/(?i)attention all aircraft|\bATIS\b/#) != nil { return true }
        if t.firstMatch(of: #/\b(Traffic|Ground|Tower|Approach|Departure|Center|Centre|Clearance|Delivery|Unicom|UNICOM)\b/#) != nil { return true }
        if t.firstMatch(of: #/\b(N\d{1,5}[A-Z]{0,2}|[A-Z0-9]{1,2}-[A-Z0-9]{3,5})\b/#) != nil { return true }
        if t.firstMatch(of: #/^[A-Z0-9]{2} [A-Z]{2,4},/#) != nil { return true }
        if t.firstMatch(of: #/\b[A-Z][A-Z0-9][ -]?\d{1,4}[A-Z]{0,2}\b/#) != nil, t.firstMatch(of: #/\b(FL|RA)\s?\d/#) == nil { return true }
        for m in t.matches(of: #/\b([A-Za-z][A-Za-z]+)[ -]\d{1,5}[A-Z]{0,2}\b/#) where !notNames.contains(m.output.1.lowercased()) { return true }
        return false
    }

    /// Same banner if the reads are nearly equal, or one is a partial read of the other
    /// (sliding in or fading out): most of the shorter read's words appear in the longer.
    static func sameMessage(_ a: String, _ b: String) -> Bool {
        if similar(a, b) { return true }
        let words = { (s: String) in s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init) }
        let (x, y) = a.count <= b.count ? (words(a), Set(words(b))) : (words(b), Set(words(a)))
        guard x.count >= 2 else { return false }
        return Double(x.filter(y.contains).count) >= Double(x.count) * 0.7
    }

    /// True when two reads are the same message (at most ~8% of characters differ).
    static func similar(_ a: String, _ b: String) -> Bool {
        if a.isEmpty || b.isEmpty { return false }
        if a == b { return true }
        let x = Array(a.lowercased()), y = Array(b.lowercased())
        var prev = Array(0...y.count), cur = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            cur[0] = i
            for j in 1...max(1, y.count) where y.count > 0 {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return Double(prev[y.count]) <= max(2, Double(max(x.count, y.count)) * 0.08)
    }

    // MARK: Capture + text recognition

    // One continuous capture of just the banner strip. macOS sends a frame only when the strip
    // changes, at most 6 a second; one-off window screenshots several times a second slowed
    // the voices about threefold.
    private var stream: SCStream?
    private var streamWindow: CGWindowID = 0
    private var streamSize: CGSize = .zero
    private var lastWindowCheck = Date.distantPast
    private let strip = StripOutput()
    private var readSeq = 0
    private var lastThumb: [UInt8]?
    private var lastText = ""
    private var lastOCR = Date.distantPast

    /// nil = game window not found (don't change state); "" = banner empty.
    private func readBanner() async -> String? {
        if stream == nil || !strip.running || Date().timeIntervalSince(lastWindowCheck) > 2 {
            lastWindowCheck = Date()
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                guard let win = content.windows
                    .filter({ ($0.owningApplication?.bundleIdentifier ?? "").hasPrefix("com.infiniteflight") && $0.frame.height > 200 })
                    .max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
                else {
                    await stopStream()
                    status = "Waiting for Infinite Flight"
                    return nil
                }
                if stream == nil || !strip.running || win.windowID != streamWindow || win.frame.size != streamSize {
                    await stopStream()
                    try await startStream(win)
                }
            } catch {
                NSLog("InfiniteVoice banner capture error: %@", String(describing: error))
                status = "Needs Screen Recording permission (System Settings → Privacy & Security)"
                log.error("banner capture failed: \(error.localizedDescription, privacy: .public)")
                await stopStream()
                return nil
            }
        }
        status = "Reading Infinite Flight's banner"
        // nil = no fresh read this tick. A message counts as read once two separate reads agree, so a
        // still banner is read again after half a second (the stream sends no frames while nothing moves).
        let due = Date().timeIntervalSince(lastOCR) >= 0.5 || readNow
        readNow = false
        guard let (buf, seq) = strip.latest(), seq != readSeq || due else { return nil }
        readSeq = seq
        // Skip reading text only if the strip really looks the same, and never for more than a second
        // (one message replaced by another of a similar length barely changes a coarse picture).
        let thumb = Self.thumbnail(buf)
        if let last = lastThumb, !Self.changed(thumb, last), !due { return nil }
        lastThumb = thumb
        lastOCR = Date()
        (lastText, lastYellow) = recognize(buf)
        return lastText
    }

    private func startStream(_ win: SCWindow) async throws {
        let f = win.frame
        let cfg = SCStreamConfiguration()
        // The banner sits just under the title bar, centred.
        cfg.sourceRect = CGRect(x: f.width * 0.15, y: f.height * 0.03, width: f.width * 0.70, height: f.height * 0.08)
        cfg.width = Int(cfg.sourceRect.width * 2)
        cfg.height = Int(cfg.sourceRect.height * 2)
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 6)
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.queueDepth = 3
        cfg.showsCursor = false
        let s = SCStream(filter: SCContentFilter(desktopIndependentWindow: win), configuration: cfg, delegate: strip)
        try s.addStreamOutput(strip, type: .screen, sampleHandlerQueue: strip.queue)
        try await s.startCapture()
        strip.running = true
        stream = s
        streamWindow = win.windowID
        streamSize = f.size
        lastThumb = nil
        NSLog("InfiniteVoice banner: capturing strip of window %u", win.windowID)
    }

    private func stopStream() async {
        if let s = stream { try? await s.stopCapture() }
        stream = nil
        strip.running = false
        strip.reset()
    }

    /// 96×12 grey copy of the strip, to tell whether anything changed.
    static func thumbnail(_ buf: CVPixelBuffer) -> [UInt8] {
        // Each cell is the average of its block of pixels, so thin letters still count.
        let w = 240, h = 16
        var px = [UInt8](repeating: 0, count: w * h)
        CVPixelBufferLockBaseAddress(buf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buf)?.assumingMemoryBound(to: UInt8.self) else { return px }
        let bw = CVPixelBufferGetWidth(buf), bh = CVPixelBufferGetHeight(buf), row = CVPixelBufferGetBytesPerRow(buf)
        for y in 0..<h {
            for x in 0..<w {
                var sum = 0, n = 0
                for yy in stride(from: y * bh / h, to: (y + 1) * bh / h, by: 2) {
                    for xx in stride(from: x * bw / w, to: (x + 1) * bw / w, by: 1) {
                        let p = base + yy * row + xx * 4
                        sum += Int(p[0]) + Int(p[1]) + Int(p[2]); n += 3
                    }
                }
                px[y * w + x] = UInt8(n > 0 ? sum / n : 0)
            }
        }
        return px
    }

    /// Mean brightness change per pixel (0-255).
    /// Any part of the strip changed: a cell moved by more than a little.
    static func changed(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return true }
        var cells = 0
        for i in 0..<a.count where abs(Int(a[i]) - Int(b[i])) > 10 { cells += 1; if cells >= 4 { return true } }
        return false
    }

    static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 255 }
        var sum = 0
        for i in 0..<a.count { sum += abs(Int(a[i]) - Int(b[i])) }
        return Double(sum) / Double(a.count)
    }

    /// The text, and whether it is drawn in yellow (Infinite Flight's colour for calls to you).
    private func recognize(_ buf: CVPixelBuffer) -> (String, Bool) {
        guard let read = reader.read(buf) else { return ("", false) }
        let lines = read.lines.compactMap { o in o.topCandidates(1).first.map { (o.boundingBox, $0) } }
            .filter { $0.1.confidence >= 0.3 }
        let aspect = CGFloat(CVPixelBufferGetWidth(buf)) / CGFloat(max(1, CVPixelBufferGetHeight(buf)))
        let found = Self.bannerPieces(lines.flatMap { Self.pieces(of: $0.1, box: $0.0, aspect: aspect) }
            .filter { Self.sentenceLike($0.text) }, aspect: aspect)
        var text = found.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        if !read.accurate { text = Self.fixBasic(text) }
        text = CallWording.corrected(text)
        let yellow = found.contains { Self.isYellow(buf, $0.box) }
        return (text, yellow)
    }

    private let reader = TextReader()

    /// The basic reader's usual slips: "4,OOOft" is 4,000ft, "Runway 0gL" is 09L, and commas
    /// read as full stops ("N547KG. Oakland Ground. taxi", "4.000ft").
    static func fixBasic(_ text: String) -> String {
        text.replacing(#/\d,?O+/#) { $0.output.replacing("O", with: "0") }
            .replacing(#/(?i)(\bheading )O(?=\d)/#) { "\($0.output.1)0" }
            .replacing(#/(\d)g(?=[LRC\d]|\b)/#) { "\($0.output.1)9" }
            .replacing(#/\b(\d{1,2})\.([05]00)(?!\d)/#) { "\($0.output.1),\($0.output.2)" }
            .replacing(#/\.(?= \S)/#) { _ in "," }
    }

    struct Piece { var text: String; var box: CGRect }

    /// A recognised line split wherever there is a wide gap between words: text printed in the
    /// cockpit can sit on the same row as the banner and be read as one line with it.
    static func pieces(of c: VNRecognizedText, box: CGRect, aspect: CGFloat) -> [Piece] {
        let s = c.string
        var words: [(Range<String.Index>, CGRect)] = []
        var i = s.startIndex
        while i < s.endIndex {
            guard let start = s[i...].firstIndex(where: { $0 != " " }) else { break }
            let end = s[start...].firstIndex(of: " ") ?? s.endIndex
            guard let r = try? c.boundingBox(for: start..<end)?.boundingBox else { return [Piece(text: s, box: box)] }
            words.append((start..<end, r))
            i = end
        }
        guard words.count > 1 else { return [Piece(text: s, box: box)] }
        var out: [Piece] = []
        var first = 0
        for k in 1...words.count {
            let split = k == words.count || (words[k].1.minX - words[k - 1].1.maxX) * aspect > 1.5 * max(words[k].1.height, words[k - 1].1.height)
            guard split else { continue }
            let r = words[first].0.lowerBound..<words[k - 1].0.upperBound
            let b = words[first...(k - 1)].map(\.1).reduce(words[first].1) { $0.union($1) }
            out.append(Piece(text: String(s[r]), box: b))
            first = k
        }
        return out
    }

    /// Of everything read in the strip, the banner: the piece that names an aircraft or station,
    /// plus text of the same size right beside or below it (a call can wrap onto a second line).
    /// Placards, labels and screens elsewhere in the cockpit are left out.
    static func bannerPieces(_ all: [Piece], aspect: CGFloat) -> [Piece] {
        // Boxes are fractions of the strip's width and height; aspect (width / height) puts them in one unit.
        guard let anchor = all.filter({ namesSomeone($0.text) }).max(by: { $0.box.height < $1.box.height }) else { return all }
        let h = anchor.box.height
        var kept = [anchor]
        var grew = true
        while grew {
            grew = false
            for p in all where !kept.contains(where: { $0.box == p.box && $0.text == p.text }) {
                guard p.box.height > h * 0.7, p.box.height < h * 1.4 else { continue }
                let near = kept.contains { k in
                    let sameRow = abs(p.box.midY - k.box.midY) < h * 0.5
                    let gapX = max(p.box.minX - k.box.maxX, k.box.minX - p.box.maxX) * aspect
                    let nextRow = abs(p.box.midY - k.box.midY) < h * 1.8
                    let overlapX = min(p.box.maxX, k.box.maxX) > max(p.box.minX, k.box.minX)
                    return (sameRow && gapX < h * 1.5) || (nextRow && overlapX)
                }
                if near { kept.append(p); grew = true }
            }
        }
        // Reading order: top line first (Vision measures from the bottom), left to right.
        return kept.sorted { abs($0.box.midY - $1.box.midY) > h * 0.5 ? $0.box.midY > $1.box.midY : $0.box.minX < $1.box.minX }
    }

    /// A line of ordinary wording (the banner), not a cockpit label (VNAV, RADIO BRG SRC MENU).
    static func sentenceLike(_ line: String) -> Bool {
        let letters = line.filter(\.isLetter)
        return letters.count >= 4 && Double(letters.filter(\.isLowercase).count) >= Double(letters.count) * 0.2
    }

    /// Of the bright (text) pixels in the box, are a good share yellow rather than white?
    static func isYellow(_ buf: CVPixelBuffer, _ box: CGRect) -> Bool {
        CVPixelBufferLockBaseAddress(buf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buf)?.assumingMemoryBound(to: UInt8.self) else { return false }
        let w = CVPixelBufferGetWidth(buf), h = CVPixelBufferGetHeight(buf), row = CVPixelBufferGetBytesPerRow(buf)
        let x0 = max(0, Int(box.minX * CGFloat(w))), x1 = min(w, Int(box.maxX * CGFloat(w)))
        let y0 = max(0, Int((1 - box.maxY) * CGFloat(h))), y1 = min(h, Int((1 - box.minY) * CGFloat(h)))
        var bright = 0, yellow = 0
        for y in stride(from: y0, to: y1, by: 2) {
            for x in stride(from: x0, to: x1, by: 2) {
                let p = base + y * row + x * 4
                let b = Int(p[0]), g = Int(p[1]), r = Int(p[2])
                guard max(r, g, b) > 170 else { continue }
                bright += 1
                if r > 170, g > 140, b < 120, r - b > 90 { yellow += 1 }
            }
        }
        return yellow >= 15 && Double(yellow) >= Double(bright) * 0.2
    }

    // MARK: Radio phraseology

    private static let digitWords = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "niner"]
    private static let letterWords: [Character: String] = [
        "A": "Alfa", "B": "Brahvo"   /* written so it is said "brah", not "brev" */, "C": "Charlie", "D": "Delta", "E": "Echo", "F": "Foxtrot", "G": "Golf",
        "H": "Hotel", "I": "India", "J": "Juliett", "K": "Kilo", "L": "Lima", "M": "Mike", "N": "November",
        "O": "Oscar", "P": "Papa", "Q": "Quebec", "R": "Romeo", "S": "Sierra", "T": "Tango", "U": "Uniform",
        "V": "Victor", "W": "Whiskey", "X": "X-ray", "Y": "Yankee", "Z": "Zulu"]

    /// "taxi via KF, B, KE, B, C, hold short" → "taxi via Kilo Foxtrot, Bravo, Kilo Echo, Bravo, Charlie, hold short".
    static func taxiRoute(_ text: String) -> String {
        var parts = text.components(separatedBy: ", ")
        var inRoute = false
        for i in parts.indices {
            var p = parts[i]
            if let r = p.range(of: #"\bvia "#, options: .regularExpression) {
                inRoute = true
                let head = String(p[..<r.upperBound]), tail = String(p[r.upperBound...])
                parts[i] = head + (isTaxiway(tail) ? spell(Substring(tail)) : tail)
                if !isTaxiway(tail), tail.range(of: #"^(\d{1,2}|Link \d{1,2}|[A-Z]{1,2}\d{1,2}[A-Z]|runway \d{1,2}[LRC]?)$"#, options: .regularExpression) == nil { inRoute = false }
                continue
            }
            p = p.trimmingCharacters(in: .whitespaces)
            // Said as they are: taxiway 3, Link 26, A10W (spelled later), and a runway taxied along.
            if inRoute, p.range(of: #"^(\d{1,2}|Link \d{1,2}|[A-Z]{1,2}\d{1,2}[A-Z]|runway \d{1,2}[LRC]?)$"#, options: .regularExpression) != nil { continue }
            if inRoute, isTaxiway(p) { parts[i] = spell(Substring(p)) } else { inRoute = false }
        }
        return parts.joined(separator: ", ")
    }

    private static func isTaxiway(_ s: String) -> Bool {
        s.range(of: #"^[A-Z]{1,2}[0-9]{0,2}$"#, options: .regularExpression) != nil
    }

    private static func digits(_ s: Substring) -> String {
        s.compactMap { $0.wholeNumberValue.map { digitWords[$0] } }.joined(separator: " ")
    }

    private static func spell(_ s: Substring) -> String {
        s.compactMap { c in c.isNumber ? c.wholeNumberValue.map { digitWords[$0] } : letterWords[Character(c.uppercased())] }
            .joined(separator: " ")
    }

    /// Writes the message the way it is said on the radio: N123AB → November one two three
    /// Alfa Bravo, Runway 15L → Runway one five left, FL350 → flight level three five zero,
    /// 3,000 → three thousand, 121.5 → one two one point five.
    static func phraseology(_ text: String) -> String {
        var s = taxiRoute(text).replacingOccurrences(of: "/", with: ", ")
        s = s.replacing(#/(?i)\bbravo\b/#) { _ in "Brahvo" }
        s = s.replacing(#/\b(\d{1,2}[LRC]?)-(\d{1,2}[LRC]?)\b/#) { String($0.output.1) + ", " + String($0.output.2) }
        s = runways(s)
        s = spellCallsigns(s)
        s = flightNumbers(s)
        s = s.replacing(#/(\d)\s?ft(?![A-Za-z])/#) { String($0.output.1) }
        s = s.replacing(#/(?i)\b(\d+)\s*(kts|knts|kt|knots)\b/#) { digits($0.output.1) + " knots" }
        s = s.replacing(#/\bVOR\b/#) { _ in "V O R" }
        s = s.replacing(#/\bFL ?(\d{2,3})\b/#) { "flight level " + digits($0.output.1) }
        s = s.replacing(#/\b(\d{1,3}),(\d{3})(?!\d)/#) { String($0.output.1) + String($0.output.2) }
        // Registrations: letters and digits mixed (N123AB), or hyphenated (C-GABC).
        s = s.replacing(#/\b[A-Z]{1,2}-[A-Z0-9]{3,5}\b/#) { spell($0.output) }
        s = s.replacing(#/\b(?=[A-Z0-9]*[A-Z])(?=[A-Z0-9]*\d)(?![0-9]{1,2}[LRC]\b)[A-Z0-9]{3,7}\b/#) { spell($0.output) }
        s = s.replacing(#/\b(\d{1,2})([LRC])\b/#) { m in
            digits(m.output.1) + " " + (m.output.2 == "L" ? "left" : m.output.2 == "R" ? "right" : "center")
        }
        s = s.replacing(#/(?i)(altimeter|QNH)\s+(\d{2})\.?(\d{2})\b/#) { m in
            m.output.1 + " " + digits(m.output.2) + " " + digits(m.output.3)
        }
        s = s.replacing(#/\b(\d+)\.(\d+)\b/#) { digits($0.output.1) + " point " + digits($0.output.2) }
        s = s.replacing(#/\b\d+\b/#) { m in
            let n = Int(m.output) ?? 0
            guard n >= 1000, n % 100 == 0, !m.output.hasPrefix("0") else { return digits(m.output) }
            let thousands = (NumberFormatter.localizedString(from: NSNumber(value: n / 1000), number: .spellOut))
            return thousands + " thousand" + (n % 1000 > 0 ? " " + digitWords[n % 1000 / 100] + " hundred" : "")
        }
        return sentenceCase(s)
    }

    /// Runways are never spelled: "Runway 18L" → "Runway one eight left". The banner text is
    /// read off the screen, so digits misread as letters are put back first (1BL → 18L,
    /// 22l / 221 → 22L), and a designator run into the next word ("22RHOT") is split off.
    static func runways(_ text: String) -> String {
        let fix: [Character: Character] = ["O": "0", "o": "0", "I": "1", "l": "1", "|": "1", "B": "8", "S": "5", "Z": "2"]
        return text.replacing(#/\b((?i:runways?|rwy))\s+([0-9OoIlBSZ|]{1,3})([LRC])?(?![a-z0-9])/#) { m in
            let raw = String(m.output.2)
            guard raw.first?.isNumber == true else { return String(m.output.0) }
            var num = String(raw.map { fix[$0] ?? $0 })
            var side = m.output.3.map(String.init)
            if num.count == 3, side == nil, "lI1|".contains(raw.last!) { num.removeLast(); side = "L" }   // "22l" is 22L
            guard let n = Int(num), (1...36).contains(n) else { return String(m.output.0) }
            let word = side.map { $0 == "L" ? " left" : $0 == "R" ? " right" : " center" } ?? ""
            let next = text[m.range.upperBound...].first
            return m.output.1 + " " + digits(Substring(num)) + word + (next?.isLetter == true ? " " : "")
        }
    }

    /// American airlines' flight numbers are said in pairs, as US controllers do: "Delta 2846" →
    /// "Delta twenty-eight forty-six", "JetBlue 104" → "JetBlue one zero four". Other countries'
    /// airlines, and registrations, are said digit by digit.
    static func flightNumbers(_ text: String) -> String {
        text.replacing(americanFlight) { m in
            guard let name = m.output[1].substring, let n = m.output[2].substring, name.first?.isUppercase == true else { return String(m.output[0].substring!) }
            return name + " " + inPairs(n)
        }
    }

    // Not a number that goes on: "2,000", "121.5".
    nonisolated(unsafe) private static let americanFlight = try! Regex(
        #"(?i)\b(\#(Accents.americanAirlines.joined(separator: "|"))) (\d{1,4})\b(?![.,]\d)"#)

    private static func inPairs(_ s: Substring) -> String {
        let small = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve", "thirteen",
                     "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen"]
        let tens = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]
        func pair(_ n: Int) -> String { n < 20 ? small[n] : tens[n / 10] + (n % 10 > 0 ? "-" + small[n % 10] : "") }
        guard let n = Int(s), s.first != "0" else { return digits(s) }
        let first = n / 100, last = n % 100
        if first == 0 { return pair(n) }
        if last == 0 { return first % 10 == 0 ? pair(first / 10) + " thousand" : pair(first) + " hundred" }
        return pair(first) + " " + (last < 10 ? "zero " : "") + pair(last)
    }

    /// Callsigns with letters in them are said letter by letter: "B6 HPL" → "Bravo six Hotel Papa Lima",
    /// "Emirates 19UP" → "Emirates one niner Uniform Papa". The airline's name stays a word.
    static func spellCallsigns(_ text: String) -> String {
        var parts = text.components(separatedBy: ", ")
        guard parts.count > 1 else { return text }
        let head = parts[0].lowercased()
        let pilotCalling = facilityWords.contains { head.hasSuffix($0) || head.contains(" \($0)") }
        var targets: Set<Int> = []
        if pilotCalling { targets.insert(1) } else if looksLikeCallsign(parts[0]) { targets.insert(0) }
        if looksLikeCallsign(parts[parts.count - 1]) { targets.insert(parts.count - 1) }
        for i in targets {
            let words = parts[i].split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            var out: [String] = []
            for (j, w) in words.enumerated() {
                let core = w.trimmingCharacters(in: .punctuationCharacters), tail = String(w.dropFirst(core.count))
                let hasDigit = core.contains(where: \.isNumber), hasLetter = core.contains(where: \.isLetter)
                let afterNumber = j > 0 && words[j - 1].contains(where: \.isNumber)
                if ["HEAVY", "SUPER"].contains(core.uppercased()) || core.isEmpty || !core.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                    out.append(w)
                } else if hasDigit && hasLetter || afterNumber && core.count <= 4 && core == core.uppercased() && !hasDigit {
                    out.append(spell(Substring(core.uppercased())) + tail)
                } else {
                    out.append(w)
                }
            }
            parts[i] = out.joined(separator: " ")
        }
        return parts.joined(separator: ", ")
    }

    /// "Delta 2846", "Bee Line 410 Heavy", "N456NY", "B6 HPL".
    private static func looksLikeCallsign(_ part: String) -> Bool {
        let p = part.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return isSignOff(p) || p.range(of: #"^[A-Z0-9]{2,3} [A-Z0-9]{1,5}( Heavy| Super)?$"#, options: .regularExpression) != nil
    }

    /// Infinite Flight writes calls in Title Case ("Remaining in the Pattern", "Departing East"),
    /// and capitalised words get stressed. After the station called, Title Case words are lower-cased, and
    /// the call ends with a full stop so it falls like a finished sentence.
    static func sentenceCase(_ s: String) -> String {
        guard let comma = s.firstIndex(of: ",") else { return s }
        // Only Title Case words are lowered: abbreviations (ILS, VOR, RNAV, ATIS) keep their
        // capitals, or they are read as words ("ils").
        var rest = String(s[comma...]).replacingOccurrences(of: "'S ", with: "'s ").replacing(#/\b[A-Z][a-z]+\b/#) { $0.output.lowercased() }
            .trimmingCharacters(in: .whitespaces)
        if let last = rest.last, !".!?".contains(last) { rest += "." }
        return String(s[..<comma]) + rest
    }

    // MARK: Voices

    private static let facilityWords = ["ground", "tower", "approach", "departure", "center", "centre",
                                        "unicom", "traffic", "clearance", "delivery", "atis", "radio", "control"]

    /// The controller has the accent of the country you're in (atcVoice). Each pilot callsign is
    /// given its own voice the first time it is heard and keeps it from then on (saved across restarts).
    static func voice(for text: String, keep: Bool = true) -> String {
        guard let who = pilotSpeaking(in: text), let call = callsign(who) else { return atcVoice() }
        // Your own callsign always uses your voice, which no one else is given.
        if let mine = myCallsign, CallsignVoices.sameCallsign(call, mine) { return myVoice }
        return CallsignVoices.shared.voice(for: call, accent: Accents.group(for: who), avoiding: Set(atcVoices() + [myVoice]), keep: keep)
    }

    /// The part of a call that names the pilot saying it; nil when the controller is speaking.
    private static func pilotSpeaking(in text: String) -> String? {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count > 1, let head = parts.first?.lowercased() else { return nil }
        // A pilot calling ("Kennedy Ground, Delta 2325, …") or reading back ("…, Delta 2325").
        if facilityWords.contains(where: { head.hasSuffix($0) || head.contains(" \($0)") }) { return parts[1] }
        return isSignOff(parts.last!) ? parts.last! : nil
    }

    /// What the pilot is sitting in, as far as the call tells: a registration (N123AB, C-GABC) is
    /// taken for a propeller plane and a flight number for a jet. Taxiing and parked are quieter.
    static func cockpit(for text: String) -> RadioSound.Cockpit {
        guard let who = pilotSpeaking(in: text) else { return .init() }
        let first = who.split(separator: " ").first.map(String.init) ?? ""
        let registration = first.range(of: #"^([A-Z]{1,2}-[A-Z0-9]{3,5}|N\d[A-Z0-9]{1,4}|[A-Z]{5})$"#, options: .regularExpression) != nil
        let ground = text.range(of: #"(?i)\b(ground|taxi|taxiing|pushback|push back|gate|parking|hold(ing)? short|line up|lining up|clear of|ready for departure|ready to copy|clearance|delivery)\b"#,
                                options: .regularExpression) != nil
        return .init(propeller: registration, ground: ground)
    }

    /// The controller's voice: one with the accent of the airport you're talking to (British at
    /// Heathrow), never the same as yours. American until an airport is named, and in countries
    /// there are no voices for. Ground, Tower, Approach and Departure are different people where
    /// the accent has enough voices, and who works which position differs by airport.
    static func atcVoice(_ facility: String? = nil) -> String {
        let voices = atcVoices()
        var words = (facility ?? atcFacility).split(separator: " ").map(String.init)
        let position = words.popLast() ?? ""
        let slot = ["ground": 0, "tower": 1, "unicom": 1, "traffic": 1, "approach": 2, "departure": 3, "clearance": 3, "delivery": 3][position] ?? 0
        // The last word of the airport's name: "london heathrow tower" and "heathrow tower" are the same.
        let airport = words.last { $0 != "airport" && $0 != "international" } ?? ""
        let shift = airport.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xffff }
        return voices[(slot + shift) % voices.count]
    }

    /// The voices controllers use here, which pilots are not given: two women and two men of an accent
    /// with eight voices; one voice of the smaller accents, to leave enough for the pilots.
    static func atcVoices() -> [String] {
        let accent = atcAccent.flatMap { $0.isEmpty ? nil : $0 } ?? "american"
        let mine = myVoice
        let group = InfiniteVoices.all.map(\.speaker).filter { $0.hasPrefix(accent + "_") && $0 != mine }
        let women = group.filter { $0.contains("_female_") }, men = group.filter { $0.contains("_male_") }
        guard women.count >= 3, men.count >= 3 else { return [group.first ?? InfiniteVoices.all[0].speaker] }
        return [women[0], men[0], women[1], men[1]]
    }

    /// The end of a readback is just the callsign: "Delta 2325", "Bee Line 410 Heavy", "N456NY".
    static func isSignOff(_ part: String) -> Bool {
        let words = part.split(separator: " ")
        guard (1...4).contains(words.count), let first = words.first, first.first?.isUppercase == true,
              words.contains(where: { $0.contains(where: \.isNumber) }) else { return false }
        let notCallsigns: Set<String> = ["runway", "heading", "taxiway", "gate", "information", "flight", "frequency",
                                         "squawk", "contact", "maintain", "climb", "descend", "hold", "via", "altimeter"]
        if words.contains(where: { notCallsigns.contains($0.lowercased()) }) { return false }
        if words.count == 1 { return first.first!.isLetter && first.contains(where: \.isLetter) && first.count >= 4 }   // N456NY, not "22R"
        return words.dropFirst().contains(where: { $0.allSatisfy(\.isNumber) || $0.contains(where: \.isNumber) && $0.count >= 3 })
    }

    /// "Delta 2041 Heavy ready for departure" → "DELTA2041"; "N123AB" → "N123AB".
    static func callsign(_ part: String) -> String? {
        // A registration (N123AB, C-GABC) is one word; an airline callsign is name + flight number.
        let all = part.split(separator: " ")
        guard let first = all.first else { return nil }
        var words: [Substring] = [first]
        if !first.contains(where: \.isNumber), first != first.uppercased() || first.count < 4,
           let n = all.prefix(3).firstIndex(where: { $0.contains(where: \.isNumber) }) {
            words = Array(all[...n])
        }
        let key = words.joined().uppercased().filter { $0.isLetter || $0.isNumber }
            .replacingOccurrences(of: "HEAVY", with: "").replacingOccurrences(of: "SUPER", with: "")
        return key.count >= 3 ? key : nil
    }
}

/// Which accent a pilot gets: from the airline's radio callsign (Speedbird → British), or for
/// a registration from its country prefix (N → American, G- → British, C- → Canadian).
enum Accents {
    private static let airlines: [(String, String)] = [
        // American
        ("american", "american"), ("delta", "american"), ("united", "american"), ("southwest", "american"),
        ("jetblue", "american"), ("alaska", "american"), ("spirit", "american"), ("frontier", "american"),
        ("hawaiian", "american"), ("allegiant", "american"), ("sun country", "american"), ("skywest", "american"),
        ("envoy", "american"), ("brickyard", "american"), ("endeavor", "american"), ("piedmont", "american"),
        ("fedex", "american"), ("ups", "american"), ("giant", "american"), ("cactus", "american"),
        ("blue streak", "american"), ("waterski", "american"), ("lifeguard", "american"),
        // Canadian
        ("air canada", "canadian"), ("westjet", "canadian"), ("jazz", "canadian"), ("porter", "canadian"),
        ("transat", "canadian"), ("rouge", "canadian"), ("sunwing", "canadian"), ("flair", "canadian"), ("swoop", "canadian"),
        // British, Scottish, Irish
        ("speedbird", "british"), ("shuttle", "british"), ("virgin", "british"), ("easy", "british"),
        ("channex", "british"), ("tomjet", "british"), ("jersey", "british"), ("ascot", "british"), ("ascend", "british"),
        ("loganair", "scottish"), ("logan", "scottish"),
        ("shamrock", "irish"), ("ryanair", "irish"), ("aer lingus", "irish"), ("cityjet", "irish"),
        // Australian, New Zealand, South African
        ("qantas", "australian"), ("jetstar", "australian"), ("velocity", "australian"), ("rex", "australian"),
        ("new zealand", "new_zealand"), ("springbok", "south_african"), ("airlink", "south_african"), ("safair", "south_african"),
        // European
        ("lufthansa", "german"), ("condor", "german"), ("eurowings", "german"), ("tuifly", "german"), ("hansa", "german"),
        ("airfrans", "french"), ("air france", "french"), ("french bee", "french"), ("corsair", "french"),
        ("klm", "dutch"), ("transavia", "dutch"), ("martinair", "dutch"),
        ("iberia", "spanish"), ("vueling", "spanish"), ("europa", "spanish"), ("air nostrum", "spanish"), ("binter", "spanish"),
        ("itarrow", "italian"), ("alitalia", "italian"), ("ita", "italian"), ("neos", "italian"), ("volotea", "italian"),
        ("scandinavian", "swedish"), ("nor shuttle", "swedish"), ("norwegian", "swedish"), ("finnair", "swedish"),
        // Asia, Middle East, Latin America
        ("japan air", "japanese"), ("all nippon", "japanese"), ("japan", "japanese"),
        ("air india", "indian"), ("ifly", "indian"), ("indigo", "indian"), ("vistara", "indian"), ("spicejet", "indian"), ("akasa", "indian"),
        ("emirates", "arab"), ("etihad", "arab"), ("qatari", "arab"), ("saudia", "arab"), ("gulf air", "arab"),
        ("jordanian", "arab"), ("egyptair", "arab"), ("kuwaiti", "arab"), ("oman air", "arab"), ("skydubai", "arab"), ("arabia", "arab"),
        ("tam", "brazilian"), ("gol", "brazilian"), ("azul", "brazilian"),
        ("aeromexico", "mexican"), ("volaris", "mexican"), ("aerobus", "mexican"), ("avianca", "mexican"), ("copa", "mexican"),
    ].sorted { $0.0.count > $1.0.count }

    /// "Sun Country", "Delta", …: the airlines whose flight numbers are said in pairs.
    static let americanAirlines = airlines.filter { $0.1 == "american" }.map(\.0)

    private static let prefixes: [String: String] = [
        "N": "american", "C": "canadian", "CF": "canadian", "G": "british", "EI": "irish", "VH": "australian",
        "ZK": "new_zealand", "ZS": "south_african", "D": "german", "F": "french", "PH": "dutch", "EC": "spanish",
        "I": "italian", "SE": "swedish", "JA": "japanese", "VT": "indian", "A6": "arab", "A7": "arab", "HZ": "arab",
        "PR": "brazilian", "PP": "brazilian", "PT": "brazilian", "PS": "brazilian", "XA": "mexican", "XB": "mexican",
    ]

    /// Every word in the airlines' names, long enough to tell apart.
    static let words = Set(airlines.flatMap { $0.0.split(separator: " ").map(String.init) }.filter { $0.count >= 4 })

    /// A learned callsign ("AIRCANADA123", "CGABC") as it is written: "Air Canada 123", "C-GABC".
    static func written(_ key: String) -> String {
        for (name, _) in airlines.sorted(by: { $0.0.count > $1.0.count }) {
            let joined = name.uppercased().filter { $0.isLetter || $0.isNumber }
            if key.hasPrefix(joined), key.dropFirst(joined.count).first?.isNumber == true {
                return name.capitalized + " " + key.dropFirst(joined.count)
            }
        }
        if let m = key.wholeMatch(of: #/([A-Z]{3,})(\d{1,4}[A-Z]{0,2})/#) { return m.output.1.capitalized + " " + m.output.2 }
        if let m = key.wholeMatch(of: #/(C|G|D|F|I)([A-Z]{4})/#) { return m.output.1 + "-" + m.output.2 }
        return key
    }

    static func group(for part: String) -> String? {
        let lower = part.lowercased()
        for (name, g) in airlines where lower.hasPrefix(name) {
            let rest = lower.dropFirst(name.count)
            if rest.isEmpty || rest.first == " " || rest.first!.isNumber { return g }
        }
        guard let word = part.split(separator: " ").first.map({ $0.uppercased() }) else { return nil }
        if let dash = word.firstIndex(of: "-") { return prefixes[String(word[..<dash])] }
        if word.first == "N", word.dropFirst().first?.isNumber == true { return "american" }
        if word.count == 5, word.allSatisfy(\.isLetter) { return prefixes[String(word.prefix(1))] }   // GABCD, CGABC
        return nil
    }
}

/// Receives the strip frames; keeps only the newest complete one.
final class StripOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "banner.strip")
    private let lock = NSLock()
    private var frame: CVPixelBuffer?
    private var seq = 0
    var running = false

    func latest() -> (CVPixelBuffer, Int)? { lock.withLock { frame.map { ($0, seq) } } }
    func reset() { lock.withLock { frame = nil } }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let info = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = info.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let px = sb.imageBuffer else { return }
        lock.withLock { frame = px; seq += 1 }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("InfiniteVoice banner: capture stopped: %@", String(describing: error))
        running = false
    }
}

/// Callsign → voice, saved in UserDefaults. New callsigns get a voice no other callsign has;
/// once all voices are taken, the callsign heard longest ago gives up its voice.
final class CallsignVoices: @unchecked Sendable {
    static let shared = CallsignVoices()
    private static let key = "bannerCallsignVoices"
    private let lock = NSLock()
    private var map: [String: [String: Any]]   // callsign → ["voice": speaker, "seen": time]
    private var tentative: [String: String] = [:]   // picked from an unconfirmed read, not saved

    init() { map = UserDefaults.standard.dictionary(forKey: Self.key) as? [String: [String: Any]] ?? [:] }

    /// `accent` is a voice group ("british", "irish", ...) from the airline or registration;
    /// nil = unknown, any voice.
    /// `keep` false: the callsign comes from an unconfirmed read, so nothing is saved (a misread
    /// must not use up a voice), but the same voice is given once it is confirmed.
    func voice(for call: String, accent: String?, avoiding reserved: Set<String>, keep: Bool = true) -> String {
        lock.withLock {
            let saved = map
            defer { if keep { tentative = [:]; save() } else { map = saved } }
            // Natural voices only: pitch-shifted copies ("speaker@-200") sounded robotic, so when
            // every voice is taken, pilots share one instead. Old saved "@" choices are replaced.
            let base = InfiniteVoices.all.map(\.speaker).filter { !reserved.contains($0) }
            let all = base + Self.pitches.flatMap { p in base.map { "\($0)@\(p)" } }
            let group = accent.map { g in all.filter { $0.hasPrefix(g + "_") } } ?? []
            let voices = group.isEmpty ? all : group
            // Reuse an exact match, or a one-character text-recognition slip of a known callsign.
            var key = call
            if map[call] == nil, call.count >= 4,
               let near = map.keys.first(where: { Self.sameCallsign($0, call) }) {
                key = near
            }
            if let v = map[key]?["voice"] as? String, voices.contains(v) {
                map[key]?["seen"] = Date().timeIntervalSince1970
                return v
            }
            let taken = Set(map.values.compactMap { $0["voice"] as? String })
            // Natural pitch first while there are free voices; shifted ones after.
            let free = voices.filter { !taken.contains($0) }
            var v = tentative[key].flatMap { free.contains($0) ? $0 : nil }
                ?? free.filter { !$0.contains("@") }.randomElement() ?? free.randomElement()
            // An accent group has 3 to 8 voices; when all are in use, pilots of that airline share them.
            if v == nil, !group.isEmpty { v = group[Int(call.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xffff }) % group.count] }
            if v == nil, let oldest = map.min(by: { ($0.value["seen"] as? Double ?? 0) < ($1.value["seen"] as? Double ?? 0) }) {
                v = oldest.value["voice"] as? String
                map[oldest.key] = nil
            }
            let chosen = v.flatMap { voices.contains($0) ? $0 : nil } ?? voices[0]
            map[key] = ["voice": chosen, "seen": Date().timeIntervalSince1970]
            if !keep { tentative[key] = chosen }
            return chosen
        }
    }

    private func save() { UserDefaults.standard.set(map, forKey: Self.key) }

    static let pitches: [Int] = []   // cents; empty = no pitch-shifted copies

    /// Equal, or one character apart (a text-recognition slip) for callsigns of 4+ characters.
    static func sameCallsign(_ a: String, _ b: String) -> Bool {
        a == b || (a.count == b.count && a.count >= 4 && zip(a, b).filter { $0 != $1 }.count == 1)
    }
}

/// Speaks banner messages one after another, streaming each from the voice server. The next call
/// is generated while the current one plays, so it can follow straight on.
/// The server applies the menu's speed and volume ("apply": true).
final class BannerSpeaker: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let pitch = AVAudioUnitTimePitch()   // shifts pitch, keeps speed
    private let noise = RadioNoise()             // silent unless the radio sound has noise
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false)!
    private struct Item {
        let text: String; let voice: String; let frequency: String; let first: Bool
        var cockpit = RadioSound.Cockpit()
        let spoken: @Sendable () -> Void
        let at = Date()
        var ready: Line?   // already being generated, from the first read of the banner
    }
    /// A call being generated: its audio arrives in `audio` whether or not it is playing yet.
    private final class Line: @unchecked Sendable {
        var item: Item
        let audio: AsyncStream<Data>
        let sink: AsyncStream<Data>.Continuation
        var fetch: Task<Void, Never>?
        var play: Task<Void, Never>?
        var volume: Float = 1 // the menu's volume, already in the audio; set before any audio arrives
        var fetched = false   // all of its audio has arrived, so the server is free
        init(_ item: Item) {
            self.item = item
            (audio, sink) = AsyncStream.makeStream(of: Data.self)
        }
        func cancel() { fetch?.cancel(); play?.cancel() }
    }
    // All guarded by `lock`.
    private var pending: [Item] = []
    private var running = false
    private var current: Line?   // playing now
    private var upNext: Line?    // generated ahead, plays when `current` ends
    private var prepared: Line?  // made from a first read, not confirmed yet: never played as is
    /// Other aircraft's calls that have waited longer than this are skipped: when calls come in
    /// faster than they can be spoken, the voice would otherwise fall minutes behind the game.
    private static let staleAfter: TimeInterval = 15
    private let lock = NSLock()

    init() {
        engine.attach(player)
        engine.attach(pitch)
        let noiseNode = noise.node(format: format)
        engine.attach(noiseNode)
        engine.connect(player, to: pitch, format: format)
        engine.connect(pitch, to: engine.mainMixerNode, format: format)
        engine.connect(noiseNode, to: engine.mainMixerNode, format: format)
        // macOS stops the engine when the audio setup changes (output device, audio plug-ins);
        // the line playing would then never finish and every later call would wait behind it.
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            guard let self else { return }
            NSLog("InfiniteVoice banner: audio setup changed, restarting audio")
            self.player.stop()
            try? self.engine.start()
        }
    }

    /// `first`: a call to you. It goes ahead of everything waiting, and cuts off whatever other
    /// call is playing, so it is heard straight away.
    func enqueue(_ text: String, voice: String, frequency: String = "", first: Bool = false,
                 cockpit: RadioSound.Cockpit = .init(), spoken: @escaping @Sendable () -> Void = {}) {
        lock.lock()
        var item = Item(text: text, voice: voice, frequency: frequency, first: first, cockpit: cockpit, spoken: spoken)
        if let p = prepared {
            if p.item.text == text, p.item.voice == voice { item.ready = p } else { p.cancel() }
            prepared = nil
        }
        if first {
            // Another aircraft's call made ready to play next goes back to waiting.
            if let l = upNext, !l.item.first {
                l.cancel()
                upNext = nil
                pending.insert(l.item, at: pending.firstIndex { !$0.first } ?? pending.count)
            }
            pending.insert(item, at: pending.firstIndex { !$0.first } ?? pending.count)
        } else {
            pending.append(item)
        }
        let start = !running
        running = true
        let interrupt = first && current?.item.first == false ? current : nil
        lock.unlock()
        interrupt?.cancel()
        if start { Task.detached { await self.drain() } } else { prefetch() }
    }

    /// Nothing is playing, waiting or being made ready.
    var idle: Bool { lock.withLock { !running && prepared == nil } }

    /// Start generating a call read once but not confirmed yet. Only when the server is free and
    /// nothing else is waiting, so a wrong read never delays a real call by much.
    func prepare(_ text: String, voice: String) {
        lock.withLock {
            if let p = prepared, p.item.text == text, p.item.voice == voice { return }
            prepared?.cancel()
            prepared = nil
            guard pending.isEmpty, upNext == nil, current?.fetched ?? true else { return }
            prepared = begin(Item(text: text, voice: voice, frequency: "", first: false, spoken: {}))
        }
    }

    func discardPrepared() {
        lock.withLock { prepared?.cancel(); prepared = nil }
    }

    /// You changed frequency: forget calls still waiting from the old one, and cut off one playing.
    func switchFrequency(to f: String) {
        func isOld(_ i: Item) -> Bool { !i.frequency.isEmpty && i.frequency != f }
        lock.lock()
        var old = pending.filter(isOld)
        pending.removeAll(where: isOld)
        if let l = upNext, isOld(l.item) {
            l.cancel()
            upNext = nil
            old.append(l.item)
        }
        let cut = current.flatMap { isOld($0.item) ? $0 : nil }
        lock.unlock()
        if !old.isEmpty || cut != nil { NSLog("InfiniteVoice banner: frequency changed, dropped %d waiting", old.count + (cut == nil ? 0 : 1)) }
        old.forEach { $0.ready?.cancel(); $0.spoken() }
        cut?.cancel()
    }

    /// The next call to speak, skipping stale ones. Calls to or from you are never skipped, nor
    /// is the newest call. Call with `lock` held.
    private func popFresh() -> Item? {
        var skipped = 0
        while pending.count > 1, !pending[0].first, Date().timeIntervalSince(pending[0].at) > Self.staleAfter {
            let old = pending.removeFirst()
            old.ready?.cancel()
            old.spoken()
            skipped += 1
        }
        if skipped > 0 { NSLog("InfiniteVoice banner: running behind, skipped %d old calls", skipped) }
        return pending.isEmpty ? nil : pending.removeFirst()
    }

    private func begin(_ item: Item) -> Line {
        if let line = item.ready {
            line.item = item
            line.item.ready = nil
            return line
        }
        let line = Line(item)
        line.fetch = Task {
            await self.download(item, into: line)
            line.sink.finish()
            self.lock.withLock { line.fetched = true }
            self.prefetch()
        }
        return line
    }

    /// Start generating the next call once the server is done with the one playing (it makes
    /// one at a time). Only one ahead, so a call to you or a frequency change wastes little.
    private func prefetch() {
        lock.withLock {
            guard let c = current, c.fetched, upNext == nil, let item = popFresh() else { return }
            upNext = begin(item)
        }
    }

    private func next() -> Line? {
        lock.withLock {
            guard let line = upNext ?? popFresh().map(begin) else {
                running = false
                current = nil
                return nil
            }
            upNext = nil
            current = line
            line.play = Task { await self.play(line) }
            return line
        }
    }

    private func drain() async {
        while let line = next() {
            prefetch()   // the line may have been fully generated already
            await line.play?.value
            line.item.spoken()
        }
    }

    /// Streams a call's audio from the server in 20 ms chunks. Small, because the server may stop
    /// at a pause while it makes the next phrase: whatever doesn't fill a chunk waits until then,
    /// and must be no more than the silence at the end of the phrase.
    private func download(_ item: Item, into line: Line) async {
        let sink = line.sink
        let voice = String(item.voice.split(separator: "@")[0])
        var req = URLRequest(url: InfiniteVoices.speakURL)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["text": item.text, "voice": voice, "apply": true, "radio": true])
        guard let (bytes, response) = try? await URLSession.shared.bytes(for: req) else { return }
        if let v = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Volume").flatMap(Float.init) { line.volume = v }
        var chunk = Data()
        do {
            for try await b in bytes {
                if Task.isCancelled { return }
                chunk.append(b)
                if chunk.count >= 480 * 4 {
                    sink.yield(chunk)
                    chunk = Data()
                }
            }
        } catch {}
        sink.yield(chunk.prefix(chunk.count / 4 * 4))
    }

    private func play(_ line: Line) async {
        let bits = line.item.voice.split(separator: "@")
        pitch.pitch = bits.count > 1 ? Float(bits[1]) ?? 0 : 0
        pitch.bypass = pitch.pitch == 0   // untouched audio unless a shift is asked for
        if !engine.isRunning { try? engine.start() }
        player.play()
        var scheduled = 0
        let done = DispatchGroup()
        let style = RadioSound.Style.chosen   // a change in the menu applies from the next call
        var radio: RadioVoice?                // modern and noisy
        var filter = style == .original ? RadioFilter() : nil
        defer { noise.close() }  // however the call ends
        func flush(_ d: Data) {
            let n = d.count / 4
            guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return }
            buf.frameLength = AVAudioFrameCount(n)
            d.withUnsafeBytes { raw in
                let src = raw.bindMemory(to: Float.self)
                let dst = buf.floatChannelData![0]
                for i in 0..<n { dst[i] = src[i] }
                radio?.process(dst, n)
                filter?.process(dst, n)
            }
            done.enter()
            player.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { _ in done.leave() }
            scheduled += n
        }
        for await d in line.audio {
            if Task.isCancelled { break }
            if scheduled == 0, !d.isEmpty, style == .modern || style == .noisy {
                let controller = BannerReader.atcVoices().contains(line.item.voice)
                let station = RadioSound.Station(voice: line.item.voice, controller: controller, noisy: style == .noisy)
                noise.open(station, behind: .random(controller: controller), cockpit: line.item.cockpit, volume: line.volume)
                flush(Data(count: Int(RadioSound.leadIn * RadioSound.rate) * 4))
                radio = RadioVoice(station, volume: line.volume)
            }
            flush(d)
        }
        if Task.isCancelled { player.stop(); return }   // cut off for a call to you
        // Wait until this message has finished playing before the next one starts.
        // If playback stalls (the audio was stopped under us), give up on this line well after
        // it should have ended, so the calls behind it are still spoken.
        let node = self.player
        let limit = Double(scheduled) / 24000 + 15
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let once = Once()
                done.notify(queue: .global()) { if once.claim() { c.resume() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + limit) {
                    guard once.claim() else { return }
                    NSLog("InfiniteVoice banner: playback stalled, skipping to the next call")
                    node.stop()
                    c.resume()
                }
            }
        } onCancel: { node.stop() }
        if radio != nil {
            noise.close()
            try? await Task.sleep(for: .seconds(RadioSound.gap))   // the squelch closes before the next call
        }
    }
}

/// Recent banner messages, kept until spoken, and written to ~/Library/Logs/InfiniteVoice/banner.log.
/// Calls waiting to be spoken, shown in the menu. Nothing is written to disk, and each call
/// is forgotten as soon as it has been spoken.
final class BannerHistory: @unchecked Sendable {
    struct Entry { let id: Int; let text: String }
    private let lock = NSLock()
    private var entries: [Entry] = []
    private var nextID = 0

    init() {
        // Older versions kept a log of every call; remove it.
        try? FileManager.default.removeItem(at: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/InfiniteVoice/banner.log"))
    }

    var recent: [Entry] { lock.withLock { entries } }

    func add(_ text: String) -> Int {
        lock.withLock {
            nextID += 1
            entries.append(Entry(id: nextID, text: text))
            return nextID
        }
    }

    func spoken(_ id: Int) {
        lock.withLock { entries.removeAll { $0.id == id } }
    }
}

/// True for the first caller of claim() only.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
}
