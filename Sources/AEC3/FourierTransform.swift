/// The 128-point real transform (Ooura's split of a 64-point complex one).
///
/// Packed layout: `[re 0, re 64, re 1, im 1, re 2, im 2, …]`. The inverse is not scaled: divide by 64.
struct FourierTransform {
    /// Turn factors of the 16 radix-4 butterflies: once, twice and three times the angle.
    private let once: Spectrum, twice: Spectrum, thrice: Spectrum
    /// Half a cosine wave, to split the complex transform into the real one.
    private let halfCosine: Samples
    private let hann: Samples
    private let rootHann: Samples
    private let work: Samples

    init(_ memory: Memory) {
        func table(_ values: [Float]) -> Samples {
            let samples = memory.floats(values.count)
            for (k, value) in values.enumerated() { samples[k] = value }
            return samples
        }
        once = Spectrum(re: table(Self.onceRe), im: table(Self.onceIm))
        twice = Spectrum(re: table(Self.twiceRe), im: table(Self.twiceIm))
        thrice = Spectrum(re: table(Self.thriceRe), im: table(Self.thriceIm))
        halfCosine = table(Self.halfCosineValues)
        hann = table(Self.hannHalf + Self.hannHalf.reversed())
        rootHann = table((0..<128).map { Self.rootHannQuarter[$0 <= 64 ? $0 : 128 - $0] })
        work = memory.floats(128)
    }

    // MARK: Blocks to spectra and back

    /// Two blocks, the older one first.
    func forward(_ old: UnsafePointer<Float>, _ new: UnsafePointer<Float>, into spectrum: Spectrum) {
        work.update(from: old, count: 64)
        (work + 64).update(from: new, count: 64)
        unpack(into: spectrum)
    }

    /// Two blocks under a square-root Hann window; `old` then becomes `new`.
    func forwardWindowed(_ old: Samples, _ new: UnsafePointer<Float>, into spectrum: Spectrum) {
        var k = 0
        while k < 64 {
            work[k] = old[k] * rootHann[k]
            work[k + 64] = new[k] * rootHann[k + 64]
            k += 1
        }
        unpack(into: spectrum)
        old.update(from: new, count: 64)
    }

    /// A block under a Hann window, after 64 zeros.
    func forwardZeroPadded(_ block: UnsafePointer<Float>, into spectrum: Spectrum) {
        var k = 0
        while k < 64 {
            work[k] = 0
            work[k + 64] = block[k] * hann[k]
            k += 1
        }
        unpack(into: spectrum)
    }

    /// 128 samples, 64 times too large.
    func inverse(_ spectrum: Spectrum, into samples: Samples) {
        samples[0] = spectrum.re[0]
        samples[1] = spectrum.re[64]
        var k = 1
        while k < 64 {
            samples[2 * k] = spectrum.re[k]
            samples[2 * k + 1] = spectrum.im[k]
            k += 1
        }
        inverse(samples)
    }

    /// Keeps only the first 64 samples of a filter partition: the rest is circular wrap-around.
    /// `response` gets those samples.
    func constrain(_ spectrum: Spectrum, response: Samples?) {
        let samples = work
        inverse(spectrum, into: samples)
        var k = 0
        while k < 64 {
            samples[k] *= 1 / 64
            samples[k + 64] = 0
            k += 1
        }
        response?.update(from: samples, count: 64)
        unpack(into: spectrum)
    }

    /// One half of the synthesis window: 0 rises, 1 falls.
    func window(half: Int) -> Samples { rootHann + 64 * half }

    private func unpack(into spectrum: Spectrum) {
        forward(work)
        spectrum.re[0] = work[0]
        spectrum.re[64] = work[1]
        spectrum.im[0] = 0
        spectrum.im[64] = 0
        var k = 1
        while k < 64 {
            spectrum.re[k] = work[2 * k]
            spectrum.im[k] = work[2 * k + 1]
            k += 1
        }
    }

    // MARK: The transform

    func forward(_ a: Samples) {
        reorder(a)
        firstStages(a)
        var j = 0
        while j < 32 {
            butterfly(a, j, 32, inverse: false)
            j += 2
        }
        split(a, sign: 1)
        let difference = a[0] - a[1]
        a[0] += a[1]
        a[1] = difference
    }

    func inverse(_ a: Samples) {
        a[1] = 0.5 * (a[0] - a[1])
        a[0] -= a[1]
        a[1] = -a[1]
        split(a, sign: -1)
        a[65] = -a[65]
        reorder(a)
        firstStages(a)
        var j = 0
        while j < 32 {
            butterfly(a, j, 32, inverse: true)
            j += 2
        }
    }

    /// Bit reversal, in place.
    private func reorder(_ a: Samples) {
        @inline(__always) func swap(_ j: Int, _ k: Int) {
            let re = a[j], im = a[j + 1]
            a[j] = a[k]
            a[j + 1] = a[k + 1]
            a[k] = re
            a[k + 1] = im
        }
        @inline(__always) func offset(_ k: Int) -> Int { ((k & 1) << 6) | ((k & 2) << 4) }
        var k = 0
        while k < 4 {
            var j = 0
            while j < k {
                let j1 = 2 * j + offset(k), k1 = 2 * k + offset(j)
                swap(j1, k1)
                swap(j1 + 8, k1 + 16)
                swap(j1 + 16, k1 + 8)
                swap(j1 + 24, k1 + 24)
                j += 1
            }
            let j1 = 2 * k + 8 + offset(k)
            swap(j1, j1 + 8)
            k += 1
        }
    }

    private func firstStages(_ a: Samples) {
        var group = 0
        while group < 16 {
            butterfly(a, 8 * group, 2, turn: group)
            group += 1
        }
        var j = 0
        while j < 8 {
            butterfly(a, j, 8, inverse: false)
            eighthTurnButterfly(a, j + 32)
            butterfly(a, j + 64, 8, turn: 2)
            butterfly(a, j + 96, 8, turn: 3)
            j += 2
        }
    }

    /// Four complex numbers, `step` floats apart, without turning.
    @inline(__always)
    private func butterfly(_ a: Samples, _ j: Int, _ step: Int, inverse: Bool) {
        let j1 = j + step, j2 = j1 + step, j3 = j2 + step
        let x0r = a[j] + a[j1], x0i = a[j + 1] + a[j1 + 1]
        let x1r = a[j] - a[j1], x1i = a[j + 1] - a[j1 + 1]
        let x2r = a[j2] + a[j3], x2i = a[j2 + 1] + a[j3 + 1]
        let x3r = a[j2] - a[j3], x3i = a[j2 + 1] - a[j3 + 1]
        a[j] = x0r + x2r
        a[j2] = x0r - x2r
        a[j1] = x1r - x3i
        a[j3] = x1r + x3i
        if inverse {
            a[j + 1] = -x0i - x2i
            a[j2 + 1] = -x0i + x2i
            a[j1 + 1] = -x1i - x3r
            a[j3 + 1] = -x1i + x3r
        } else {
            a[j + 1] = x0i + x2i
            a[j2 + 1] = x0i - x2i
            a[j1 + 1] = x1i + x3r
            a[j3 + 1] = x1i - x3r
        }
    }

    @inline(__always)
    private func butterfly(_ a: Samples, _ j: Int, _ step: Int, turn: Int) {
        let j1 = j + step, j2 = j1 + step, j3 = j2 + step
        butterfly(a, j, step, inverse: false)
        @inline(__always) func rotate(_ k: Int, _ by: Spectrum) {
            let re = a[k], im = a[k + 1]
            a[k] = by.re[turn] * re - by.im[turn] * im
            a[k + 1] = by.re[turn] * im + by.im[turn] * re
        }
        rotate(j1, once)
        rotate(j2, twice)
        rotate(j3, thrice)
    }

    @inline(__always)
    private func eighthTurnButterfly(_ a: Samples, _ j: Int) {
        let j1 = j + 8, j2 = j + 16, j3 = j + 24
        butterfly(a, j, 8, inverse: false)
        let eighth: Float = 0.707106769
        let r1 = a[j1], i1 = a[j1 + 1]
        a[j1] = eighth * (r1 - i1)
        a[j1 + 1] = eighth * (r1 + i1)
        let r2 = a[j2], i2 = a[j2 + 1]
        a[j2] = -i2
        a[j2 + 1] = r2
        let r3 = a[j3], i3 = a[j3 + 1]
        a[j3] = -eighth * (r3 + i3)
        a[j3 + 1] = eighth * (r3 - i3)
    }

    /// Between the complex transform and the real one. `sign` is 1 forward and -1 back.
    @inline(__always)
    private func split(_ a: Samples, sign: Float) {
        var j = 1
        while j < 32 {
            let low = 2 * j, high = 128 - low
            let wr = 0.5 - halfCosine[32 - j], wi = sign * halfCosine[j]
            let xr = a[low] - a[high], xi = a[low + 1] + a[high + 1]
            let yr = wr * xr - wi * xi, yi = wr * xi + wi * xr
            a[low] -= yr
            a[high] += yr
            a[low + 1] = sign * (a[low + 1] - yi)
            a[high + 1] = sign * (a[high + 1] - yi)
            j += 1
        }
    }
}
