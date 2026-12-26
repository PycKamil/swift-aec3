/// What is known about the echo at the moment, gathered from the filters, block by block.
struct EchoState {
    private var analyzer: FilterAnalyzer
    private var transparentMode = TransparentMode()
    private(set) var reduction: EchoReduction
    private let reverb: Reverb
    private(set) var tail: TailResponse
    private let playedPower: Samples

    /// Blocks with sound that could teach the filters, since the start and since the delay changed.
    private var usefulBlocks = 0
    private var usefulBlocksSinceChange = 0
    private var starting = true
    private var convergenceSeen = false

    var saturated = false
    /// The echo itself is distorted, so nothing can be said about its power.
    private(set) var echoSaturated = false
    /// The delay left inside the filter, in blocks.
    private(set) var filterDelay = 0
    /// The filters may be trusted with the echo.
    private(set) var filterUsable = false
    /// The start ended with the last block.
    private(set) var justSettled = false

    var transparent: Bool { transparentMode.active }

    init(roomBlocks: Int, memory: Memory) {
        analyzer = FilterAnalyzer(roomBlocks: roomBlocks, memory: memory)
        reduction = EchoReduction(memory)
        reverb = Reverb(memory)
        tail = TailResponse(memory)
        playedPower = memory.floats(binCount)
    }

    mutating func reset() {
        analyzer.reset()
        saturated = false
        usefulBlocksSinceChange = 0
        starting = true
        transparentMode.reset()
        reduction.reset(delayChanged: true)
        filterUsable = false
    }

    mutating func update(
        subtractor: Subtractor, history: PlayedHistory, delayKnown: Bool, microphone: Samples, error: Samples
    ) {
        let output = subtractor.output
        analyzer.update(subtractor.response, history: history)
        filterDelay = delayKnown && usefulBlocksSinceChange < 2 * blocksPerSecond ? 0 : analyzer.delay

        let played = history.block(filterDelay)
        let active = energy(played) > activeEnergy
        if active && !saturated {
            usefulBlocks += 1
            usefulBlocksSinceChange += 1
        }

        reverb.update(history.power(filterDelay + 1), scale: 1)
        let power = history.power(filterDelay)
        for k in 0..<binCount { playedPower[k] = power[k] + reverb.power[k] }

        if justSettled { reduction.reset(delayChanged: false) }
        reduction.update(played: playedPower, microphone: microphone, error: error, converged: output.converged)

        echoSaturated = saturated
            && (filterUsable ? output.echoPeak > 20_000 : peak(played) * analyzer.gain * 10 > 32_000)

        let wasStarting = starting
        starting = Float(usefulBlocksSinceChange) < 2.5 * Float(blocksPerSecond)
        justSettled = wasStarting && !starting

        transparentMode.update(
            filterDelay: filterDelay, consistent: analyzer.consistent, converged: output.converged,
            diverged: output.diverged, played: active, saturated: saturated)

        convergenceSeen = convergenceSeen || output.converged
        filterUsable = usefulBlocks > 100 && usefulBlocksSinceChange > 50 && (delayKnown || convergenceSeen)
            && !transparent

        tail.update(
            partitions: subtractor.partitionPowers, count: subtractor.partitions, direct: filterDelay,
            quality: reduction.quality.value)
    }
}
