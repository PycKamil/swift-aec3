import Foundation

/// A microphone recording and what was played meanwhile, at 16 kHz.
public struct Case: Sendable {
    public let name: String
    /// Length of the canceller's filters, in blocks.
    public var room = 30
    public var microphone: [Float]
    public var played: [Float]

    public init(name: String, room: Int = 30, microphone: [Float], played: [Float]) {
        self.name = name
        self.room = room
        self.microphone = microphone
        self.played = played
    }
}

/// The level of every tenth of a second.
public func levels(_ samples: [Float]) -> [Float] {
    stride(from: 0, to: samples.count, by: 1600).map { start in
        let part = samples[start..<min(start + 1600, samples.count)]
        return (part.reduce(0) { $0 + $1 * $1 } / Float(part.count)).squareRoot()
    }
}

/// Signals that together reach every part of the canceller: delays that change, clipping, tones, silence,
/// headphones, a drifting clock.
public func madeUpCases() -> [Case] {
    var random = Random(state: 7)
    /// Noise whose loudness goes up and down like speech.
    func speechLike(_ seconds: Double, _ level: Float) -> [Float] {
        var low: Float = 0, loudness: Float = 0
        return (0..<Int(seconds * 16_000)).map { n in
            if n % 3200 == 0 { loudness = random.next() > 0 ? level * abs(random.next()) : level * 0.01 }
            low += 0.4 * (random.next() - low)
            return low * loudness
        }
    }
    func room(_ played: [Float], delay: Int, gain: Float, length: Int = 1500) -> [Float] {
        let taps = (0..<60).map { _ in (delay + Int(abs(random.next()) * Float(length)), random.next()) }
        var heard = [Float](repeating: 0, count: played.count)
        for (at, strength) in [(delay, Float(1))] + taps {
            let level = gain * strength * exp(-3 * Float(at - delay) / Float(length))
            for n in at..<max(played.count, at) { heard[n] += level * played[n - at] }
        }
        return heard
    }
    func add(_ a: [Float], _ b: [Float]) -> [Float] { zip(a, b).map { $0 + $1 } }
    func hiss(_ count: Int, _ level: Float = 0.0005) -> [Float] { (0..<count).map { _ in random.next() * level } }

    let played = speechLike(24, 0.5)
    let count = played.count
    var voice = [Float](repeating: 0, count: 12 * 16_000) + speechLike(12, 0.3)
    voice = Array(voice[..<count])
    let echo = room(played, delay: 900, gain: 0.3)

    var cases = [
        Case(name: "echo", microphone: add(echo, hiss(count)), played: played),
        Case(name: "echo and a voice", microphone: add(add(echo, voice), hiss(count)), played: played),
        Case(name: "headphones", microphone: add(voice, hiss(count)), played: played),
        Case(name: "nothing played", microphone: add(voice, hiss(count)), played: [Float](repeating: 0, count: count)),
        Case(name: "silence", microphone: [Float](repeating: 0, count: count), played: [Float](repeating: 0, count: count)),
        Case(name: "clipping", microphone: echo.map { min(max($0 * 6, -1), 1) }, played: played),
        Case(name: "small room", room: 13, microphone: add(echo, hiss(count)), played: played),
        Case(name: "large room", room: 60, microphone: add(room(played, delay: 3000, gain: 0.3, length: 3500), hiss(count)), played: played),
        Case(name: "far away", microphone: add(room(played, delay: 9000, gain: 0.2), hiss(count)), played: played),
        Case(name: "echo before the sound", microphone: add(played.dropFirst(300) + [Float](repeating: 0, count: 300), hiss(count)), played: played),
    ]
    let near = room(played, delay: 400, gain: 0.3), far = room(played, delay: 5000, gain: 0.3)
    cases.append(Case(name: "delay that jumps", microphone: add(Array(near[..<(count / 2)] + far[(count / 2)...]), hiss(count)), played: played))
    let louder = room(played, delay: 900, gain: 1.5)
    cases.append(Case(name: "room that changes", microphone: add(Array(echo[..<(count / 2)] + louder[(count / 2)...]), hiss(count)), played: played))
    let quieter = echo[..<(count / 2)] + echo[(count / 2)...].map { $0 * 0.01 }
    cases.append(Case(name: "volume turned down", microphone: add(Array(quieter), hiss(count)), played: played))
    let steady = hiss(count, 0.3)
    for speed in [0.9995, 0.9999, 1.0002] {
        for (kind, sound) in [("speech", played), ("noise", steady)] {
            let drifting = (0..<count).map { n -> Float in
                let at = Double(n) * speed - 800
                guard at >= 0, Int(at) + 1 < count else { return 0 }
                let part = Float(at - Double(Int(at)))
                return 0.3 * (sound[Int(at)] * (1 - part) + sound[Int(at) + 1] * part)
            }
            cases.append(Case(name: "clock drift \(speed), \(kind)", microphone: add(drifting, hiss(count)), played: sound))
        }
    }
    let loud = steady.map { $0 * 3 }
    let vanishing = loud.indices.map { n in n < 900 ? 0 : loud[n - 900] * (n / 48_000 % 2 == 0 ? 0.9 : 0.03) }
    cases.append(Case(name: "echo that vanishes", microphone: vanishing, played: loud))
    let tones = (0..<count).map { n -> Float in
        0.3 * sinf(2 * .pi * 1000 * Float(n % 16_000) / 16_000) * (n / 32_000 % 2 == 0 ? 1 : 0) + played[n] * 0.1
    }
    cases.append(Case(name: "tones", microphone: add(room(tones, delay: 700, gain: 0.4), hiss(count)), played: tones))
    return cases
}

/// The same numbers every time.
private struct Random {
    var state: UInt64
    /// Between −1 and 1.
    mutating func next() -> Float {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Float(Int32(truncatingIfNeeded: state >> 32)) / 2_147_483_648
    }
}
