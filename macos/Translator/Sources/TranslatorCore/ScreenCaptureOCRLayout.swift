import CoreGraphics

package enum ScreenCaptureOCRLayout {
    /// Groups Vision observations by visual row using their top-left image bounds.
    /// Each returned index refers to the same observation in the input.
    package static func rows(for bounds: [CGRect]) throws -> [[Int]] {
        try Task.checkCancellation()
        let fragments = bounds.indices.filter {
            !bounds[$0].isEmpty && !bounds[$0].isInfinite
        }.sorted {
            bounds[$0].height < bounds[$1].height
        }

        // Establish rows with the shorter fragments first so a tall heading cannot
        // join consecutive lines of smaller text just by overlapping both.
        var rows: [[Int]] = []
        for fragment in fragments {
            try Task.checkCancellation()
            var nearest: (row: Int, score: CGFloat)?
            for row in rows.indices {
                let anchor = rows[row][0]
                guard let score = alignmentScore(bounds[fragment], bounds[anchor]) else { continue }
                if score < (nearest?.score ?? .infinity) {
                    nearest = (row, score)
                }
            }
            if let nearest {
                rows[nearest.row].append(fragment)
            } else {
                rows.append([fragment])
            }
        }

        return rows.sorted {
            let lhs = bounds[$0[0]]
            let rhs = bounds[$1[0]]
            return lhs.minY == rhs.minY ? lhs.minX < rhs.minX : lhs.minY < rhs.minY
        }
    }

    private static func alignmentScore(_ fragment: CGRect, _ anchor: CGRect) -> CGFloat? {
        let shorterHeight = min(fragment.height, anchor.height)
        let overlap = min(fragment.maxY, anchor.maxY) - max(fragment.minY, anchor.minY)
        guard overlap >= shorterHeight / 2 else { return nil }

        // Comparable sizes can share a baseline. A tall heading needs center
        // alignment because its bottom can coincidentally align with a later row.
        let centerDistance = abs(fragment.midY - anchor.midY)
        let bottomDistance = abs(fragment.maxY - anchor.maxY)
        let comparableSizes = max(fragment.height, anchor.height) <= shorterHeight * 3
        let distance = comparableSizes ? min(centerDistance, bottomDistance) : centerDistance
        return distance <= shorterHeight * 0.4 ? distance / shorterHeight : nil
    }
}
