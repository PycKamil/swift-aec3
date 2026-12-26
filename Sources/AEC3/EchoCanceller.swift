/// Takes the sound the computer plays out of what its microphone hears.
///
/// WebRTC's echo canceller AEC3 for one microphone and one played signal at 16 kHz. Hand in both, block by
/// block. It finds the delay between the two by itself (up to about 600 ms) and learns the echo of the room.
///
/// Not safe to use from two threads at once.
public final class EchoCanceller {
    /// Samples in a block: 4 ms.
    public static let blockLength = blockSize
    public static let sampleRate = 16_000
    /// The output comes this many samples after the input.
    public static let latency = blockSize

    /// The larger scale of 16-bit samples, which every threshold is written for.
    private static let fullScale: Float = 32_768

    private let memory: Memory
    private let transform: FourierTransform
    private var history: PlayedHistory
    private var delayEstimator: DelayEstimator
    private var narrowBands = NarrowBands()
    private var subtractor: Subtractor
    private var state: EchoState
    private var residual: ResidualEcho
    private var comfortNoise: ComfortNoise
    private var suppressor: Suppressor
    private let synthesis: Synthesis
    private var delay: Int?
    private var refinedWasUsed = true

    private let played: Samples, microphone: Samples, subtracted: Samples
    private let waiting: Samples
    private let lastMicrophone: Samples, lastSubtracted: Samples
    private let microphoneSpectrum: Spectrum, errorSpectrum: Spectrum
    private let microphonePower: Samples, errorPower: Samples, echoPower: Samples

    /// `roomBlocks` is how much echo the filters can hold, in blocks of 4 ms: a larger room needs more,
    /// and more takes longer to learn.
    public init(roomBlocks: Int = 30) {
        precondition(roomBlocks >= Subtractor.startSize, "at least \(Subtractor.startSize) blocks")
        memory = Memory()
        transform = FourierTransform(memory)
        history = PlayedHistory(roomBlocks: roomBlocks, transform: transform, memory: memory)
        delayEstimator = DelayEstimator(memory)
        subtractor = Subtractor(roomBlocks: roomBlocks, transform: transform, memory: memory)
        state = EchoState(roomBlocks: roomBlocks, memory: memory)
        residual = ResidualEcho(memory)
        comfortNoise = ComfortNoise(memory)
        suppressor = Suppressor(memory)
        synthesis = Synthesis(transform: transform, memory: memory)
        played = memory.floats(blockSize)
        microphone = memory.floats(blockSize)
        subtracted = memory.floats(blockSize)
        waiting = memory.floats(blockSize)
        lastMicrophone = memory.floats(blockSize)
        lastSubtracted = memory.floats(blockSize)
        microphoneSpectrum = memory.spectrum()
        errorSpectrum = memory.spectrum()
        microphonePower = memory.floats(binCount)
        errorPower = memory.floats(binCount)
        echoPower = memory.floats(binCount)
    }

    /// One block in, two out, each `blockLength` samples between −1 and 1.
    ///
    /// - Parameters:
    ///   - microphone: What the microphone heard.
    ///   - played: What was played at about that time. Never later than its echo.
    ///   - subtracted: The microphone without the predicted echo. Leaves a voice as it was, and some echo.
    ///   - turnedDown: The same with the rest of the echo turned down, which also dampens a voice over it.
    public func process(
        microphone input: UnsafePointer<Float>, played playedInput: UnsafePointer<Float>,
        subtracted subtractedOutput: UnsafeMutablePointer<Float>, turnedDown: UnsafeMutablePointer<Float>
    ) {
        var clipped = false
        for k in 0..<blockSize {
            clipped = clipped || abs(input[k]) >= 0.998
            microphone[k] = input[k] * Self.fullScale
            played[k] = playedInput[k] * Self.fullScale
        }

        history.add(played)
        state.saturated = clipped
        if let found = delayEstimator.update(microphone: microphone, history: history), found != delay {
            delay = found
            history.align(to: found)
            subtractor.reset()
            state.reset()
        }

        subtract()
        suppress(into: turnedDown)

        // The suppressed sound comes a block late, so the other one waits for it.
        for k in 0..<blockSize {
            subtractedOutput[k] = waiting[k]
            waiting[k] = subtracted[k] * (1 / Self.fullScale)
            turnedDown[k] *= 1 / Self.fullScale
        }
    }

    /// A whole recording at once. Both signals must have the same length; the end that does not fill a block
    /// is dropped.
    public func process(microphone: [Float], played: [Float]) -> (subtracted: [Float], turnedDown: [Float]) {
        precondition(microphone.count == played.count, "as much played sound as microphone sound")
        let count = microphone.count / blockSize * blockSize
        var subtracted = [Float](repeating: 0, count: count)
        var turnedDown = subtracted
        microphone.withUnsafeBufferPointer { microphone in
            played.withUnsafeBufferPointer { played in
                subtracted.withUnsafeMutableBufferPointer { subtracted in
                    turnedDown.withUnsafeMutableBufferPointer { turnedDown in
                        for start in stride(from: 0, to: count, by: blockSize) {
                            process(
                                microphone: microphone.baseAddress! + start, played: played.baseAddress! + start,
                                subtracted: subtracted.baseAddress! + start,
                                turnedDown: turnedDown.baseAddress! + start)
                        }
                    }
                }
            }
        }
        return (subtracted, turnedDown)
    }

    private func subtract() {
        narrowBands.update(history.power(state.filterDelay))
        if state.justSettled { subtractor.settle() }
        subtractor.process(
            microphone: microphone, history: history, narrowBands: narrowBands, saturated: state.saturated)

        let output = subtractor.output
        let refined = output.refinedIsBetter
        let from = refinedWasUsed ? output.refinedError : output.coarseError
        let to = refined ? output.refinedError : output.coarseError
        subtracted.update(from: to, count: blockSize)
        if refined != refinedWasUsed {
            // Cross-fade, so that the change does not click.
            for k in 0..<30 {
                let a = Float(k + 1) * (1 / 31)
                subtracted[k] = a * to[k] + (1 - a) * from[k]
            }
        }
        refinedWasUsed = refined
    }

    private func suppress(into output: Samples) {
        transform.forwardWindowed(lastMicrophone, microphone, into: microphoneSpectrum)
        transform.forwardWindowed(lastSubtracted, subtracted, into: errorSpectrum)
        for k in 0..<binCount {
            let re = microphoneSpectrum.re[k] - errorSpectrum.re[k]
            let im = microphoneSpectrum.im[k] - errorSpectrum.im[k]
            echoPower[k] = re * re + im * im
        }
        microphoneSpectrum.power(into: microphonePower)
        errorSpectrum.power(into: errorPower)

        state.update(
            subtractor: subtractor, history: history, delayKnown: delay != nil, microphone: microphonePower,
            error: errorPower)
        residual.update(
            state: state, history: history, echo: echoPower, microphone: microphonePower,
            partitions: subtractor.partitions, userSpeaks: suppressor.userSpeaks)

        let usable = state.filterUsable
        if usable {
            for k in 0..<binCount { errorPower[k] = min(errorPower[k], microphonePower[k]) }
        }
        let power = usable ? errorPower : microphonePower
        comfortNoise.update(power, saturated: state.saturated)
        suppressor.update(
            microphone: power, residual: residual, noise: comfortNoise.power, state: state, played: history.block(0),
            clockDrift: delayEstimator.hasClockDrift)
        synthesis.process(
            usable ? errorSpectrum : microphoneSpectrum, gain: suppressor.gain, noise: comfortNoise.noise, into: output)
    }
}
