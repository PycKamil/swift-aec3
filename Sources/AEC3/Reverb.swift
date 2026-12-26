/// The sound that hangs in the room after the filter ends: it fades by the same factor every block.
struct Reverb {
    private static let decay: Float = 0.83

    let power: Samples

    init(_ memory: Memory) { power = memory.floats(binCount) }

    func update(_ played: Samples, scale: Float) {
        for k in 0..<binCount { power[k] = (power[k] + played[k] * scale) * Self.decay }
    }

    func update(_ played: Samples, scale: Samples) {
        for k in 0..<binCount { power[k] = (power[k] + played[k] * scale[k]) * Self.decay }
    }

    func add(to values: Samples) {
        for k in 0..<binCount { values[k] += power[k] }
    }
}

/// How the end of the filter colours the sound: the start of the reverb.
struct TailResponse {
    let power: Samples
    private var decay: Float = 0

    init(_ memory: Memory) { power = memory.floats(binCount) }

    /// `partitions` are the powers of the filter's partitions, `direct` the one the echo starts in.
    mutating func update(partitions: Samples, count: Int, direct: Int, quality: Float?) {
        guard let quality else { return }
        let direct = partitions + direct * binCount, tail = partitions + (count - 1) * binCount
        let directEnergy = sum(direct, from: 1, to: binCount)
        let newDecay = directEnergy == 0 ? 0 : sum(tail, from: 1, to: binCount) / directEnergy
        decay += 0.2 * quality * (newDecay - decay)
        for k in 0..<binCount { power[k] = max(direct[k] * decay, tail[k]) }
        for k in 1..<64 { power[k] = max(power[k], 0.5 * (power[k - 1] + power[k + 1])) }
    }
}
