/// How the settings of a filter change: over a second, in a straight line.
private struct Transition<Settings> {
    private(set) var current: Settings
    private var from: Settings
    private var to: Settings
    private var blocksLeft = 0

    init(_ settings: Settings) {
        current = settings
        from = settings
        to = settings
    }

    mutating func change(to settings: Settings) {
        from = current
        to = settings
        blocksLeft = blocksPerSecond
    }

    mutating func step(_ mix: (_ from: Settings, _ to: Settings, _ weight: Float) -> Settings) {
        guard blocksLeft > 0 else { return }
        blocksLeft -= 1
        current = blocksLeft > 0 ? mix(from, to, Float(blocksLeft) * (1 / Float(blocksPerSecond))) : to
    }
}

@inline(__always)
private func mix(_ from: Float, _ to: Float, _ weight: Float) -> Float { from * weight + to * (1 - weight) }

/// Sets how fast the refined filter learns, bin by bin, from an estimate of how wrong it still is.
struct RefinedFilterGain {
    struct Settings {
        var leakageConverged: Float
        var leakageDiverged: Float
        var errorFloor: Float = 0.001
        var errorCeiling: Float = 2
        var noiseGate: Float = 20_075_344

        static let start = Settings(leakageConverged: 0.005, leakageDiverged: 0.5)
        static let steady = Settings(leakageConverged: 0.00005, leakageDiverged: 0.05)
    }

    private var settings = Transition(Settings.start)
    /// Estimated power of the filter's error.
    private let filterError: Samples
    private let step: Samples
    private static let initialError: Float = 10_000
    private var blocksSincePoorSound = 1000
    private var blocks = 0

    init(_ memory: Memory) {
        filterError = memory.floats(binCount, Self.initialError)
        step = memory.floats(binCount)
    }

    mutating func reset() {
        filterError.update(repeating: Self.initialError, count: binCount)
        blocksSincePoorSound = 1000
        blocks = 0
        settings = Transition(.start)
    }

    mutating func settle() { settings.change(to: .steady) }

    mutating func update(
        playedPower: Samples, narrowBands: NarrowBands, output: SubtractorOutput, echoPathPower: Samples,
        partitions: Int, saturated: Bool, keepLeakageLow: Bool, into gain: Spectrum
    ) {
        blocks += 1
        settings.step { from, to, weight in
            Settings(
                leakageConverged: mix(from.leakageConverged, to.leakageConverged, weight),
                leakageDiverged: mix(from.leakageDiverged, to.leakageDiverged, weight),
                errorFloor: mix(from.errorFloor, to.errorFloor, weight),
                errorCeiling: mix(from.errorCeiling, to.errorCeiling, weight),
                noiseGate: mix(from.noiseGate, to.noiseGate, weight))
        }
        let settings = settings.current
        let refinedError = output.refinedErrorPower, coarseError = output.coarseErrorPower

        blocksSincePoorSound = narrowBands.dominate ? 1 : blocksSincePoorSound + 1
        if blocksSincePoorSound < partitions || saturated || blocks <= partitions {
            gain.clear()
        } else {
            for k in 0..<binCount {
                step[k] = playedPower[k] >= settings.noiseGate
                    ? filterError[k]
                        / (0.5 * filterError[k] * playedPower[k] + Float(partitions) * refinedError[k])
                    : 0
            }
            narrowBands.mask(step)
            for k in 0..<binCount {
                filterError[k] -= 0.5 * step[k] * playedPower[k] * filterError[k]
                gain.re[k] = step[k] * output.refinedErrorSpectrum.re[k]
                gain.im[k] = step[k] * output.refinedErrorSpectrum.im[k]
            }
        }

        for k in 0..<binCount {
            let leakage = refinedError[k] <= coarseError[k] || keepLeakageLow
                ? settings.leakageConverged : settings.leakageDiverged
            let error = filterError[k] + leakage * echoPathPower[k]
            filterError[k] = min(max(error, settings.errorFloor), settings.errorCeiling)
        }
    }
}

/// The coarse filter learns at a fixed rate: faster, and less exact.
struct CoarseFilterGain {
    struct Settings {
        var rate: Float
        var noiseGate: Float = 20_075_344

        static let start = Settings(rate: 0.9)
        static let steady = Settings(rate: 0.7)
    }

    private var settings = Transition(Settings.start)
    private let step: Samples
    private var blocksSincePoorSound = 0
    private var blocks = 0

    init(_ memory: Memory) { step = memory.floats(binCount) }

    mutating func reset() {
        blocksSincePoorSound = 0
        blocks = 0
        settings = Transition(.start)
    }

    mutating func settle() { settings.change(to: .steady) }

    mutating func update(
        playedPower: Samples, narrowBands: NarrowBands, error: Spectrum, partitions: Int, saturated: Bool,
        into gain: Spectrum
    ) {
        blocks += 1
        settings.step { from, to, weight in
            Settings(rate: mix(from.rate, to.rate, weight), noiseGate: mix(from.noiseGate, to.noiseGate, weight))
        }
        let settings = settings.current
        blocksSincePoorSound = narrowBands.dominate ? 1 : blocksSincePoorSound + 1
        guard blocksSincePoorSound >= partitions, !saturated, blocks > partitions else {
            gain.clear()
            return
        }
        for k in 0..<binCount {
            step[k] = playedPower[k] > settings.noiseGate ? settings.rate / playedPower[k] : 0
        }
        narrowBands.mask(step)
        for k in 0..<binCount {
            gain.re[k] = step[k] * error.re[k]
            gain.im[k] = step[k] * error.im[k]
        }
    }
}

/// Finds pure tones in the played sound. They say little about the room, so the filters do not learn from them.
struct NarrowBands {
    /// For how many blocks each of the bins 1…63 has stood out.
    private var counts = [Int](repeating: 0, count: 63)
    private(set) var dominate = false

    mutating func update(_ power: Samples) {
        dominate = false
        for k in 1..<64 {
            if power[k] > 3 * max(power[k - 1], power[k + 1]) {
                counts[k - 1] += 1
                if counts[k - 1] > 10 { dominate = true }
            } else {
                counts[k - 1] = 0
            }
        }
    }

    func mask(_ values: Samples) {
        for k in 1..<64 where counts[k - 1] > 5 {
            let range = k == 1 ? 0...1 : k == 63 ? 63...64 : (k - 2)...(k + 2)
            for j in range { values[j] = 0 }
        }
    }
}
