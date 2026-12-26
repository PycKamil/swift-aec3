/// The echo path as a filter in partitions of one block each, applied and adapted in the frequency domain.
struct AdaptiveFilter {
    private let re: Samples, im: Samples
    private let maxSize: Int
    /// Partitions in use. After the start the filter grows over a second.
    private(set) var size: Int
    private var targetSize: Int
    private var oldSize: Int
    private var blocksOfChange = 0
    private var nextToConstrain = 0
    private let transform: FourierTransform
    private let products: Samples

    init(maxSize: Int, size: Int, transform: FourierTransform, memory: Memory) {
        re = memory.floats(maxSize * binCount)
        im = memory.floats(maxSize * binCount)
        self.maxSize = maxSize
        self.size = size
        targetSize = size
        oldSize = size
        self.transform = transform
        products = memory.floats(64)
    }

    private func partition(_ p: Int) -> Spectrum { Spectrum(re: re + p * binCount, im: im + p * binCount) }

    private func clear(_ partitions: Range<Int>) {
        for p in partitions { partition(p).clear() }
    }

    func resetUnused() { if size < maxSize { clear(size..<maxSize) } }

    mutating func setSize(_ newSize: Int, now: Bool) {
        targetSize = newSize
        guard now else {
            blocksOfChange = blocksPerSecond
            return
        }
        blocksOfChange = 0
        oldSize = newSize
        changeSize(to: newSize)
    }

    private mutating func changeSize(to newSize: Int) {
        if size < newSize { clear(size..<newSize) }
        size = newSize
        nextToConstrain = min(nextToConstrain, size - 1)
    }

    /// Predicts the echo in the current block.
    func filter(_ history: PlayedHistory, into echo: Spectrum) {
        echo.clear()
        let sr = echo.re, si = echo.im
        for p in 0..<size {
            let x = history.spectrum(p), h = partition(p)
            accumulate(x.re, h.re, sr)
            accumulate(x.im, h.im, sr, minus: true)
            accumulate(x.re, h.im, si)
            accumulate(x.im, h.re, si)
            sr[64] += x.re[64] * h.re[64] - x.im[64] * h.im[64]
            si[64] += x.re[64] * h.im[64] + x.im[64] * h.re[64]
        }
    }

    /// Takes a step along `gain` and constrains one partition. `response`, 64 samples a partition, follows.
    mutating func adapt(_ history: PlayedHistory, gain: Spectrum, response: ImpulseResponse? = nil) {
        if blocksOfChange > 0 {
            blocksOfChange -= 1
            let left = Float(blocksOfChange) * (1 / Float(blocksPerSecond))
            changeSize(to: Int(Float(oldSize) * left + Float(targetSize) * (1 - left)))
        } else {
            changeSize(to: targetSize)
            oldSize = targetSize
        }

        for p in 0..<size {
            let x = history.spectrum(p), h = partition(p)
            accumulate(x.re, gain.re, h.re)
            accumulate(x.im, gain.im, h.re)
            accumulate(x.re, gain.im, h.im)
            accumulate(x.im, gain.re, h.im, minus: true)
            h.re[64] += x.re[64] * gain.re[64] + x.im[64] * gain.im[64]
            h.im[64] += x.re[64] * gain.im[64] - x.im[64] * gain.re[64]
        }

        response?.resize(partitions: size)
        transform.constrain(
            partition(nextToConstrain), response: response.map { $0.samples + nextToConstrain * blockSize })
        nextToConstrain = nextToConstrain < size - 1 ? nextToConstrain + 1 : 0
    }

    /// Adds or takes away the products of the first 64 bins.
    @inline(__always)
    private func accumulate(_ a: Samples, _ b: Samples, _ total: Samples, minus: Bool = false) {
        multiply(a, b, into: products, 64)
        if minus { subtract(products, from: total, 64) } else { add(products, to: total, 64) }
    }

    /// The power of each partition, 65 bins a partition.
    func powers(into powers: Samples) {
        for p in 0..<size { partition(p).power(into: powers + p * binCount) }
    }

    func scale(by factor: Float) {
        for k in 0..<(maxSize * binCount) {
            re[k] *= factor
            im[k] *= factor
        }
    }

    func copy(from other: AdaptiveFilter) {
        let count = min(size, other.size) * binCount
        re.update(from: other.re, count: count)
        im.update(from: other.im, count: count)
    }
}

/// A filter as samples in time. Its length follows the filter's.
final class ImpulseResponse {
    let samples: Samples
    private(set) var count: Int

    init(partitions: Int, memory: Memory) {
        count = partitions * blockSize
        samples = memory.floats(count)
    }

    func resize(partitions: Int) {
        let newCount = partitions * blockSize
        if newCount > count { (samples + count).update(repeating: 0, count: newCount - count) }
        count = newCount
    }
}
