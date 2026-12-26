/// What the speakers played recently: blocks, their spectra, and a 4 kHz copy for the delay search.
///
/// Everything is found by age: 0 is the block handed in last. `delay` is the age of the block that
/// reaches the microphone now, and the methods count from there.
struct PlayedHistory {
    /// Long enough for the longest delay the search can find plus the room.
    private let size: Int
    private let blocks: Samples, re: Samples, im: Samples, powers: Samples
    private var newest = 0
    private let roomBlocks: Int
    private(set) var delay = 4

    let lowRate: LowRateHistory
    private(set) var lowRateNewest = 0
    private var decimator = Decimator()
    private let transform: FourierTransform

    init(roomBlocks: Int, transform: FourierTransform, memory: Memory) {
        lowRate = LowRateHistory(memory)
        size = LowRateHistory.blocks + roomBlocks + 1
        blocks = memory.floats(size * blockSize)
        re = memory.floats(size * binCount)
        im = memory.floats(size * binCount)
        powers = memory.floats(size * binCount)
        self.roomBlocks = roomBlocks
        self.transform = transform
    }

    var maxDelay: Int { size - 1 - roomBlocks }

    mutating func align(to delay: Int) { self.delay = min(delay, maxDelay) }

    mutating func add(_ block: UnsafePointer<Float>) {
        let previous = newest
        newest = newest + 1 == size ? 0 : newest + 1
        (blocks + newest * blockSize).update(from: block, count: blockSize)

        lowRateNewest = (lowRateNewest + LowRateHistory.size - LowRateHistory.step) % LowRateHistory.size
        withUnsafeTemporaryAllocation(of: Float.self, capacity: LowRateHistory.step) { low in
            decimator.process(block, into: low.baseAddress!)
            // Newest first, like the filters of the delay search.
            for k in 0..<LowRateHistory.step {
                lowRate.samples[lowRateNewest + k] = low[LowRateHistory.step - 1 - k]
            }
        }

        let spectrum = Spectrum(re: re + newest * binCount, im: im + newest * binCount)
        transform.forward(blocks + previous * blockSize, blocks + newest * blockSize, into: spectrum)
        spectrum.power(into: powers + newest * binCount)
    }

    private func slot(_ blocksEarlier: Int) -> Int {
        let slot = (newest - delay - blocksEarlier) % size
        return slot < 0 ? slot + size : slot
    }

    func block(_ blocksEarlier: Int) -> Samples { blocks + slot(blocksEarlier) * blockSize }
    func power(_ blocksEarlier: Int) -> Samples { powers + slot(blocksEarlier) * binCount }
    func spectrum(_ blocksEarlier: Int) -> Spectrum {
        let slot = slot(blocksEarlier)
        return Spectrum(re: re + slot * binCount, im: im + slot * binCount)
    }
}

/// Played sound at 4 kHz, newest sample first, in a ring.
struct LowRateHistory {
    /// Samples a block gives.
    static let step = blockSize / Decimator.factor
    static let blocks = MatchedFilter.shiftBlocks * MatchedFilter.filterCount + MatchedFilter.windowBlocks + 1
    static let size = blocks * step

    let samples: Samples

    init(_ memory: Memory) { samples = memory.floats(Self.size) }
}

/// 16 kHz to 4 kHz, without the lowest frequencies.
struct Decimator {
    static let factor = 4

    private var filters = (
        BiQuad(b: (0.0180919877, 0.00320961363, 0.0180919877), a: (-1.5183195, 0.633165865)),
        BiQuad(b: (1, -1.24550459, 1), a: (-1.49784254, 0.853586692)),
        BiQuad(b: (1, -1.4221681, 1), a: (-1.49791282, 0.969572384)),
        BiQuad(b: (0.757076375, -1.51415275, 0.757076375), a: (-1.45424359, 0.574061915))
    )

    mutating func process(_ block: UnsafePointer<Float>, into low: Samples) {
        for k in 0..<blockSize {
            let sample = filters.3.process(filters.2.process(filters.1.process(filters.0.process(block[k]))))
            if k % Self.factor == 0 { low[k / Self.factor] = sample }
        }
    }
}

struct BiQuad {
    let b: (Float, Float, Float)
    let a: (Float, Float)
    private var x: (Float, Float) = (0, 0)
    private var y: (Float, Float) = (0, 0)

    init(b: (Float, Float, Float), a: (Float, Float)) {
        self.b = b
        self.a = a
    }

    mutating func process(_ sample: Float) -> Float {
        // Fused, like the Rust version on Apple chips.
        let output = (-a.1 * y.1)
            .addingProduct(-a.0, y.0)
            .addingProduct(b.2, x.1)
            .addingProduct(b.1, x.0)
            .addingProduct(b.0, sample)
        x = (sample, x.0)
        y = (output, y.0)
        return output
    }
}
