import AVFoundation
import os

/// The "Radio sound" effect: what an aircraft's AM radio does to a voice (RadioVoice), and the
/// noise around it (RadioNoise). Everything runs at 24 kHz mono, the format the voices come in.
enum RadioSound {
    static let rate = 24000.0
    /// The frequency is open this long before the voice starts, as when a mic button is pressed.
    static let leadIn = 0.12
    /// From the end of the voice until the next call may start: the squelch tail and a short gap.
    static let gap = 0.25

    /// The choices in the menu.
    enum Style: String, CaseIterable {
        case modern, noisy, original, off

        var name: String {
            switch self {
            case .modern: "Modern"
            case .noisy: "Noisy"
            case .original: "Original (no noise)"
            case .off: "Off"
            }
        }

        static let key = "bannerRadioStyle"
        static var chosen: Style { UserDefaults.standard.string(forKey: key).flatMap(Style.init) ?? standard }
        /// Modern, unless radio sound was switched off in a version where it was only on or off.
        static var standard: Style {
            let old = "bannerRadioSound"
            return UserDefaults.standard.object(forKey: old) != nil && !UserDefaults.standard.bool(forKey: old) ? .off : .modern
        }
    }

    /// How one station comes in. The same voice always gets the same radio. In the modern
    /// style some are nearly silent behind the voice and some hiss; a few are far away and scratchy. The
    /// noisy style is more like an old radio or a scanner: hiss and static on every call.
    struct Station: Equatable {
        let weak: Bool
        let hiss: Float        // receiver noise under the voice
        let cockpit: Float     // engine and air noise picked up by the headset mic
        let click: Float       // extra noise as the squelch opens
        let tail: Int          // samples of noise after the mic is released, until the squelch closes
        let tailLevel: Float
        let drive: Float       // how hard the voice is pushed into the transmitter's limit
        let makeUp: Float      // keeps every station about equally loud

        init(voice: String, controller: Bool, noisy: Bool = false) {
            // Mixed well (FNV-1a, then scrambled), so voices with similar names get different radios.
            var h = voice.unicodeScalars.reduce(UInt32(2166136261)) { ($0 ^ $1.value) &* 16777619 }
            h = (h ^ h >> 16) &* 0x85EBCA6B
            h = (h ^ h >> 13) &* 0xC2B2AE35
            h ^= h >> 16
            let a = Float(h % 97) / 96, b = Float(h / 97 % 89) / 88
            if noisy {
                weak = false
                hiss = controller ? 0.006 : 0.006 + 0.009 * a
                cockpit = controller ? 0 : 0.005 + 0.006 * b
                click = 0.07
                tail = Int((0.06 + 0.05 * Double(b)) * RadioSound.rate)
                tailLevel = 0.075
                drive = 7
                makeUp = 0.66
                return
            }
            weak = !controller && h / 8633 % 6 == 0
            // Controllers have a strong ground transmitter and a quiet room.
            // Other aircraft run from nearly clean to clearly hissy, as in the FAA recording.
            hiss = controller ? 0.0015 : weak ? 0.0085 + 0.003 * a : 0.0012 * pow(6, a)
            cockpit = controller ? 0 : 0.001 + 0.003 * b
            click = weak ? 0.06 : 0.012
            // Real calls end in a short, clear click, about 35 ms long and 8 to 10 dB below the voice.
            tail = Int((weak ? 0.035 + 0.025 * Double(b) : 0.035) * RadioSound.rate)
            tailLevel = weak ? 0.035 : 0.025
            drive = 7
            makeUp = weak ? 0.45 : 0.4
        }
    }
}

/// Second-order filter (the usual audio cookbook formulas).
struct Biquad {
    private var b0: Float, b1: Float, b2: Float, a1: Float, a2: Float
    private var z1: Float = 0, z2: Float = 0

    enum Kind { case highPass, lowPass, peak(dB: Double) }

    init(_ kind: Kind, _ frequency: Double, q: Double) {
        let w = 2 * Double.pi * frequency / RadioSound.rate
        let c = cos(w), alpha = sin(w) / (2 * q)
        let b: (Double, Double, Double), a: (Double, Double, Double)
        switch kind {
        case .highPass:
            b = ((1 + c) / 2, -(1 + c), (1 + c) / 2); a = (1 + alpha, -2 * c, 1 - alpha)
        case .lowPass:
            b = ((1 - c) / 2, 1 - c, (1 - c) / 2); a = (1 + alpha, -2 * c, 1 - alpha)
        case .peak(let dB):
            let g = pow(10, dB / 40)
            b = (1 + alpha * g, -2 * c, 1 - alpha * g); a = (1 + alpha / g, -2 * c, 1 - alpha / g)
        }
        b0 = Float(b.0 / a.0); b1 = Float(b.1 / a.0); b2 = Float(b.2 / a.0)
        a1 = Float(a.1 / a.0); a2 = Float(a.2 / a.0)
    }

    mutating func callAsFunction(_ x: Float) -> Float {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
}

/// The voice through the radio: 300 Hz to 3.2 kHz only, levelled by a fast compressor so quiet
/// syllables come up, then pushed into the transmitter's limit. One per call. Tuned by measuring
/// public domain recordings, mainly the FAA's of US Airways 1549: tone, and how even the voice is.
struct RadioVoice {
    // Q values that make the filters in a row one steep, flat Butterworth filter.
    private var low1 = Biquad(.highPass, 320, q: 0.541), low2 = Biquad(.highPass, 320, q: 1.307)
    private var mid = Biquad(.peak(dB: 5), 1700, q: 0.8)
    // Four in a row: real radio is clear up to about 3.2 kHz and then stops sharply.
    private var high1 = Biquad(.lowPass, 3200, q: 0.510), high2 = Biquad(.lowPass, 3200, q: 0.601)
    private var high3 = Biquad(.lowPass, 3200, q: 0.900), high4 = Biquad(.lowPass, 3200, q: 2.563)
    private var level: Float = 0
    private let volume: Float, drive: Float, makeUp: Float
    private static let attack = Float(1 - exp(-1 / (0.003 * RadioSound.rate)))
    private static let release = Float(1 - exp(-1 / (0.03 * RadioSound.rate)))
    private static let threshold: Float = 0.05

    /// `volume` is already in the samples; the compressor has to work the same at any volume.
    init(_ station: RadioSound.Station, volume: Float) {
        self.volume = volume
        drive = station.drive
        makeUp = station.makeUp
    }

    mutating func process(_ s: UnsafeMutablePointer<Float>, _ n: Int) {
        guard volume > 0.001 else { return }
        for i in 0..<n {
            let x = mid(low2(low1(s[i] / volume)))
            let a = abs(x)
            level += (a - level) * (a > level ? Self.attack : Self.release)
            // 10:1 above the threshold.
            let gain = level > Self.threshold ? pow(level / Self.threshold, -0.9) : 1
            // The limit's harsh overtones are cut by the receiver, so the filter comes after it.
            let y = high4(high3(high2(high1(tanh(x * gain * drive))))) * makeUp
            s[i] = max(-1, min(1, y * volume))
        }
    }
}

/// The original style: only 400 Hz to 3 kHz gets through, with the mid-range pushed forward
/// the way a headset speaker sounds. Gain makes up for the cut lows.
struct RadioFilter {
    private var low1 = Biquad(.highPass, 400, q: 0.707), low2 = Biquad(.highPass, 400, q: 0.707)
    private var mid = Biquad(.peak(dB: 4), 1800, q: 1.41)
    private var high = Biquad(.lowPass, 3000, q: 0.707)

    mutating func process(_ s: UnsafeMutablePointer<Float>, _ n: Int) {
        for i in 0..<n { s[i] = max(-1, min(1, high(mid(low2(low1(s[i])))) * 1.585)) }
    }
}

/// The noise on the frequency while someone transmits: a click as the squelch opens, hiss and
/// cockpit noise under the voice, and a tick or burst of static between the end of the
/// transmission and the squelch closing. Silent otherwise. It has its own audio node, so it
/// carries on evenly if the voice has to wait for the server.
final class RadioNoise: @unchecked Sendable {
    private struct Order { var station: RadioSound.Station?; var volume: Float = 1; var number = 0 }
    private let order = OSAllocatedUnfairLock(initialState: Order())

    func open(_ station: RadioSound.Station, volume: Float) {
        order.withLock { $0.station = station; $0.volume = volume; $0.number += 1 }
    }

    func close() {
        order.withLock { if $0.station != nil { $0.station = nil; $0.number += 1 } }
    }

    func node(format: AVAudioFormat) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { [self] silent, _, frames, buffers in
            let out = UnsafeMutableAudioBufferListPointer(buffers)
            guard let p = out[0].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            silent.pointee = ObjCBool(!render(p, Int(frames)))
            return noErr
        }
    }

    // Everything below is used by the audio thread only.
    private enum Phase { case closed, open, tail(Int) }
    private var phase = Phase.closed
    private var seen = 0
    private var station = RadioSound.Station(voice: "", controller: true)
    private var volume: Float = 1
    private var click: Float = 0
    private var fade: Float = 1, fadeTo: Float = 1, untilFade = 0
    private var seed: UInt32 = 0x9E3779B9
    private var low1 = Biquad(.highPass, 350, q: 0.7)
    private var high1 = Biquad(.lowPass, 3200, q: 0.541), high2 = Biquad(.lowPass, 3200, q: 1.307)
    private var cabinLow = Biquad(.highPass, 280, q: 0.7), cabinHigh = Biquad(.lowPass, 650, q: 0.6)

    private func white() -> Float {
        seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5
        return Float(Int32(bitPattern: seed)) / 2147483648
    }

    /// Fills `p`; false when it is all silence.
    func render(_ p: UnsafeMutablePointer<Float>, _ n: Int) -> Bool {
        // Never wait for a lock on the audio thread; an order missed now is taken next time.
        if let o = order.withLockIfAvailable({ $0 }), o.number != seen {
            seen = o.number
            if let s = o.station {
                station = s; volume = o.volume; click = 1; phase = .open
            } else if case .open = phase {
                phase = .tail(station.tail)
            }
        }
        if case .closed = phase {
            for i in 0..<n { p[i] = 0 }
            return false
        }
        for i in 0..<n {
            // The signal wavers a little as the aircraft moves.
            if untilFade == 0 { untilFade = Int(RadioSound.rate / 5); fadeTo = 1 + 0.35 * white() }
            untilFade -= 1
            fade += (fadeTo - fade) * 0.0003

            // Factors bring the filtered noise back to a loudness (RMS) of 1.
            let hiss = high2(high1(low1(white()))) * 3.6
            let cabin = cabinHigh(cabinLow(white())) * 8.5
            switch phase {
            case .closed:
                p[i] = 0
            case .open:
                p[i] = (hiss * (station.hiss * fade + station.click * click) + cabin * station.cockpit) * volume
                click *= 0.9965   // gone in about 40 ms
            case .tail(let left):
                // Static rises within 3 ms, and stops dead (1 ms) when the squelch closes.
                let rise = min(1, Float(station.tail - left) / 72), fall = min(1, Float(left) / 24)
                p[i] = hiss * (station.hiss + (station.tailLevel - station.hiss) * rise) * fall * volume
                phase = left > 1 ? .tail(left - 1) : .closed
            }
            p[i] = max(-1, min(1, p[i]))
        }
        return true
    }
}
