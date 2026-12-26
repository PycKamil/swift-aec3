import AEC3
import Foundation
import Testing
import TestSignals

private let cases = madeUpCases()

/// Levels the Rust version gives for the same signals, written by `aec3-check LIBRARY --write`.
private let expected: [Float] = {
    let url = Bundle.module.url(forResource: "rust-levels", withExtension: "bin", subdirectory: "Fixtures")!
    return try! Data(contentsOf: url).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
}()

@Suite struct EchoCancellerTests {
    /// `aec3-check` compares every bit. This one needs no library and leaves room for another processor's rounding.
    @Test("Sounds like the Rust version", arguments: cases.indices) func soundsLikeRust(_ index: Int) {
        let item = cases[index]
        let output = EchoCanceller(roomBlocks: item.room).process(microphone: item.microphone, played: item.played)
        let ours = levels(output.subtracted) + levels(output.turnedDown)
        let theirs = expected[(index * ours.count)..<((index + 1) * ours.count)]
        for (k, (a, b)) in zip(ours, theirs).enumerated() where abs(a - b) > 0.01 * b + 1e-6 {
            Issue.record("\(item.name): \(a) instead of \(b) at \(k)")
            return
        }
    }

    @Test("Takes the echo out and leaves the voice") func takesEchoOut() {
        func level(_ name: String, _ from: Int) -> (before: Float, subtracted: Float, turnedDown: Float) {
            let item = cases.first { $0.name == name }!
            let output = EchoCanceller().process(microphone: item.microphone, played: item.played)
            func mean(_ x: [Float]) -> Float { (x[from...].reduce(0) { $0 + $1 * $1 } / Float(x.count - from)).squareRoot() }
            return (mean(item.microphone), mean(output.subtracted), mean(output.turnedDown))
        }
        let echo = level("echo", 6 * 16_000)
        #expect(echo.subtracted < echo.before / 10)
        #expect(echo.turnedDown < echo.before / 100)
        let headphones = level("headphones", 12 * 16_000)
        #expect(headphones.turnedDown > 0.9 * headphones.before)
    }

    /// Both outputs come exactly `latency` samples after the input.
    @Test("Keeps time") func keepsTime() {
        let item = cases.first { $0.name == "nothing played" }!
        let output = EchoCanceller().process(microphone: item.microphone, played: item.played)
        let from = 13 * 16_000, count = 16_000
        for sound in [output.subtracted, output.turnedDown] {
            func match(_ shift: Int) -> Float {
                (from..<(from + count)).reduce(0) { $0 + sound[$1 + shift] * item.microphone[$1] }
            }
            let best = (0..<256).max { match($0) < match($1) }
            #expect(best == EchoCanceller.latency)
        }
    }

    /// As an app does it: a block at a time gives what the whole recording gives.
    @Test("Works block by block") func blockByBlock() {
        let item = cases.first { $0.name == "echo and a voice" }!
        let size = EchoCanceller.blockLength, count = 5 * EchoCanceller.sampleRate / size * size
        let microphone = Array(item.microphone[..<count]), played = Array(item.played[..<count])
        let whole = EchoCanceller().process(microphone: microphone, played: played)
        let canceller = EchoCanceller()
        var subtracted = [Float](repeating: 0, count: size), turnedDown = subtracted
        for start in stride(from: 0, to: count, by: size) {
            canceller.process(
                microphone: Array(microphone[start..<start + size]), played: Array(played[start..<start + size]),
                subtracted: &subtracted, turnedDown: &turnedDown)
            guard subtracted[...] == whole.subtracted[start..<start + size],
                turnedDown[...] == whole.turnedDown[start..<start + size]
            else {
                Issue.record("differs at sample \(start)")
                return
            }
        }
    }

    @Test("Drops the end that does not fill a block") func dropsTheEnd() {
        let output = EchoCanceller().process(
            microphone: [Float](repeating: 0, count: 100), played: [Float](repeating: 0, count: 100))
        #expect(output.subtracted.count == 64)
        #expect(output.turnedDown.count == 64)
    }
}
