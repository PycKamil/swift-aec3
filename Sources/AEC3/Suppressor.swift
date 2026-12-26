/// Decides for each bin how far to turn the sound down, so that the echo left in it is not heard.
struct Suppressor {
    /// How much echo may stay, against the voice (`Voice`) and against the noise (`Noise`).
    private struct Limits {
        let clearBelow: Samples, silentAbove: Samples

        /// The low bins up to 5 and the high ones from 8 have their own limits; a line joins them.
        init(low: (Float, Float), high: (Float, Float), memory: Memory) {
            clearBelow = memory.floats(binCount)
            silentAbove = memory.floats(binCount)
            for k in 0..<binCount {
                let a: Float = k <= 5 ? 0 : k < 8 ? Float(k - 5) / 3 : 1
                clearBelow[k] = (1 - a) * low.0 + a * high.0
                silentAbove[k] = (1 - a) * low.1 + a * high.1
            }
        }
    }

    /// Echo below this share of the noise is not heard.
    private let hiddenByNoise: Samples
    private let normal: Limits, whileUserSpeaks: Limits

    /// The factor for each bin.
    let gain: Samples
    private let lastPower: Samples
    private let lastMicrophone: Samples, lastEcho: Samples
    private let microphone: Samples, echo: Samples
    private var average: MovingAverage
    private var speech = SpeechDetector()
    private var averagePlayed: Float = 32768 * 32768

    var userSpeaks: Bool { speech.active }

    init(_ memory: Memory) {
        normal = Limits(low: (0.3, 0.4), high: (0.07, 0.1), memory: memory)
        whileUserSpeaks = Limits(low: (1.09, 1.1), high: (0.1, 0.3), memory: memory)
        hiddenByNoise = memory.floats(binCount)
        for k in 0..<binCount {
            let a: Float = k <= 5 ? 0 : k < 8 ? Float(k - 5) / 3 : 1
            hiddenByNoise[k] = (1 - a) * 0.3 + a * 0.3
        }
        gain = memory.floats(binCount)
        lastPower = memory.floats(binCount, 1)
        lastMicrophone = memory.floats(binCount)
        lastEcho = memory.floats(binCount)
        microphone = memory.floats(binCount)
        echo = memory.floats(binCount)
        average = MovingAverage(memory)
    }

    mutating func update(
        microphone newMicrophone: Samples, residual: ResidualEcho, noise: Samples, state: EchoState,
        played: Samples, clockDrift: Bool
    ) {
        speech.update(microphone: newMicrophone, echo: residual.unbounded, noise: noise)
        let quietlyPlayed = isQuiet(played)
        average.update(newMicrophone, into: microphone)
        Self.weigh(residual.bounded, into: echo)

        let limits = speech.active ? whileUserSpeaks : normal
        let inaudible: Float = quietlyPlayed ? 4 * 64 : 64
        for k in 0..<binCount {
            // No change so fast that it is heard itself: at most twice as loud as in the last block.
            let highest = min(max(lastPower[k] * 2, 0.00001), 1)
            var lowest: Float = 0
            if !state.echoSaturated {
                lowest = echo[k] > 0 ? min(inaudible / echo[k], 1) : 1
                if k <= 5, k == 0 || lastMicrophone[k] > lastEcho[k] {
                    lowest = min(max(lowest, lastPower[k] * 0.25), 1)
                }
            }

            let toVoice = echo[k] / (microphone[k] + 1), toNoise = echo[k] / (noise[k] + 1)
            var wanted: Float = 1
            if toVoice > limits.clearBelow[k] && toNoise > hiddenByNoise[k] {
                wanted = max(
                    (limits.silentAbove[k] - toVoice) / (limits.silentAbove[k] - limits.clearBelow[k]),
                    hiddenByNoise[k] / toNoise)
            }
            gain[k] = min(max(min(wanted, highest), lowest), 1)
        }
        lastMicrophone.update(from: microphone, count: binCount)
        lastEcho.update(from: echo, count: binCount)

        gain[1] = min(gain[1], gain[2])
        gain[0] = gain[1]
        if !speech.active || clockDrift {
            // The filter knows the high bins less well, so they follow bin 16 (2 kHz).
            for k in 17..<binCount { gain[k] = min(gain[k], gain[16]) }
            gain[64] = gain[63]
        }
        lastPower.update(from: gain, count: binCount)
        squareRoot(gain)
    }

    /// Echo near the threshold of hearing counts for less.
    private static func weigh(_ echo: Samples, into weighted: Samples) {
        let floor: Float = 2 * 64
        let threshold = floor * 10
        let scale = 1 / (threshold - floor)
        for k in 0..<binCount {
            let below = (threshold - echo[k]) * scale
            weighted[k] = echo[k] < threshold ? echo[k] * max(1 - below * below, 0) : echo[k]
        }
    }

    private mutating func isQuiet(_ played: Samples) -> Bool {
        let level = energy(played), loudest = peak(played)
        let quiet = averagePlayed < 50 * 50 * 64 && loudest * loudest < 3 * averagePlayed
        averagePlayed = averagePlayed * 0.9 + level * 0.1
        return quiet
    }
}

/// Is somebody speaking, clearly louder than the echo and the noise? Judged by the bins below 2 kHz.
private struct SpeechDetector {
    private(set) var active = false
    private var evidence = 0
    private var hold = 0

    mutating func update(microphone: Samples, echo: Samples, noise: Samples) {
        let voice = sum(microphone, from: 1, to: 16)
        let echo = sum(echo, from: 1, to: 16)
        let noise = sum(noise, from: 1, to: 16)
        if echo < 0.25 * voice && voice > 30 * noise {
            evidence += 1
            if evidence >= 12 {
                hold = 50
                evidence = 12
            }
        } else {
            evidence = max(evidence - 1, 0)
        }
        if echo > 10 * voice && echo > 30 * noise { hold = 0 }
        hold = max(hold - 1, 0)
        active = hold > 0
    }
}

/// The average of the last four blocks.
private struct MovingAverage {
    private static let stored = 3
    private let memory: Samples
    private var next = 0
    private var count = 0

    init(_ memory: Memory) { self.memory = memory.floats(Self.stored * binCount) }

    mutating func update(_ input: Samples, into average: Samples) {
        let scale = 1 / Float(count + 1)
        for k in 0..<binCount {
            average[k] = (input[k] + memory[k] + memory[k + binCount] + memory[k + 2 * binCount]) * scale
        }
        (memory + next * binCount).update(from: input, count: binCount)
        next = (next + 1) % Self.stored
        count = min(count + 1, Self.stored)
    }
}

/// Applies the gains, fills up with noise, and joins the blocks.
struct Synthesis {
    private let transform: FourierTransform
    private let spectrum: Spectrum
    private let samples: Samples
    private let last: Samples

    init(transform: FourierTransform, memory: Memory) {
        self.transform = transform
        spectrum = memory.spectrum()
        samples = memory.floats(2 * blockSize)
        last = memory.floats(blockSize)
    }

    func process(_ input: Spectrum, gain: Samples, noise: Spectrum, into output: Samples) {
        for k in 0..<binCount {
            let noiseGain = (1 - gain[k] * gain[k]).squareRoot()
            spectrum.re[k] = input.re[k] * gain[k] + noiseGain * noise.re[k]
            spectrum.im[k] = input.im[k] * gain[k] + noiseGain * noise.im[k]
        }
        transform.inverse(spectrum, into: samples)
        let rising = transform.window(half: 0), falling = transform.window(half: 1)
        for k in 0..<blockSize {
            output[k] = (last[k] * falling[k] + samples[k] * rising[k]) * (1 / 64)
        }
        last.update(from: samples + blockSize, count: blockSize)
        clampToFullScale(output)
    }
}
