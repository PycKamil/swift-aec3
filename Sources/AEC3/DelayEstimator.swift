/// Finds how long the played sound takes to reach the microphone, from block to block.
struct DelayEstimator {
    private var decimator = Decimator()
    private var filter: MatchedFilter
    private var peaks = PeakHistogram()
    private var firsts = FirstEchoHistogram()
    private var drift = ClockDrift()
    /// A delay was seen often enough to trust it.
    private var trusted = false
    private var lastDelay: Int?
    private var unchangedBlocks = 0

    private var delay: Int?
    private var delayIsTrusted = false
    private let microphone: Samples

    init(_ memory: Memory) {
        filter = MatchedFilter(memory)
        microphone = memory.floats(LowRateHistory.step)
    }

    /// The two devices run on clocks of different speed.
    var hasClockDrift: Bool { drift.found }

    /// The delay in blocks, or nil until one was found.
    mutating func update(microphone block: Samples, history: PlayedHistory) -> Int? {
        decimator.process(block, into: microphone)
        let lag = filter.update(played: history.lowRate, newest: history.lowRateNewest, microphone: microphone)
        let found = lag.flatMap { count($0) }

        if found != nil && trusted { drift.update(peaks.mostFrequent) }
        if let found, let lastDelay, found == lastDelay { unchangedBlocks += 1 } else { unchangedBlocks = 0 }
        lastDelay = found
        if unchangedBlocks > blocksPerSecond / 2 {
            // Start afresh, or the filters settle on an old echo.
            filter.reset()
            lastDelay = nil
            unchangedBlocks = 0
        }

        if let found {
            var blocks = found >> 6
            // One block more is most likely a wobble.
            if let delay, delayIsTrusted, trusted, blocks == delay + 1 { blocks = delay }
            delay = blocks
            delayIsTrusted = trusted
        }
        return delay
    }

    /// Room left before the echo, in 4 kHz samples.
    private static let headroom = 32 / Decimator.factor

    /// Returns a delay in 16 kHz samples once enough blocks agree.
    private mutating func count(_ lag: MatchedFilter.Lag) -> Int? {
        firsts.add(max(lag.first - Self.headroom, 0))
        peaks.add(max(lag.strongest - Self.headroom, 0))
        let votes = peaks.votes
        trusted = trusted || votes > 20
        guard votes > (trusted ? 20 : 5) else { return nil }
        return firsts.lag * Decimator.factor
    }
}

/// Which lags the last 250 estimates named.
struct PeakHistogram {
    private var counts = [Int32](repeating: 0, count: MatchedFilter.maxLag + 1)
    private var recent = [Int](repeating: 0, count: 250)
    private var next = 0
    private(set) var mostFrequent = -1

    var votes: Int { Int(counts[mostFrequent]) }

    mutating func add(_ lag: Int) {
        // The history starts full of zeros that were never counted, so lag 0 starts below zero.
        counts[recent[next]] -= 1
        recent[next] = lag
        counts[lag] += 1
        next = (next + 1) % recent.count
        mostFrequent = lastMaximum(counts, 0, counts.count)
    }
}

/// The same for the first sound of the echo, in blocks.
struct FirstEchoHistogram {
    /// 16 samples at 4 kHz are a block.
    private static let shift = 4

    private var counts = [Int32](repeating: 0, count: ((MatchedFilter.maxLag + 1) * Decimator.factor) >> 6)
    private var recent = [Int](repeating: -1, count: 250)
    private var next = 0
    private var updates = 0
    private var mostFrequent = 0

    var lag: Int { mostFrequent << Self.shift }

    mutating func add(_ lag: Int) {
        let block = min(lag >> Self.shift, counts.count - 1)
        if recent[next] >= 0 { counts[recent[next]] -= 1 }
        recent[next] = block
        counts[block] += 1
        next = (next + 1) % recent.count

        guard updates < 2 * blocksPerSecond else {
            mostFrequent = lastMaximum(counts, 0, counts.count)
            return
        }
        // At first a short delay is more likely than a long one.
        updates += 1
        var weight: Float = 1
        var best: Float = -1
        var start = 0
        while start + MatchedFilter.windowBlocks <= counts.count {
            let candidate = lastMaximum(counts, start, start + MatchedFilter.windowBlocks)
            let weighted = Float(counts[candidate]) * weight
            if weighted > best {
                best = weighted
                mostFrequent = candidate
            }
            weight *= 0.7
            start += MatchedFilter.windowBlocks
        }
    }
}

/// The place of the largest value; the last one on a tie.
private func lastMaximum(_ values: [Int32], _ start: Int, _ end: Int) -> Int {
    values.withUnsafeBufferPointer { values in
        var place = start
        var k = start + 1
        while k < end {
            if values[k] >= values[place] { place = k }
            k += 1
        }
        return place
    }
}

/// Notices a delay that moves steadily, one 4 kHz sample at a time.
struct ClockDrift {
    private(set) var found = false
    private var history = (0, 0)
    private var unchanged = 0

    mutating func update(_ lag: Int) {
        guard lag != history.0 else {
            unchanged += 1
            if unchanged > 7500 { found = false }
            return
        }
        unchanged = 0
        let steps = (history.0 - lag, history.1 - lag)
        if [(-1, -2), (-2, -1), (1, 2), (2, 1)].contains(where: { $0 == steps }) { found = true }
        history = (lag, history.0)
    }
}
