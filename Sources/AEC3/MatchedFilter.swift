import Accelerate

/// Looks for the played sound in the microphone: five overlapping filters at 4 kHz, each 128 ms long,
/// learn the echo. The one that predicts the microphone best tells the delay.
struct MatchedFilter {
    static let filterCount = 5
    /// Length of a filter and distance between two, in blocks.
    static let windowBlocks = 32
    static let shiftBlocks = windowBlocks * 3 / 4
    static let length = windowBlocks * LowRateHistory.step
    static let shift = shiftBlocks * LowRateHistory.step
    static let maxLag = filterCount * shift + length

    private static let learningRate: Float = 0.7
    /// Quieter sound teaches nothing.
    private static let minEnergy: Float = Float(length) * 150 * 150
    /// A filter must take away this much of the microphone's energy.
    private static let detectionThreshold: Float = 0.2

    /// In 4 kHz samples. `first` is the earliest sound of the echo, `strongest` its peak.
    struct Lag {
        var strongest: Int
        var first: Int
    }

    private let filters: Samples
    /// Error left after the first 4, 8, 12, … coefficients of a filter, smoothed over time.
    private let errors: Samples
    private let blockErrors: Samples
    private let products: Samples
    private let squares: Samples
    private static let errorCount = length / 4
    private var errorUpdates = 0
    private var lastWinner = -1

    init(_ memory: Memory) {
        filters = memory.floats(Self.filterCount * Self.length)
        errors = memory.floats(Self.filterCount * Self.errorCount, 1)
        blockErrors = memory.floats(Self.errorCount)
        products = memory.floats(Self.length)
        squares = memory.floats(Self.length)
    }

    func reset() { filters.update(repeating: 0, count: Self.filterCount * Self.length) }

    mutating func update(played: LowRateHistory, newest: Int, microphone: Samples) -> Lag? {
        let microphoneEnergy = energy(microphone, LowRateHistory.step)
        var bestError = microphoneEnergy
        var winner = -1
        var winnerLag = 0
        var previousLag: Int?

        for n in 0..<Self.filterCount {
            let filter = filters + n * Self.length
            let start = (newest + n * Self.shift + LowRateHistory.step - 1) % LowRateHistory.size
            let (error, learned) = learn(
                filter, played: played.samples, start: start, microphone: microphone, trackErrors: n == lastWinner)

            let peak = Self.peakIndex(filter)
            let reliable = peak > 2 && peak < Self.length - 10 && error < Self.detectionThreshold * microphoneEnergy
            let lag = peak + n * Self.shift
            if learned && reliable && error < bestError {
                bestError = error
                // Two neighbours that agree: the earlier one has more room after the peak.
                winner = previousLag == lag ? n - 1 : n
                winnerLag = lag
            }
            previousLag = lag
        }

        guard winner >= 0 else { return nil }
        var result = Lag(strongest: winnerLag, first: winnerLag)
        if lastWinner == winner {
            let errors = errors + winner * Self.errorCount
            if microphoneEnergy > 1 {
                smooth(errors, by: 1 / microphoneEnergy)
                errorUpdates += 1
            }
            if errorUpdates >= 50 {
                result.first = Self.firstLag(errors, winnerLag - winner * Self.shift) + winner * Self.shift
            }
        }
        lastWinner = winner
        return result
    }

    /// One pass of normalised least mean squares over the block. Returns the error energy and whether it learned.
    private func learn(
        _ filter: Samples, played: Samples, start: Int, microphone: Samples, trackErrors: Bool
    ) -> (error: Float, learned: Bool) {
        if trackErrors { blockErrors.update(repeating: 0, count: Self.errorCount) }
        var start = start
        var errorEnergy: Float = 0
        var learned = false

        for i in 0..<LowRateHistory.step {
            let sample = microphone[i]
            // The ring wraps after `first` samples.
            let first = min(Self.length, LowRateHistory.size - start), second = Self.length - first
            let recent = played + start
            multiply(recent, filter, into: products, first)
            multiply(recent, recent, into: squares, first)
            multiply(played, filter + first, into: products + first, second)
            multiply(played, played, into: squares + first, second)

            var predicted: Float = 0
            var playedEnergy = LaneSum()
            if trackErrors {
                playedEnergy.add(squares, Self.length)
                var k = 0
                while k < Self.length {
                    predicted += (products[k] + products[k + 1]) + (products[k + 2] + products[k + 3])
                    let error = predicted - sample
                    blockErrors[k >> 2] += error * error
                    k += 4
                }
            } else {
                playedEnergy.add(squares, first)
                playedEnergy.add(squares + first, second)
                var prediction = LaneSum()
                prediction.add(products, first)
                prediction.add(products + first, second)
                predicted = prediction.total
            }

            let error = sample - predicted
            errorEnergy += error * error
            let energy = playedEnergy.total
            let saturated = abs(sample) >= 32000
            if energy > Self.minEnergy && !saturated {
                var step = Self.learningRate * error / energy
                vDSP_vsmul(recent, 1, &step, products, 1, vDSP_Length(first))
                vDSP_vsmul(played, 1, &step, products + first, 1, vDSP_Length(second))
                add(products, to: filter, Self.length)
                learned = true
            }
            start = start == 0 ? LowRateHistory.size - 1 : start - 1
        }
        return (errorEnergy, learned)
    }

    private func smooth(_ errors: Samples, by scale: Float) {
        for k in 0..<Self.errorCount {
            let error = blockErrors[k] * scale
            if error < errors[k] { errors[k] = error } else { errors[k] += 0.015 * (error - errors[k]) }
        }
    }

    /// The largest coefficient. On a tie an even place wins over an odd one, as in the original.
    private static func peakIndex(_ filter: Samples) -> Int {
        var evenPeak = filter[0] * filter[0], oddPeak = filter[1] * filter[1]
        var even = 0, odd = 1
        var k = 2
        while k < length - 1 {
            let evenSquare = filter[k] * filter[k], oddSquare = filter[k + 1] * filter[k + 1]
            if evenSquare > evenPeak {
                evenPeak = evenSquare
                even = k
            }
            if oddSquare > oddPeak {
                oddPeak = oddSquare
                odd = k + 1
            }
            k += 2
        }
        return oddPeak > evenPeak ? odd : even
    }

    /// Walks back from the peak while the coefficients there already explain half of the sound.
    private static func firstLag(_ errors: Samples, _ peak: Int) -> Int {
        var lag = peak
        var k = min(peak / 4, errorCount) - 1
        while k >= 0 && errors[k] <= 0.5 {
            lag = (k + 1) * 4 - 1
            k -= 1
        }
        return lag
    }
}
