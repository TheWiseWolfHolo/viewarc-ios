#include <metal_stdlib>
using namespace metal;

struct PanoramaVertex {
    float4 position [[position]];
    float2 screen;
};

struct PanoramaUniforms {
    float4 rotation;
    float2 toneCurve;   // PQ source and output peak
    float2 eyeSize;
    float2 eyeOrigin;
    uint projection;
    uint colorFlags;
    float4 ycbcrLevels;
    float4 ycbcrWeights;
    float4 geometry;    // viewport aspect, FOV tangent, source width, source height
    float4 optics;      // horizontal lens shift, k1, k2, EDR headroom
    uint4 layout;       // stereo, packing, eye, layout flags
    uint4 appearance;   // flat fill, transfer, color primaries, fisheye curve and aspect mode
    float4 fisheyeParams;  // half FOV, circle scale, feather, cubemap padding in pixels
    float4 fisheyeOffsets; // shared center X/Y, stereo offsets X/Y
    float4 fisheyePoly;
};

vertex PanoramaVertex panoramaVertex(uint index [[vertex_id]]) {
    const float2 corners[] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
    float2 corner = corners[index];
    return { float4(corner, 0, 1), float2(corner.x, -corner.y) };
}

struct ArcView {
    float2 screen;
    float aspect;
    int eye;
    bool visible;
};

struct ArcSample {
    float2 uv;
    float2 lower;
    float2 upper;
    bool wraps;
    float mask;
};

constant float arcPi = 3.14159265358979323846;

ArcView arcView(float2 screen, float aspect, int eye, bool headset, bool eyeSwap, float3 optics) {
    bool visible = true;
    if (headset) {
        eye = screen.x < 0.0 ? 0 : 1;
        screen.x = screen.x * 2.0 + (eye == 0 ? 1.0 : -1.0);
        screen.x -= eye == 0 ? optics.x : -optics.x;
        float r2 = dot(screen, screen);
        screen *= 1.0 + r2 * (optics.y + r2 * optics.z);
        visible = max(abs(screen.x), abs(screen.y)) <= 1.0;
        aspect *= 0.5;
    }
    return ArcView{screen, aspect, eyeSwap ? 1 - eye : eye, visible};
}

float arcFlatAspect(float packedAspect, int stereo, int packing) {
    if (stereo == 1 && !(packing == 2 || (packing == 0 && packedAspect < 2.65))) return packedAspect * 0.5;
    if (stereo == 2 && !(packing == 2 || (packing == 0 && packedAspect > 1.2))) return packedAspect * 2.0;
    return packedAspect;
}

float arcDisplayAspect(float videoAspect, int fill) {
    if (fill == 3) return 16.0 / 9.0;
    if (fill == 4) return 4.0 / 3.0;
    if (fill == 5) return 2.35;
    return videoAspect;
}

float arcLongitude(float3 ray) {
    return ray.z == 0.0 ? sign(ray.x) * (arcPi * 0.5) : atan2(ray.x, ray.z);
}

ArcSample arcCube(float3 ray, bool equiangular, float2 fullEyePixels, float cubePadding) {
    float3 a = abs(ray);
    int face;
    float2 withinFace;
    if (a.z >= max(a.x, a.y)) {
        face = ray.z > 0.0 ? 4 : 5;
        withinFace = float2(ray.z > 0.0 ? ray.x : -ray.x, -ray.y) / a.z;
    } else if (a.x >= a.y) {
        face = ray.x > 0.0 ? 0 : 1;
        withinFace = float2(ray.x > 0.0 ? -ray.z : ray.z, -ray.y) / a.x;
    } else {
        face = ray.y > 0.0 ? 2 : 3;
        withinFace = float2(ray.x, ray.y > 0.0 ? ray.z : -ray.z) / a.y;
    }
    if (equiangular) {
        // EAC 3x2 uses left/front/right over down/back/up, with rotated bottom faces.
        const int faces[6] = {2, 0, 5, 3, 1, 4};
        face = faces[face];
        if (face == 4) withinFace = float2(-withinFace.y, withinFace.x);
        else if (face >= 3) withinFace = float2(withinFace.y, -withinFace.x);
        withinFace = atan(withinFace) * (4.0 / arcPi);
    }
    float2 grid = float2(float(face % 3), float(face / 3));
    float2 tile = float2(1.0 / 3.0, 0.5);
    float2 padding = min(float2(equiangular ? 2.0 : cubePadding) / fullEyePixels, tile * 0.49);
    float2 lower = padding + grid * tile;
    if (equiangular) {
        // Adjacent faces on the same row share an edge. Pad only the outside of the row horizontally.
        tile.x = (1.0 - 2.0 * padding.x) / 3.0;
        lower.x = padding.x + grid.x * tile.x;
    } else {
        tile.x -= 2.0 * padding.x;
    }
    tile.y -= 2.0 * padding.y;
    float2 upper = lower + tile;
    return ArcSample{lower + (withinFace * 0.5 + 0.5) * tile, lower, upper, false, 1.0};
}

ArcSample arcDualFisheye(float3 ray, float2 eyeSize, uint stereo, uint packing) {
    // The v360 dual-fisheye atlas stores back on the left and front on the right.
    bool front = ray.z >= 0.0;
    float lensX = front ? 0.5 : 0.0;
    float2 lensSize = eyeSize * float2(0.5, 1.0);
    if (packing == 2u) lensSize *= float2(stereo == 1u ? 2.0 : 1.0, stereo == 2u ? 2.0 : 1.0);
    float2 radius = 0.5 * min(lensSize.x, lensSize.y) / lensSize;
    float lengthXY = length(ray.xy);
    float2 polar = lengthXY > 1e-6 ? float2(front ? ray.x : -ray.x, -ray.y) / lengthXY : float2(0.0);
    float theta = atan2(lengthXY, abs(ray.z));
    float2 lensUV = 0.5 + polar * (theta * (2.0 / arcPi)) * radius;
    return ArcSample{float2(lensX + lensUV.x * 0.5, lensUV.y),
                     float2(lensX, 0.0), float2(lensX + 0.5, 1.0), false, 1.0};
}

ArcSample arcFisheye(float3 ray, int eye, float2 eyeSize, constant PanoramaUniforms &u) {
    const float halfFov = u.fisheyeParams.x;
    const float lengthXY = length(ray.xy);
    const float theta = atan2(lengthXY, ray.z);
    const float t = theta / halfFov;
    if (t >= 1.0) return ArcSample{float2(0.0), float2(0.0), float2(1.0), false, 0.0};

    const uint curve = u.appearance.w & 15u;
    float radius = t;
    if (curve == 1u) radius = sin(theta * 0.5) / sin(halfFov * 0.5);
    else if (curve == 2u) radius = tan(theta * 0.5) / tan(min(halfFov, 2.70526) * 0.5);
    else if (curve == 3u) {
        const float4 c = u.fisheyePoly;
        radius = t * (c.x + t * (c.y + t * (c.z + t * c.w)));
    }

    const uint stereo = u.layout.x;
    const bool halfPacking = u.layout.y == 2u;
    const float2 pack = float2(stereo == 1u && halfPacking ? 2.0 : 1.0, stereo == 2u && halfPacking ? 2.0 : 1.0);
    const float aspect = (eyeSize.x * pack.x) / max(eyeSize.y * pack.y, 1.0);
    const bool fillEye = ((u.appearance.w >> 4) & 15u) == 1u;
    const float2 baseRadius = fillEye ? float2(0.5) : (aspect >= 1.0 ? float2(0.5 / aspect, 0.5) : float2(0.5, 0.5 * aspect));
    const float direction = eye == 0 ? 1.0 : -1.0;
    const float2 eyeShift = stereo == 0u ? float2(0.0) : float2(direction, -direction * 0.5) * u.fisheyeOffsets.zw;
    const float2 center = float2(0.5) + u.fisheyeOffsets.xy + eyeShift;
    const float2 polar = lengthXY > 1e-6 ? float2(ray.x, -ray.y) / lengthXY : float2(0.0);
    const float2 uv = center + polar * (radius * u.fisheyeParams.y * baseRadius);
    const float radialMask = 1.0 - smoothstep(max(0.0, 1.0 - u.fisheyeParams.z), 1.0, t);
    const float2 edgeDist = min(uv, 1.0 - uv);
    const float2 rect = smoothstep(float2(0.0), max(float2(0.002), 2.0 / eyeSize), edgeDist);
    return ArcSample{uv, float2(0.0), float2(1.0), false, radialMask * rect.x * rect.y};
}

ArcSample arcMap(ArcView view, float4 rotation, int projection, int fill, float tangent, float videoAspect,
                 bool flipX, bool flipY, float2 fullEyePixels, constant PanoramaUniforms &u) {
    float2 uv = float2(0.0);
    bool visible = view.visible;
    bool wraps = projection == 2;
    videoAspect = arcDisplayAspect(videoAspect, fill);
    if (projection == 0) {
        float2 ratios = float2(view.aspect / videoAspect, videoAspect / view.aspect);
        float2 scale = fill == 1 ? min(float2(1.0), ratios) : fill == 2 ? float2(1.0) : max(float2(1.0), ratios);
        float2 fitted = view.screen * scale;
        visible = visible && max(abs(fitted.x), abs(fitted.y)) <= 1.0;
        uv = fitted * 0.5 + 0.5;
        if (flipX) uv.x = 1.0 - uv.x;
        if (flipY) uv.y = 1.0 - uv.y;
    } else {
        float3 local = normalize(float3(view.screen.x * tangent * view.aspect, -view.screen.y * tangent, 1.0));
        float3 ray = local + 2.0 * cross(rotation.xyz, cross(rotation.xyz, local) + rotation.w * local);
        if (flipX) ray.x = -ray.x;
        if (flipY) ray.y = -ray.y;
        if (!visible) return ArcSample{uv, float2(0.0), float2(1.0), false, 0.0};
        if (projection == 8 || projection == 9) return arcCube(ray, projection == 9, fullEyePixels, u.fisheyeParams.w);
        if (projection == 10) return arcDualFisheye(ray, fullEyePixels, u.layout.x, u.layout.y);
        if (projection >= 4 && projection <= 7) {
            return arcFisheye(ray, view.eye, fullEyePixels, u);
        } else if (projection == 3 || projection == 11) {
            float halfArc = arcPi * (projection == 11 ? 0.5 : 0.35);
            uv = float2(0.5 + arcLongitude(ray) / (2.0 * halfArc),
                      0.5 - ray.y * videoAspect / (2.0 * halfArc * max(length(ray.xz), 0.00001)));
            visible = min(uv.x, uv.y) >= 0.0 && max(uv.x, uv.y) <= 1.0;
        } else {
            if (projection == 1 && ray.z < 0.0) visible = false;
            uv = float2(0.5 + arcLongitude(ray) / (wraps ? 2.0 * arcPi : arcPi),
                      0.5 - asin(clamp(ray.y, -1.0, 1.0)) / arcPi);
        }
    }
    return ArcSample{uv, float2(0.0), float2(1.0), wraps, visible ? 1.0 : 0.0};
}

struct PanoramaSample {
    float2 first;
    float2 second;
    float2 lower;
    float2 upper;
    float blend;
    float mask;
};

static PanoramaSample panoramaSample(float2 screen, constant PanoramaUniforms &u) {
    uint flags = u.layout.w;
    ArcView view = arcView(screen, u.geometry.x, int(u.layout.z),
                           (flags & 1u) != 0, (flags & 2u) != 0, u.optics.xyz);
    float2 source = u.geometry.zw;
    float2 eyeSize = u.eyeSize;
    float2 origin = u.eyeOrigin;
    if ((flags & 1u) != 0) {
        origin = view.eye == 0 ? float2(0.0) : source - eyeSize;
    }
    ArcSample mapped = arcMap(view, u.rotation, int(u.projection), int(u.appearance.x), u.geometry.y,
                              arcFlatAspect(source.x / source.y, int(u.layout.x), int(u.layout.y)),
                              (flags & 4u) != 0, (flags & 8u) != 0, eyeSize, u);
    if (mapped.mask <= 0.0) return { float2(0), float2(0), float2(0), float2(0), 0, 0 };

    float2 lower = origin + ceil(mapped.lower * eyeSize);
    float2 upper = max(lower + 1.0, origin + floor(mapped.upper * eyeSize));
    float2 pixel = mapped.uv * eyeSize;
    if (mapped.wraps) {
        pixel.x = fract(mapped.uv.x) * eyeSize.x;
        if (pixel.x < 0.5 || pixel.x > eyeSize.x - 0.5) {
            float y = clamp(origin.y + pixel.y, lower.y + 0.5, upper.y - 0.5);
            float blend = pixel.x < 0.5 ? 0.5 - pixel.x : eyeSize.x + 0.5 - pixel.x;
            return { float2(lower.x + 0.5, y), float2(upper.x - 0.5, y), lower, upper, blend, mapped.mask };
        }
    }
    pixel = clamp(origin + pixel, lower + 0.5, upper - 0.5);
    return { pixel, pixel, lower, upper, 0, mapped.mask };
}

static float3 toLinearSRGB(float3 gamma) {
    gamma = clamp(gamma, 0.0, 1.0);
    return select(gamma / 12.92, pow((gamma + 0.055) / 1.055, float3(2.4)), gamma > 0.04045);
}

static float3 fromLinearSRGB(float3 linear) {
    linear = clamp(linear, 0.0, 1.0);
    return select(linear * 12.92, 1.055 * pow(linear, float3(1.0 / 2.4)) - 0.055, linear > 0.0031308);
}

template <typename T>
static T fromPQ(T signal) {
    // ST 2084 absolute luminance, in units of the HDR reference white (203 cd/m²).
    constexpr float m1 = 2610.0 / 16384.0;
    constexpr float m2 = 2523.0 / 32.0;
    constexpr float c1 = 3424.0 / 4096.0;
    constexpr float c2 = 2413.0 / 128.0;
    constexpr float c3 = 2392.0 / 128.0;
    T p = pow(clamp(signal, T(0.0), T(1.0)), T(1.0 / m2));
    return (10000.0 / 203.0) * pow(max(p - c1, T(0.0)) / max(c2 - c3 * p, T(0.000001)), T(1.0 / m1));
}

static float3 fromHLG(float3 signal) {
    // BT.2100 HLG inverse OETF, then the scene-to-display OOTF at a 1000-nit reference peak.
    constexpr float a = 0.17883277;
    constexpr float b = 0.28466892;
    constexpr float c = 0.55991073;
    signal = clamp(signal, 0.0, 1.0);
    float3 scene = select(signal * signal / 3.0, (exp((signal - c) / a) + b) / 12.0, signal > 0.5);
    float luma = max(dot(scene, float3(0.2627, 0.6780, 0.0593)), 0.0);
    return scene * (1000.0 / 203.0) * pow(luma, 0.2);
}

static float3 convertPrimaries(float3 color, uint primaries, bool displayP3) {
    if (primaries == 2u) {
        if (displayP3) {
            return float3(dot(color, float3(1.34357825, -0.28217967, -0.06139858)),
                          dot(color, float3(-0.06529745, 1.07578792, -0.01049046)),
                          dot(color, float3(0.00282179, -0.01959849, 1.01677671)));
        }
        return float3(dot(color, float3(1.66049100, -0.58764114, -0.07284986)),
                      dot(color, float3(-0.12455047, 1.13289990, -0.00834942)),
                      dot(color, float3(-0.01815076, -0.10057890, 1.11872966)));
    }
    if (primaries == 1u && !displayP3) {
        return float3(dot(color, float3(1.22494018, -0.22494018, 0.0)),
                      dot(color, float3(-0.04205696, 1.04205696, 0.0)),
                      dot(color, float3(-0.01963755, -0.07863605, 1.09827360)));
    }
    if (primaries == 0u && displayP3) {
        return float3(dot(color, float3(0.82246197, 0.17753803, 0.0)),
                      dot(color, float3(0.03319420, 0.96680580, 0.0)),
                      dot(color, float3(0.01708263, 0.07239744, 0.91051993)));
    }
    return color;
}

static float toPQ(float luminance) {
    constexpr float m1 = 2610.0 / 16384.0;
    constexpr float m2 = 2523.0 / 32.0;
    constexpr float c1 = 3424.0 / 4096.0;
    constexpr float c2 = 2413.0 / 128.0;
    constexpr float c3 = 2392.0 / 128.0;
    float p = pow(clamp(luminance * (203.0 / 10000.0), 0.0, 1.0), m1);
    return pow((c1 + c2 * p) / (1.0 + c3 * p), m2);
}

static float3 lumaWeights(uint primaries) {
    if (primaries == 2u) return float3(0.2627, 0.6780, 0.0593);
    if (primaries == 1u) return float3(0.22897, 0.69174, 0.07929);
    return float3(0.2126, 0.7152, 0.0722);
}

static float3 toneMap(float3 color, uint primaries, float2 peaks) {
    if (peaks.x <= peaks.y) return color;
    float luminance = dot(color, lumaWeights(primaries));
    if (luminance <= 0.0) return float3(0.0);

    // BT.2390 EETF with a zero black point. Apply the PQ-domain knee to luminance.
    float target = peaks.y / peaks.x;
    float knee = max(0.0, 1.5 * target - 0.5);
    float pq = toPQ(luminance) / peaks.x;
    if (pq <= knee) return color;
    float width = 1.0 - knee;
    float t = min((pq - knee) / width, 1.0);
    float t2 = t * t;
    float t3 = t2 * t;
    float mappedPQ = (2.0 * t3 - 3.0 * t2 + 1.0) * knee + (t3 - 2.0 * t2 + t) * width
        + (3.0 * t2 - 2.0 * t3) * target;
    float mapped = fromPQ(mappedPQ * peaks.x);
    return color * (mapped / luminance);
}

static float3 fitHDRGamut(float3 color, uint primaries, float headroom) {
    float low = min(color.r, min(color.g, color.b));
    float high = max(color.r, max(color.g, color.b));
    if (low >= 0.0 && high <= headroom) return color;
    float luminance = clamp(dot(color, lumaWeights(primaries)), 0.0, headroom);
    float dark = low < 0.0 ? luminance / (luminance - low) : 1.0;
    float bright = high > headroom ? (headroom - luminance) / (high - luminance) : 1.0;
    return mix(float3(luminance), color, min(dark, bright));
}

static half4 outputColor(float3 signal, constant PanoramaUniforms &u) {
    bool extended = (u.colorFlags & 1u) != 0;
    bool linearP3 = (u.colorFlags & 2u) != 0;
    bool displayP3 = extended || (u.colorFlags & 4u) != 0;
    uint transfer = u.appearance.y;
    uint primaries = u.appearance.z;
    if (!linearP3 && (transfer == 1u || transfer == 2u)) {
        float3 linear = transfer == 1u ? fromPQ(signal) : fromHLG(signal);
        linear = convertPrimaries(toneMap(linear, primaries, u.toneCurve), primaries, displayP3);
        linear = fitHDRGamut(linear, displayP3 ? 1u : 0u, max(1.0, u.optics.w));
        return half4(half3(extended ? linear : fromLinearSRGB(linear)), half(1.0));
    }

    if (!extended && !linearP3 && primaries == (displayP3 ? 1u : 0u)) {
        return half4(half3(clamp(signal, 0.0, 1.0)), half(1.0));
    }
    float3 linear = linearP3 ? signal : toLinearSRGB(signal);
    linear = convertPrimaries(linear, linearP3 ? 1u : primaries, displayP3);
    return half4(half3(extended ? max(float3(0.0), linear) : fromLinearSRGB(linear)), half(1.0));
}

fragment half4 panoramaFragment(PanoramaVertex in [[stage_in]],
                                 constant PanoramaUniforms &uniforms [[buffer(0)]],
                                 texture2d<half> frame [[texture(0)]]) {
    constexpr sampler sampleFrame(coord::pixel, address::clamp_to_edge, filter::linear);
    const PanoramaSample location = panoramaSample(in.screen, uniforms);
    if (location.mask <= 0.0) return half4(0, 0, 0, 1);
    float3 rgb = float3(frame.sample(sampleFrame, location.first).rgb);
    if (location.blend > 0.0) {
        rgb = mix(rgb, float3(frame.sample(sampleFrame, location.second).rgb), location.blend);
    }
    half4 result = outputColor(rgb, uniforms);
    result.rgb *= half(location.mask);
    return result;
}

static float2 chromaCoordinate(float2 lumaPixel, float2 ratio, const PanoramaSample location, uint flags) {
    const float2 lower = ceil(location.lower * ratio);
    const float2 upper = max(lower + 1.0, floor(location.upper * ratio));
    const uint chromaLocation = (flags >> 3) & 7u;
    const float x = (chromaLocation == 1u || chromaLocation == 2u || chromaLocation == 4u) ? 0.5 : 0.0;
    const float y = (chromaLocation == 2u || chromaLocation == 3u) ? 0.5 : (chromaLocation == 4u || chromaLocation == 5u) ? -0.5 : 0.0;
    return clamp((lumaPixel + float2(x, y)) * ratio, lower + 0.5, upper - 0.5);
}

fragment half4 panoramaYCbCrFragment(PanoramaVertex in [[stage_in]],
                                      constant PanoramaUniforms &uniforms [[buffer(0)]],
                                      texture2d<float> planeY [[texture(0)]],
                                      texture2d<float> planeUV [[texture(1)]]) {
    constexpr sampler sampleFrame(coord::pixel, address::clamp_to_edge, filter::linear);
    const PanoramaSample location = panoramaSample(in.screen, uniforms);
    if (location.mask <= 0.0) return half4(0, 0, 0, 1);
    const float2 ratio = float2(planeUV.get_width(), planeUV.get_height()) / float2(planeY.get_width(), planeY.get_height());
    float y = planeY.sample(sampleFrame, location.first).r;
    float2 uv = planeUV.sample(sampleFrame, chromaCoordinate(location.first, ratio, location, uniforms.colorFlags)).rg;
    if (location.blend > 0.0) {
        y = mix(y, planeY.sample(sampleFrame, location.second).r, location.blend);
        uv = mix(uv, planeUV.sample(sampleFrame, chromaCoordinate(location.second, ratio, location, uniforms.colorFlags)).rg, location.blend);
    }
    y = (y - uniforms.ycbcrLevels.x) * uniforms.ycbcrLevels.y;
    uv = (uv - uniforms.ycbcrLevels.z) * uniforms.ycbcrLevels.w;
    const float4 w = uniforms.ycbcrWeights;
    half4 result = outputColor(float3(y + w.x * uv.y, y + w.y * uv.x + w.z * uv.y, y + w.w * uv.x), uniforms);
    result.rgb *= half(location.mask);
    return result;
}

[[ stitchable ]] float2 viewArcSubtitleLens(float2 position, float2 size, float offset, float k1, float k2) {
    float2 screen = position / size * 2.0 - 1.0;
    screen.x -= offset;
    float r2 = dot(screen, screen);
    screen *= 1.0 + r2 * (k1 + r2 * k2);
    if (max(abs(screen.x), abs(screen.y)) > 1.0) return float2(-1.0);
    return (screen * 0.5 + 0.5) * size;
}

struct WorldSubtitleUniforms {
    float4 rotation;
    float4 camera; // aspect, FOV tangent, world yaw, world pitch
    float4 size;   // distance, angular span, caption height, output color mode
};

struct WorldSubtitleVertex {
    float4 position [[position]];
    float2 uv;
    float opacity;
};

vertex WorldSubtitleVertex worldSubtitleVertex(uint index [[vertex_id]],
                                                 constant WorldSubtitleUniforms &u [[buffer(0)]]) {
    const float2 corners[6] = { float2(0, 0), float2(1, 0), float2(0, 1),
                                float2(0, 1), float2(1, 0), float2(1, 1) };
    float2 local = corners[index % 6];
    float2 uv = float2((float(index / 6) + local.x) / 16.0, local.y);
    float yaw = u.camera.z + (uv.x - 0.5) * u.size.y;
    float radius = u.size.x * cos(u.camera.w);
    float3 world = float3(radius * sin(yaw), u.size.x * sin(u.camera.w) + (0.5 - uv.y) * u.size.z, radius * cos(yaw));
    float4 q = float4(-u.rotation.xyz, u.rotation.w);
    float3 view = world + 2.0 * cross(q.xyz, cross(q.xyz, world) + q.w * world);
    float2 clip = float2(view.x / (u.camera.y * u.camera.x), view.y / u.camera.y);
    float edge = max(abs(clip.x), abs(clip.y)) / max(0.01, view.z);
    return { float4(clip, 0, view.z), uv, 1.0 - smoothstep(0.84, 1.0, edge) };
}

fragment half4 worldSubtitleFragment(WorldSubtitleVertex in [[stage_in]],
                                     constant WorldSubtitleUniforms &u [[buffer(0)]],
                                     texture2d<float> caption [[texture(0)]]) {
    constexpr sampler readCaption(address::clamp_to_edge, filter::linear);
    float4 pixel = caption.sample(readCaption, in.uv);
    if (u.size.w > 0.5 && pixel.a > 0.0) {
        float3 linear = convertPrimaries(toLinearSRGB(pixel.rgb / pixel.a), 0, true);
        pixel.rgb = (u.size.w > 1.5 ? fromLinearSRGB(linear) : linear) * pixel.a;
    }
    return half4(pixel * in.opacity);
}
