public enum EACProjectionReference: Sendable {
    /// UV bounds for an EAC face in a 3-column, 2-row atlas. Padding applies to each edge of each face.
    /// Columns are 0...2, rows are 0...1, and each padding is less than half the corresponding tile dimension.
    public static func tileBounds(gridX: Int, gridY: Int, paddingX: Double, paddingY: Double)
        -> (lower: SIMD2<Double>, upper: SIMD2<Double>) {
        let tile = SIMD2(1.0 / 3.0 - 2.0 * paddingX, 0.5 - 2.0 * paddingY)
        let lower = SIMD2(paddingX + Double(gridX) / 3.0, paddingY + Double(gridY) * 0.5)
        return (lower, lower + tile)
    }
}
