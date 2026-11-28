import simd

/// Stores measured photo evidence in scan-world meters. Both recorded and queried
/// normals must face their respective cameras. The caller records committed photos only.
struct PhotoGapEvidence {
    static let defaultCapacity = 32_768

    private static let cellSize: Float = 0.06
    private static let bucketCapacity = 12

    private typealias Cell = SIMD3<Int32>

    private struct Entry {
        let patch: LiveCoveragePatch
        let cell: Cell
        var older: Int?
        var newer: Int?
    }

    let capacity: Int
    var count: Int { entries.count }

    // Stable slot indices link the global recency list. Each bucket also stores its
    // indices in commit order so a densely sampled cell has a bounded lookup cost.
    private var entries: [Entry] = []
    private var buckets: [Cell: [Int]] = [:]
    private var oldest: Int?
    private var newest: Int?

    init(capacity: Int = Self.defaultCapacity) {
        self.capacity = min(max(0, capacity), Self.defaultCapacity)
    }

    mutating func record(_ patches: [LiveCoveragePatch]) {
        guard capacity > 0 else { return }
        for rawPatch in patches {
            guard let patch = Self.validated(rawPatch) else { continue }
            // Merge only near-identical samples. Keep the measured representative
            // fixed so a sequence of small steps cannot move it across a surface.
            if let index = matchingSlot(for: patch, radius: 0.015, planeTolerance: 0.008, alignment: 0.97) {
                refresh(index)
                continue
            }

            let cell = Self.cell(for: patch.position)
            let fullBucket = buckets[cell].flatMap { $0.count == Self.bucketCapacity ? $0.first : nil }
            let eviction = fullBucket ?? (count == capacity ? oldest : nil)
            let entry = Entry(patch: patch, cell: cell)
            let index: Int
            if let eviction {
                index = eviction
                unlink(index)
                let previousCell = entries[index].cell
                buckets[previousCell]?.removeAll { $0 == index }
                if buckets[previousCell]?.isEmpty == true { buckets.removeValue(forKey: previousCell) }
                entries[index] = entry
            } else {
                index = entries.count
                entries.append(entry)
            }
            buckets[cell, default: []].append(index)
            appendNewest(index)
        }
    }

    func hasPhoto(_ rawPatch: LiveCoveragePatch) -> Bool {
        guard !entries.isEmpty, let patch = Self.validated(rawPatch) else { return false }
        return matchingSlot(for: patch, radius: 0.055, planeTolerance: 0.025, alignment: 0.90) != nil
    }

    private func matchingSlot(
        for patch: LiveCoveragePatch, radius: Float, planeTolerance: Float, alignment: Float
    ) -> Int? {
        let reach = SIMD3<Float>(repeating: radius)
        let lower = Self.cell(for: patch.position - reach)
        let upper = Self.cell(for: patch.position + reach)
        let radiusSquared = radius * radius
        for x in lower.x...upper.x {
            for y in lower.y...upper.y {
                for z in lower.z...upper.z {
                    guard let bucket = buckets[Cell(x, y, z)] else { continue }
                    for index in bucket.reversed() {
                        let measured = entries[index].patch
                        let offset = patch.position - measured.position
                        if simd_length_squared(offset) <= radiusSquared,
                           simd_dot(patch.normal, measured.normal) >= alignment,
                           abs(simd_dot(offset, measured.normal)) <= planeTolerance,
                           abs(simd_dot(offset, patch.normal)) <= planeTolerance {
                            return index
                        }
                    }
                }
            }
        }
        return nil
    }

    private static func validated(_ patch: LiveCoveragePatch) -> LiveCoveragePatch? {
        let normalSquared = simd_length_squared(patch.normal)
        guard simd_length_squared(patch.position) <= 110_000_000,
              normalSquared.isFinite, normalSquared >= 0.000_001 else { return nil }
        return LiveCoveragePatch(position: patch.position, normal: patch.normal / normalSquared.squareRoot())
    }

    private static func cell(for position: SIMD3<Float>) -> Cell {
        let coordinates = position / cellSize
        return Cell(Int32(coordinates.x.rounded(.down)),
                    Int32(coordinates.y.rounded(.down)),
                    Int32(coordinates.z.rounded(.down)))
    }

    private mutating func refresh(_ index: Int) {
        guard index != newest else { return }
        let cell = entries[index].cell
        buckets[cell]?.removeAll { $0 == index }
        buckets[cell, default: []].append(index)
        unlink(index)
        appendNewest(index)
    }

    private mutating func unlink(_ index: Int) {
        let older = entries[index].older
        let newer = entries[index].newer
        if let older { entries[older].newer = newer } else { oldest = newer }
        if let newer { entries[newer].older = older } else { newest = older }
    }

    private mutating func appendNewest(_ index: Int) {
        entries[index].older = newest
        entries[index].newer = nil
        if let newest { entries[newest].newer = index } else { oldest = index }
        newest = index
    }
}
