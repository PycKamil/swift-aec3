import Foundation

/// Follows the quiet noise of the room, and makes noise like it to fill what the suppression takes out.
struct ComfortNoise {
    /// −96 dB of full scale, which the noise never falls below.
    private static let floor = 64 * powf(10, (90.30899 + -96.03406) * 0.1)

    /// Power of the room's noise.
    let power: Samples
    let noise: Spectrum

    private let smoothed: Samples
    /// Rises slowly from nothing for the first four seconds, while `power` is still too high.
    private let startPower: Samples
    private let level: Samples
    private var starting = true
    private var blocks = 0
    private var seed: UInt32 = 42

    init(_ memory: Memory) {
        power = memory.floats(binCount, 1e6)
        noise = memory.spectrum()
        smoothed = memory.floats(binCount)
        startPower = memory.floats(binCount)
        level = memory.floats(binCount)
    }

    mutating func update(_ microphone: Samples, saturated: Bool) {
        if !saturated { follow(microphone) }

        level.update(from: starting ? startPower : power, count: binCount)
        squareRoot(level)
        for k in 1..<64 {
            seed = (seed &* 69069 &+ 1) & 0x7fff_ffff
            let turn = Int(seed >> 26)
            noise.re[k] = level[k] * Self.sine[turn]
            noise.im[k] = level[k] * Self.sine[(turn + 8) & 31]
        }
    }

    private mutating func follow(_ microphone: Samples) {
        for k in 0..<binCount { smoothed[k] += 0.1 * (microphone[k] - smoothed[k]) }
        if blocks > 50 {
            // Down at once, up slowly.
            for k in 0..<binCount {
                power[k] = smoothed[k] < power[k]
                    ? (0.9 * smoothed[k] + 0.1 * power[k]) * 1.0002 : power[k] * 1.0002
            }
        }
        if starting {
            blocks += 1
            starting = blocks < 1000
            if starting {
                for k in 0..<binCount {
                    startPower[k] = power[k] > startPower[k]
                        ? startPower[k] + 0.001 * (power[k] - startPower[k]) : power[k]
                }
            }
        }
        for k in 0..<binCount {
            power[k] = max(power[k], Self.floor)
            startPower[k] = max(startPower[k], Self.floor)
        }
    }

    /// √2 · sin, in 32 steps, to the digits of the original.
    private static let sine: [Float] = {
        let quarter: [Float] = [
            0, 0.2758994, 0.5411961, 0.7856950, 1, 1.1758756, 1.3065630, 1.3870398, Float(2).squareRoot(),
        ]
        let half = quarter + quarter[1..<8].reversed()
        return half + half.map { -$0 }
    }()
}
