import Accelerate

/// A run of floats inside a `Memory`. The length is known from context: 64 samples for a block,
/// 65 bins for a spectrum.
typealias Samples = UnsafeMutablePointer<Float>

/// Samples in a block: 4 ms at 16 kHz.
let blockSize = 64
/// Frequency bins of the 128-point transform.
let binCount = 65
let blocksPerSecond = 250

/// Owns every buffer of one canceller. The parts of the canceller are structs that point into it,
/// so processing a block allocates nothing, and everything goes away together.
final class Memory {
    private var buffers: [Samples] = []

    func floats(_ count: Int, _ value: Float = 0) -> Samples {
        let buffer = Samples.allocate(capacity: count)
        buffer.initialize(repeating: value, count: count)
        buffers.append(buffer)
        return buffer
    }

    func spectrum() -> Spectrum { Spectrum(re: floats(binCount), im: floats(binCount)) }

    deinit { for buffer in buffers { buffer.deallocate() } }
}

/// The complex spectrum of 128 real samples.
struct Spectrum {
    let re: Samples
    let im: Samples

    func clear() {
        re.update(repeating: 0, count: binCount)
        im.update(repeating: 0, count: binCount)
    }

    func power(into power: Samples) {
        var k = 0
        while k < binCount {
            power[k] = re[k] * re[k] + im[k] * im[k]
            k += 1
        }
    }
}

// Sums run from first to last on purpose: another order rounds differently, and the comparison
// with the Rust version is exact.

func sum(_ x: Samples, from: Int = 0, to: Int) -> Float {
    var total: Float = 0
    var k = from
    while k < to {
        total += x[k]
        k += 1
    }
    return total
}

func energy(_ x: UnsafePointer<Float>, _ count: Int = blockSize) -> Float {
    var total: Float = 0
    var k = 0
    while k < count {
        total += x[k] * x[k]
        k += 1
    }
    return total
}

func peak(_ x: UnsafePointer<Float>) -> Float {
    var largest: Float = 0
    for k in 0..<blockSize { largest = max(largest, abs(x[k])) }
    return largest
}

func squareRoot(_ x: Samples) {
    var k = 0
    while k < binCount {
        x[k] = x[k].squareRoot()
        k += 1
    }
}

/// Limits a block to what 16-bit samples can hold.
func clampToFullScale(_ x: Samples) {
    var k = 0
    while k < blockSize {
        x[k] = min(max(x[k], -32768), 32767)
        k += 1
    }
}

/// A rough log2 that reads the exponent and mantissa bits as a number.
func approximateLog2(_ x: Float) -> Float {
    Float(x.bitPattern) * 1.1920929e-7 - 126.942695
}

// Accelerate does these fast in debug builds too. Multiplying and adding stay two steps: fused, they would
// round differently from the Rust version.

@inline(__always)
func multiply(_ a: Samples, _ b: Samples, into product: Samples, _ count: Int) {
    vDSP_vmul(a, 1, b, 1, product, 1, vDSP_Length(count))
}

@inline(__always)
func add(_ x: Samples, to total: Samples, _ count: Int) {
    vDSP_vadd(total, 1, x, 1, total, 1, vDSP_Length(count))
}

@inline(__always)
func subtract(_ x: Samples, from total: Samples, _ count: Int) {
    vDSP_vsub(x, 1, total, 1, total, 1, vDSP_Length(count))
}

/// A sum in four lanes, in the order Arm's vector instructions add.
struct LaneSum {
    private var a: Float = 0, b: Float = 0, c: Float = 0, d: Float = 0
    /// What does not fill four lanes.
    private var rest: Float = 0

    var total: Float { rest + ((a + b) + (c + d)) }

    mutating func add(_ x: Samples, _ count: Int) {
        var (a, b, c, d) = (a, b, c, d)
        var k = 0
        while k + 4 <= count {
            a += x[k]
            b += x[k + 1]
            c += x[k + 2]
            d += x[k + 3]
            k += 4
        }
        while k < count {
            rest += x[k]
            k += 1
        }
        (self.a, self.b, self.c, self.d) = (a, b, c, d)
    }
}
