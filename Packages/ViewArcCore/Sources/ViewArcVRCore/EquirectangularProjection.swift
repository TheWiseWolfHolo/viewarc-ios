import Foundation

public enum EquirectangularProjection {
    public static func yawLimit(verticalFOV: Double, viewportAspect: Double) -> Double {
        let halfHorizontal = atan(tan(verticalFOV * .pi / 360) * max(0.1, viewportAspect))
        return max(0, .pi / 2 - halfHorizontal)
    }

    public static func textureCoordinate(direction: SIMD3<Float>, hemispherical: Bool) -> SIMD2<Float>? {
        let length = sqrt(direction.x * direction.x + direction.y * direction.y + direction.z * direction.z)
        guard length.isFinite, length > 0 else { return nil }
        // The z sign gives stable membership at exactly ±90°, where atan2 can round.
        if hemispherical && direction.z < 0 { return nil }
        let ray = direction / length
        let longitude = atan2(ray.x, ray.z)
        let span: Float = hemispherical ? .pi : 2 * .pi
        let u = 0.5 + longitude / span
        let v = 0.5 - asin(min(max(ray.y, -1), 1)) / .pi
        return SIMD2(hemispherical ? u : u - floor(u), v)
    }
}
