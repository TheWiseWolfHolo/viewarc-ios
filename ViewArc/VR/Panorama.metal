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
    uint colorFlags;
    float4 ycbcrLevels;
    float4 ycbcrWeights;
};

vertex PanoramaVertex panoramaVertex(uint index [[vertex_id]]) {
    const float2 corners[] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
    float2 corner = corners[index];
    return { float4(corner, 0, 1), float2(corner.x, -corner.y) };
}

static float3 rotateVector(float4 q, float3 v) {
    return v + 2.0 * cross(q.xyz, cross(q.xyz, v) + q.w * v);
}

struct PanoramaSample {
    float2 first;
    float2 second;
    float blend;
    bool visible;
};

static PanoramaSample panoramaSample(float2 screen, constant PanoramaUniforms &uniforms) {
    constexpr float pi = 3.14159265358979323846;
    float2 uv;
    if (uniforms.projection == 0) {
        float2 fitted = screen * uniforms.viewportScale;
        if (any(abs(fitted) > 1.0)) return { float2(0), float2(0), 0, false };
        uv = fitted * 0.5 + 0.5;
    } else {
        float3 localRay = normalize(float3(float2(screen.x, -screen.y) * uniforms.viewportScale, 1.0));
        float3 ray = rotateVector(uniforms.rotation, localRay);
        float longitude = atan2(ray.x, ray.z);
        // Same as ProjectionMath: hemisphere membership by z sign, exact at ±90°.
        if (uniforms.projection == 1 && ray.z < 0.0) return { float2(0), float2(0), 0, false };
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
            return { float2(left, y), float2(right, y), rightWeight, true };
        }
    }
    float2 pixels = clamp(eyeUV, 0.5, uniforms.eyeSize - 0.5) + uniforms.eyeOrigin;
    return { pixels, pixels, 0, true };
}

static half4 unprojected(constant PanoramaUniforms &uniforms) {
    half neutral = uniforms.projection == 1 ? ((uniforms.colorFlags & 1u) != 0 ? 0.004h : 0.05h) : 0.0h;
    return half4(neutral, neutral, neutral, 1);
}

static float3 toLinearSRGB(float3 gamma) {
    gamma = clamp(gamma, 0.0, 1.0);
    return select(gamma / 12.92, pow((gamma + 0.055) / 1.055, float3(2.4)), gamma > 0.04045);
}

static float3 fromLinearSRGB(float3 linear) {
    linear = clamp(linear, 0.0, 1.0);
    return select(linear * 12.92, 1.055 * pow(linear, float3(1.0 / 2.4)) - 0.055, linear > 0.0031308);
}

static float3 linearSRGBToP3(float3 rgb) {
    return float3(dot(rgb, float3(0.822593, 0.177534, 0.0)),
                  dot(rgb, float3(0.033200, 0.966784, 0.0)),
                  dot(rgb, float3(0.017085, 0.072396, 0.910301)));
}

static float3 linearP3ToSRGB(float3 rgb) {
    return float3(dot(rgb, float3(1.224745, -0.224904, 0.0)),
                  dot(rgb, float3(-0.042058, 1.042081, 0.0)),
                  dot(rgb, float3(-0.019642, -0.078655, 1.098537)));
}

fragment half4 panoramaFragment(PanoramaVertex in [[stage_in]],
                                 constant PanoramaUniforms &uniforms [[buffer(0)]],
                                 texture2d<half> frame [[texture(0)]]) {
    constexpr sampler sampleFrame(coord::pixel, address::clamp_to_edge, filter::linear);
    const PanoramaSample location = panoramaSample(in.screen, uniforms);
    if (!location.visible) return unprojected(uniforms);
    half4 rgb = frame.sample(sampleFrame, location.first);
    if (location.blend > 0.0) rgb = mix(rgb, frame.sample(sampleFrame, location.second), half(location.blend));
    const bool targetEDR = (uniforms.colorFlags & 1u) != 0;
    const bool linearP3 = (uniforms.colorFlags & 2u) != 0;
    if (targetEDR && !linearP3) rgb.rgb = half3(linearSRGBToP3(toLinearSRGB(float3(rgb.rgb))));
    if (!targetEDR && linearP3) rgb.rgb = half3(fromLinearSRGB(linearP3ToSRGB(float3(rgb.rgb))));
    return half4(rgb.rgb, 1);
}

static float2 chromaCoordinate(float2 lumaPixel, float2 ratio, constant PanoramaUniforms &uniforms) {
    const float2 origin = floor(uniforms.eyeOrigin * ratio);
    const float2 size = max(float2(1), floor(uniforms.eyeSize * ratio));
    return clamp(lumaPixel * ratio, origin + 0.5, origin + size - 0.5);
}

fragment half4 panoramaYCbCrFragment(PanoramaVertex in [[stage_in]],
                                      constant PanoramaUniforms &uniforms [[buffer(0)]],
                                      texture2d<float> luma [[texture(0)]],
                                      texture2d<float> chroma [[texture(1)]]) {
    constexpr sampler sampleFrame(coord::pixel, address::clamp_to_edge, filter::linear);
    const PanoramaSample location = panoramaSample(in.screen, uniforms);
    if (!location.visible) return unprojected(uniforms);
    const float2 ratio = float2(chroma.get_width(), chroma.get_height()) / float2(luma.get_width(), luma.get_height());
    float y = luma.sample(sampleFrame, location.first).r;
    float2 uv = chroma.sample(sampleFrame, chromaCoordinate(location.first, ratio, uniforms)).rg;
    if (location.blend > 0.0) {
        y = mix(y, luma.sample(sampleFrame, location.second).r, location.blend);
        uv = mix(uv, chroma.sample(sampleFrame, chromaCoordinate(location.second, ratio, uniforms)).rg, location.blend);
    }
    y = (y - uniforms.ycbcrLevels.x) * uniforms.ycbcrLevels.y;
    uv = (uv - uniforms.ycbcrLevels.z) * uniforms.ycbcrLevels.w;
    const float4 weights = uniforms.ycbcrWeights;
    float3 rgb = float3(y + weights.x * uv.y, y + weights.y * uv.x + weights.z * uv.y, y + weights.w * uv.x);
    if ((uniforms.colorFlags & 1u) != 0) rgb = linearSRGBToP3(toLinearSRGB(rgb));
    return half4(half3(rgb), 1);
}
