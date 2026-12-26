/// Below this the played sound is too quiet to measure anything by.
private let measurablePower: Float = 44_015_068
/// Blocks added up for one measurement.
private let measuredBlocks = 6

/// How much the linear filter takes away, for each bin (the "echo return loss enhancement").
struct EchoReduction {
    private static let floor: Float = 1
    private static let ceiling: (low: Float, high: Float) = (4, 1.5)

    /// The factor by which the echo's power sinks. `careful` falls back to 1 when the playing pauses,
    /// because the first moment of a new sound is subtracted worst.
    let normal: Samples, careful: Samples, unbounded: Samples
    private(set) var quality = FilterQuality()

    private let microphone: Samples, error: Samples
    private var quiet = [Bool](repeating: false, count: binCount)
    private var hold = [Int](repeating: 0, count: binCount)
    private var count = 0
    private var blocks = 0

    init(_ memory: Memory) {
        normal = memory.floats(binCount, Self.floor)
        careful = memory.floats(binCount, Self.floor)
        unbounded = memory.floats(binCount, Self.floor)
        microphone = memory.floats(binCount)
        error = memory.floats(binCount)
    }

    mutating func reset(delayChanged: Bool) {
        for values in [normal, careful, unbounded] { values.update(repeating: Self.floor, count: binCount) }
        clearSums()
        for k in 0..<binCount { hold[k] = 0 }
        quality.reset()
        if delayChanged { blocks = 0 }
    }

    private mutating func clearSums() {
        microphone.update(repeating: 0, count: binCount)
        error.update(repeating: 0, count: binCount)
        for k in 0..<binCount { quiet[k] = false }
        count = 0
    }

    mutating func update(played: Samples, microphone y2: Samples, error e2: Samples, converged: Bool) {
        blocks += 1
        guard blocks >= 2 * blocksPerSecond else { return }

        if converged {
            if count == measuredBlocks { clearSums() }
            for k in 0..<binCount {
                microphone[k] += y2[k]
                error[k] += e2[k]
                if played[k] < measurablePower { quiet[k] = true }
            }
            count += 1
            if count == measuredBlocks { measure() }
        }

        for k in 1..<64 {
            hold[k] -= 1
            if hold[k] <= 150 {
                if careful[k] > Self.floor { careful[k] = max(Self.floor, 0.97 * careful[k]) }
                hold[k] = max(hold[k], 0)
            }
        }
        for values in [normal, careful, unbounded] {
            values[0] = values[1]
            values[64] = values[63]
        }
        quality.update(played: played, microphone: y2, error: e2, converged: converged)
    }

    private mutating func measure() {
        for k in 1..<64 where error[k] > 0 {
            let reduction = microphone[k] / error[k]
            let quiet = quiet[k]
            if !quiet { hold[k] = 250 }
            func follow(_ values: Samples, ceiling: Float) {
                let rate: Float = reduction < values[k] ? (quiet ? 0 : 0.1) : 0.05
                values[k] = min(max(values[k] + rate * (reduction - values[k]), Self.floor), ceiling)
            }
            let ceiling = k < 32 ? Self.ceiling.low : Self.ceiling.high
            follow(normal, ceiling: ceiling)
            follow(careful, ceiling: ceiling)
            follow(unbounded, ceiling: 100_000)
        }
    }
}

/// How well the filter does at the moment, from 0 to 1, against its own best and worst.
struct FilterQuality {
    /// Nil until something was measured, and again after a while without.
    var value: Float? { measured ? min(max(estimate, 0), 1) : nil }

    private var measured = false
    private var estimate: Float = 0
    private var best: Float = -10
    private var worst: Float = 33
    private var microphone: Float = 0
    private var error: Float = 0
    private var count = 0
    private var hold = 0

    mutating func reset() { self = FilterQuality() }

    mutating func update(played: Samples, microphone y2: Samples, error e2: Samples, converged: Bool) {
        if converged, sum(played, to: binCount) > measurablePower * Float(binCount) {
            microphone += sum(y2, to: binCount)
            error += sum(e2, to: binCount)
            count += 1
            if count == measuredBlocks {
                if error > 0 {
                    measure(approximateLog2(microphone / error + 0.001))
                    hold = 100
                }
                count = 0
                microphone = 0
                error = 0
            }
        }
        hold -= 1
        if hold == 0 {
            measured = false
            estimate = 0
            count = 0
            microphone = 0
            error = 0
        }
    }

    private mutating func measure(_ reduction: Float) {
        measured = true
        best = max(best - 0.0004, reduction)
        worst = min(worst + 0.0004, reduction)
        let quality = best > worst ? (reduction - worst) / (best - worst) : 0
        if quality > estimate { estimate = quality } else { estimate += 0.07 * (quality - estimate) }
    }
}
