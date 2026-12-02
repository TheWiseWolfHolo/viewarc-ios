#include <metal_stdlib>
using namespace metal;

struct PanoramaVertex {
    float4 position [[position]];
    float2 screen;
};

struct PanoramaUniforms {
    float4 rotation;
    float2 viewportScale;
    float2 eyeSize;
    float2 eyeOrigin;
    uint projection;
};

vertex PanoramaVertex panoramaVertex(uint index [[vertex_id]]) {
    const float2 corners[] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
    float2 corner = corners[index];
    return { float4(corner, 0, 1), float2(corner.x, -corner.y) };
}

static float3 rotateVector(float4 q, float3 v) {
    return v + 2.0 * cross(q.xyz, cross(q.xyz, v) + q.w * v);
}

fragment half4 panoramaFragment(PanoramaVertex in [[stage_in]],
                                 constant PanoramaUniforms &uniforms [[buffer(0)]],
                                 texture2d<half> frame [[texture(0)]]) {
    constexpr sampler sampleFrame(coord::pixel, address::clamp_to_edge, filter::linear);
    constexpr float pi = 3.14159265358979323846;
    const half4 black = half4(0, 0, 0, 1);
    float2 uv;
    if (uniforms.projection == 0) {
        float2 fitted = in.screen * uniforms.viewportScale;
        if (any(abs(fitted) > 1.0)) return black;
        uv = fitted * 0.5 + 0.5;
    } else {
        float3 localRay = normalize(float3(float2(in.screen.x, -in.screen.y) * uniforms.viewportScale, 1.0));
        float3 ray = rotateVector(uniforms.rotation, localRay);
        float longitude = atan2(ray.x, ray.z);
        // Same as ProjectionMath: hemisphere membership by z sign, exact at ±90°.
        if (uniforms.projection == 1 && ray.z < 0.0) return black;
        float latitude = asin(clamp(ray.y, -1.0, 1.0));
        uv = float2(0.5 + longitude / (uniforms.projection == 1 ? pi : 2.0 * pi),
                    0.5 - latitude / pi);
    }

    float2 eyeUV = uv * uniforms.eyeSize;
    if (uniforms.projection == 2) {
        // Periodic horizontal sampling across the selected eye's own seam.
        float x = fract(uv.x) * uniforms.eyeSize.x;
        if (x < 0.5 || x > uniforms.eyeSize.x - 0.5) {
            float y = clamp(eyeUV.y, 0.5, uniforms.eyeSize.y - 0.5) + uniforms.eyeOrigin.y;
            float left = uniforms.eyeOrigin.x + 0.5;
            float right = uniforms.eyeOrigin.x + uniforms.eyeSize.x - 0.5;
            float rightWeight = x < 0.5 ? 0.5 - x : uniforms.eyeSize.x + 0.5 - x;
            return mix(frame.sample(sampleFrame, float2(left, y)),
                       frame.sample(sampleFrame, float2(right, y)), half(rightWeight));
        }
    }
    float2 pixels = clamp(eyeUV, 0.5, uniforms.eyeSize - 0.5) + uniforms.eyeOrigin;
    return frame.sample(sampleFrame, pixels);
}
