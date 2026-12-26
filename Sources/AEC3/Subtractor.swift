/// What the two filters left of a block.
struct SubtractorOutput {
    let refinedEcho: Samples, coarseEcho: Samples
    let refinedError: Samples, coarseError: Samples
    let refinedErrorSpectrum: Spectrum
    let refinedErrorPower: Samples, coarseErrorPower: Samples

    fileprivate(set) var refinedEchoEnergy: Float = 0
    fileprivate(set) var coarseEchoEnergy: Float = 0
    fileprivate(set) var refinedErrorEnergy: Float = 0
    fileprivate(set) var coarseErrorEnergy: Float = 0
    fileprivate(set) var microphoneEnergy: Float = 0
    fileprivate(set) var echoPeak: Float = 0

    fileprivate init(_ memory: Memory) {
        refinedEcho = memory.floats(blockSize)
        coarseEcho = memory.floats(blockSize)
        refinedError = memory.floats(blockSize)
        coarseError = memory.floats(blockSize)
        refinedErrorSpectrum = memory.spectrum()
        refinedErrorPower = memory.floats(binCount)
        coarseErrorPower = memory.floats(binCount)
    }

    fileprivate mutating func measure(_ microphone: Samples) {
        microphoneEnergy = energy(microphone)
        refinedErrorEnergy = energy(refinedError)
        coarseErrorEnergy = energy(coarseError)
        refinedEchoEnergy = energy(refinedEcho)
        coarseEchoEnergy = energy(coarseEcho)
        echoPeak = max(peak(refinedEcho), peak(coarseEcho))
    }

    /// The refined filter's result is normally better. The coarse one wins when the echo path has just changed.
    var refinedIsBetter: Bool {
        if coarseErrorEnergy < 0.9 * refinedErrorEnergy, microphoneEnergy > level(30),
            refinedEchoEnergy > level(60) || coarseEchoEnergy > level(60)
        {
            return false
        }
        return !(coarseErrorEnergy < refinedErrorEnergy && microphoneEnergy < refinedErrorEnergy)
    }

    var converged: Bool {
        microphoneEnergy > level(50)
            && (refinedErrorEnergy < 0.5 * microphoneEnergy || coarseErrorEnergy < 0.05 * microphoneEnergy)
    }

    var diverged: Bool {
        min(refinedErrorEnergy, coarseErrorEnergy) > 1.5 * microphoneEnergy && microphoneEnergy > level(30)
    }

    /// The energy of a block with this amplitude in 16-bit steps.
    private func level(_ amplitude: Float) -> Float { amplitude * amplitude * Float(blockSize) }
}

/// Subtracts the predicted echo with two filters: a refined one, exact and slow, and a coarse one that
/// follows quickly and helps the refined one out when it is lost.
struct Subtractor {
    /// Partitions before the first two and a half seconds of sound have passed.
    static let startSize = 12

    private let transform: FourierTransform
    private let roomBlocks: Int
    private var refined: AdaptiveFilter
    private var coarse: AdaptiveFilter
    private var refinedGain: RefinedFilterGain
    private var coarseGain: CoarseFilterGain
    private var misadjustment = Misadjustment()
    private var blocksCoarseWasWorse = 0
    private var blocksSinceCopy = 0

    private(set) var output: SubtractorOutput
    /// The refined filter: power of each partition, and samples in time.
    let partitionPowers: Samples
    private var measuredPartitions = 0
    let response: ImpulseResponse
    var partitions: Int { refined.size }

    private let playedPower: Samples, echoPathPower: Samples
    private let echo: Spectrum, coarseErrorSpectrum: Spectrum, gain: Spectrum
    private let work: Samples

    init(roomBlocks: Int, transform: FourierTransform, memory: Memory) {
        self.transform = transform
        self.roomBlocks = roomBlocks
        refined = AdaptiveFilter(maxSize: roomBlocks, size: Self.startSize, transform: transform, memory: memory)
        coarse = AdaptiveFilter(maxSize: roomBlocks, size: Self.startSize, transform: transform, memory: memory)
        refinedGain = RefinedFilterGain(memory)
        coarseGain = CoarseFilterGain(memory)
        output = SubtractorOutput(memory)
        partitionPowers = memory.floats(roomBlocks * binCount)
        response = ImpulseResponse(partitions: roomBlocks, memory: memory)
        playedPower = memory.floats(binCount)
        echoPathPower = memory.floats(binCount)
        echo = memory.spectrum()
        coarseErrorSpectrum = memory.spectrum()
        gain = memory.spectrum()
        work = memory.floats(2 * blockSize)
    }

    /// The delay changed: the filters keep what they know but learn quickly again.
    mutating func reset() {
        refined.resetUnused()
        coarse.resetUnused()
        refinedGain.reset()
        coarseGain.reset()
        refined.setSize(Self.startSize, now: true)
        coarse.setSize(Self.startSize, now: true)
    }

    /// The start is over: longer filters, smaller steps.
    mutating func settle() {
        refinedGain.settle()
        coarseGain.settle()
        refined.setSize(roomBlocks, now: false)
        coarse.setSize(roomBlocks, now: false)
    }

    mutating func process(microphone: Samples, history: PlayedHistory, narrowBands: NarrowBands, saturated: Bool) {
        playedPower.update(repeating: 0, count: binCount)
        for p in 0..<refined.size { add(history.power(p), to: playedPower, binCount) }

        refined.filter(history, into: echo)
        predict(from: microphone, echo: output.refinedEcho, error: output.refinedError)
        coarse.filter(history, into: echo)
        predict(from: microphone, echo: output.coarseEcho, error: output.coarseError)
        output.measure(microphone)

        let scale = misadjustment.update(output)
        if let scale {
            refined.scale(by: scale)
            for k in 0..<response.count { response.samples[k] *= scale }
            for k in 0..<blockSize {
                output.refinedEcho[k] *= scale
                output.refinedError[k] = microphone[k] - output.refinedEcho[k]
            }
        }

        transform.forwardZeroPadded(output.refinedError, into: output.refinedErrorSpectrum)
        transform.forwardZeroPadded(output.coarseError, into: coarseErrorSpectrum)
        coarseErrorSpectrum.power(into: output.coarseErrorPower)
        output.refinedErrorSpectrum.power(into: output.refinedErrorPower)

        if scale == nil {
            echoPathPower.update(repeating: 0, count: binCount)
            // Of the block before: after a change of delay that can be more partitions than now.
            for p in 0..<measuredPartitions { add(partitionPowers + p * binCount, to: echoPathPower, binCount) }
            refinedGain.update(
                playedPower: playedPower, narrowBands: narrowBands, output: output, echoPathPower: echoPathPower,
                partitions: refined.size, saturated: saturated, keepLeakageLow: blocksSinceCopy > 0, into: gain)
        } else {
            gain.clear()
        }
        refined.adapt(history, gain: gain, response: response)
        refined.powers(into: partitionPowers)
        measuredPartitions = refined.size

        blocksCoarseWasWorse = output.refinedErrorEnergy < output.coarseErrorEnergy ? blocksCoarseWasWorse + 1 : 0
        let copy = blocksCoarseWasWorse == 5
        if copy {
            blocksCoarseWasWorse = 0
            coarse.copy(from: refined)
        }
        coarseGain.update(
            playedPower: playedPower, narrowBands: narrowBands,
            error: copy ? output.refinedErrorSpectrum : coarseErrorSpectrum,
            partitions: coarse.size, saturated: saturated, into: gain)
        blocksSinceCopy = copy ? 25 : max(blocksSinceCopy - 1, 0)
        coarse.adapt(history, gain: gain)
        clampToFullScale(output.refinedError)
    }

    private func predict(from microphone: Samples, echo echoSamples: Samples, error: Samples) {
        transform.inverse(echo, into: work)
        var k = 0
        while k < blockSize {
            echoSamples[k] = 1 / 64 * work[k + 64]
            error[k] = microphone[k] - echoSamples[k]
            k += 1
        }
    }
}

/// Notices a refined filter that is far too loud and says by how much to scale it.
private struct Misadjustment {
    private static let blocks = 4
    private var count = 0
    private var error: Float = 0
    private var microphone: Float = 0
    private var ratio: Float = 0
    private var hold = 0

    mutating func update(_ output: SubtractorOutput) -> Float? {
        error += output.refinedErrorEnergy
        microphone += output.microphoneEnergy
        count += 1
        if count == Self.blocks {
            let samples = Float(Self.blocks * blockSize)
            if microphone > 200 * 200 * samples {
                let newRatio = error / microphone
                hold = error > 7500 * 7500 * samples ? 4 : max(hold - 1, 0)
                if newRatio < ratio || hold > 0 { ratio += 0.1 * (newRatio - ratio) }
            }
            error = 0
            microphone = 0
            count = 0
        }
        guard ratio > 10 else { return nil }
        let scale = 2 / ratio.squareRoot()
        self = Misadjustment()
        return scale
    }
}
