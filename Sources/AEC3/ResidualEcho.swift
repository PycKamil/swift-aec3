/// Estimates the echo that is still in the sound after the subtraction.
struct ResidualEcho {
    /// Power for each bin. `unbounded` believes in any reduction by the filter, `bounded` only up to a limit.
    let bounded: Samples, unbounded: Samples

    private static let minNoise: Float = 1_638_400
    /// Steady noise in what is played, which hardly echoes audibly.
    private let noise: Samples
    private var noiseHold = [Int](repeating: 50, count: binCount)
    private let reverb: Reverb
    private let played: Samples

    init(_ memory: Memory) {
        bounded = memory.floats(binCount)
        unbounded = memory.floats(binCount)
        noise = memory.floats(binCount, Self.minNoise)
        reverb = Reverb(memory)
        played = memory.floats(binCount)
    }

    /// `echo` is the power the filter subtracted.
    mutating func update(
        state: EchoState, history: PlayedHistory, echo: Samples, microphone: Samples, partitions: Int, userSpeaks: Bool
    ) {
        updateNoise(history.power(0))
        if state.echoSaturated {
            bounded.update(from: microphone, count: binCount)
            unbounded.update(from: microphone, count: binCount)
        }

        if state.filterUsable {
            if !state.echoSaturated {
                let reduction = userSpeaks ? state.reduction.normal : state.reduction.careful
                for k in 0..<binCount {
                    bounded[k] = echo[k] / reduction[k]
                    unbounded[k] = echo[k] / state.reduction.unbounded[k]
                }
            }
            reverb.update(history.power(partitions + 1), scale: state.tail.power)
        } else {
            // Without a filter the echo is taken to be as loud as what was played, or next to nothing.
            let gain: Float = state.transparent ? 0.01 * 0.01 : 1
            if !state.echoSaturated {
                estimate(from: history, delay: state.filterDelay)
                for k in 0..<binCount {
                    bounded[k] = played[k] * gain
                    unbounded[k] = played[k] * gain
                }
            }
            if state.transparent { return }
            reverb.update(history.power(state.filterDelay + 1), scale: gain)
        }
        reverb.add(to: bounded)
        reverb.add(to: unbounded)
    }

    /// The loudest of the blocks around the delay, without steady noise.
    private func estimate(from history: PlayedHistory, delay: Int) {
        played.update(repeating: 0, count: binCount)
        for age in max(delay - 1, 0)...(delay + 1) {
            let power = history.power(age)
            for k in 0..<binCount { played[k] = max(played[k], power[k]) }
        }
        let gate: Float = 27509.42
        for k in 0..<binCount {
            if gate > played[k] { played[k] = max(played[k] - 0.3 * (gate - played[k]), 0) }
            played[k] = max(played[k] - 10 * noise[k], 0)
        }
    }

    private mutating func updateNoise(_ power: Samples) {
        for k in 0..<binCount {
            if power[k] < noise[k] {
                noise[k] = power[k]
                noiseHold[k] = 0
            } else if noiseHold[k] >= 50 {
                noise[k] = max(noise[k] * 1.1, Self.minNoise)
            } else {
                noiseHold[k] += 1
            }
        }
    }
}
