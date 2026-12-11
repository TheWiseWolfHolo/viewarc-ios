public enum EACProjectionReference: Sendable {
    /// UV bounds for an EAC face. Horizontal padding is at the ends of each row.
    /// Vertical padding is at the top and bottom of both rows.
    /// Columns are 0...2, rows are 0...1, and each padding is less than half the corresponding tile dimension.
    public static func tileBounds(gridX: Int, gridY: Int, paddingX: Double, paddingY: Double)
        -> (lower: SIMD2<Double>, upper: SIMD2<Double>) {
        let tile = SIMD2((1.0 - 2.0 * paddingX) / 3.0, 0.5 - 2.0 * paddingY)
        let lower = SIMD2(paddingX + Double(gridX) * tile.x, paddingY + Double(gridY) * 0.5)
        return (lower, lower + tile)
    }
}
