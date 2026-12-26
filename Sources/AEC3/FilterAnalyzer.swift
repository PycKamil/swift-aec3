/// Reads the refined filter: where the echo starts, how loud it is, and whether that stays the same.
/// Looks at one block of the filter at a time.
struct FilterAnalyzer {
    private let highPassed: ImpulseResponse
    private var first = 0
    private var last = 0
    private var peakIndex = 0
    private var blocks = 0
    private var consistency = Consistency()

    /// The delay left inside the filter, in blocks.
    private(set) var delay = 0
    private(set) var gain: Float = 1
    private(set) var consistent = false

    init(roomBlocks: Int, memory: Memory) { highPassed = ImpulseResponse(partitions: roomBlocks, memory: memory) }

    mutating func reset() {
        blocks = 0
        first = 0
        last = 0
        peakIndex = 0
        gain = 1
        delay = 0
        consistency = Consistency()
    }

    mutating func update(_ response: ImpulseResponse, history: PlayedHistory) {
        blocks += 1
        let count = response.count
        first = last >= count - 1 ? 0 : last + 1
        last = min(first + blockSize - 1, count - 1)

        highPassed.resize(partitions: count / blockSize)
        let h = highPassed.samples, r = response.samples
        for k in first...last {
            h[k] = k < 2 ? 0 : r[k] * 0.7929742 + r[k - 1] * -0.36072128 + r[k - 2] * -0.47047766
        }

        peakIndex = min(peakIndex, count - 1)
        var largest = h[peakIndex] * h[peakIndex]
        for k in first...last where h[k] * h[k] > largest {
            peakIndex = k
            largest = h[k] * h[k]
        }
        delay = peakIndex / blockSize

        let level = abs(h[peakIndex])
        gain = blocks > 5 * blocksPerSecond && consistent ? level : gain != 0 ? max(gain, level) : 0
        consistent = consistency.update(
            h, count: count, first: first, last: last, peak: peakIndex, delay: delay,
            played: history.block(delay))
    }
}

/// Counts the blocks in which the filter kept one clear peak at the same place.
private struct Consistency {
    private var clearPeak = false
    private var floor: Float = 0
    private var secondPeak: Float = 0
    /// Everything outside this range around the peak counts as floor.
    private var low = 0
    private var high = 0
    private var count = 0
    private var delay = -10

    mutating func update(
        _ h: Samples, count length: Int, first: Int, last: Int, peak: Int, delay newDelay: Int, played: Samples
    ) -> Bool {
        if first == 0 {
            floor = 0
            secondPeak = 0
            low = max(peak - 64, 0)
            high = peak > length - 129 ? 0 : peak + 128
        }
        var k = first
        while k < min(last + 1, low) {
            floor += abs(h[k])
            secondPeak = max(secondPeak, abs(h[k]))
            k += 1
        }
        k = max(high, first)
        while k <= last {
            floor += abs(h[k])
            secondPeak = max(secondPeak, abs(h[k]))
            k += 1
        }
        if last == length - 1 {
            let level = abs(h[peak])
            clearPeak = level > 10 * (floor / Float(low + length - high)) && level > 2 * secondPeak
        }
        if clearPeak {
            if delay == newDelay {
                if energy(played) > activeEnergy { count += 1 }
            } else {
                count = 0
                delay = newDelay
            }
        }
        return Float(count) > 1.5 * Float(blocksPerSecond)
    }
}

/// A block louder than this can teach the filters something.
let activeEnergy: Float = 100 * 100 * Float(blockSize)
