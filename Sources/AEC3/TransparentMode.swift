/// Notices that no echo arrives at all, as with headphones: loud sound was played for long enough,
/// and no filter ever found anything. Then the sound is left alone.
struct TransparentMode {
    private(set) var active = false

    private var blocks = 0
    private var loudBlocks = 0
    private var activeBlocksSinceGoodFilter = 10_000
    private var goodFilterSeen = false
    private var echoSeen = false
    private var convergedBlocks = 0
    private var blocksSinceConverged = 10_000
    private var activeBlocksSinceConverged = 0
    private var divergedBlocks = 0
    private var convergedRecently = false

    mutating func reset() {
        blocksSinceConverged = 10_000
        divergedBlocks = 0
        loudBlocks = 0
    }

    mutating func update(
        filterDelay: Int, consistent: Bool, converged: Bool, diverged: Bool, played: Bool, saturated: Bool
    ) {
        blocks += 1
        if played && !saturated { loudBlocks += 1 }

        if consistent && filterDelay < 5 {
            goodFilterSeen = true
            activeBlocksSinceGoodFilter = 0
        } else if played {
            activeBlocksSinceGoodFilter += 1
        }
        let goodFilterRecently = goodFilterSeen
            ? activeBlocksSinceGoodFilter <= 30 * blocksPerSecond : blocks <= 5 * blocksPerSecond

        if converged {
            convergedRecently = true
            activeBlocksSinceConverged = 0
            blocksSinceConverged = 0
            convergedBlocks += 1
        } else {
            blocksSinceConverged += 1
            if blocksSinceConverged > 20 * blocksPerSecond { convergedBlocks = 0 }
            if played {
                activeBlocksSinceConverged += 1
                if activeBlocksSinceConverged > 60 * blocksPerSecond { convergedRecently = false }
            }
        }

        divergedBlocks = diverged ? divergedBlocks + 1 : 0
        if divergedBlocks >= 60 { blocksSinceConverged = 10_000 }

        if activeBlocksSinceConverged > 60 * blocksPerSecond { echoSeen = false }
        if convergedBlocks > 50 { echoSeen = true }

        active = !echoSeen && !(goodFilterRecently && convergedRecently) && loudBlocks > 6 * blocksPerSecond
    }
}
