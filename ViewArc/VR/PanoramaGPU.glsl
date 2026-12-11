//!PARAM viewarc_projection
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_stereo
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_packing
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_eye
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_viewport_aspect
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_fov
//!TYPE DYNAMIC float
1.3962634

//!PARAM viewarc_qx
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_qy
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_qz
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_qw
//!TYPE DYNAMIC float
1.0

//!PARAM viewarc_plane_mode
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_display
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_eye_swap
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_flip_x
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_flip_y
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_flat_fill
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_ipd
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_k1
//!TYPE DYNAMIC float
0.22

//!PARAM viewarc_k2
//!TYPE DYNAMIC float
0.24

//!PARAM viewarc_fisheye_half_fov
//!TYPE DYNAMIC float
1.5707963

//!PARAM viewarc_fisheye_circle_scale
//!TYPE DYNAMIC float
1.0

//!PARAM viewarc_fisheye_feather
//!TYPE DYNAMIC float
0.006

//!PARAM viewarc_fisheye_curve
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_fisheye_aspect_mode
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_fisheye_offset_x
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_fisheye_offset_y
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_fisheye_eye_x
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_fisheye_eye_y
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_fisheye_poly_linear
//!TYPE DYNAMIC float
1.0

//!PARAM viewarc_fisheye_poly_cubic
//!TYPE DYNAMIC float
0.0

//!PARAM viewarc_cube_padding
//!TYPE DYNAMIC float
0.0

//!HOOK LUMA
//!HOOK CHROMA
//!HOOK ALPHA
//!HOOK RGB
//!BIND HOOKED
//!WIDTH OUTPUT.w
//!HEIGHT OUTPUT.h
//!OFFSET ALIGN
//!WHEN viewarc_plane_mode 0.5 > viewarc_projection 0.5 > * viewarc_projection 3 = ! * viewarc_projection 11 = ! *
//!DESC ViewArc panorama from original planes

struct ArcView {
    vec2 screen;
    float aspect;
    int eye;
    bool visible;
};

struct ArcSample {
    vec2 uv;
    vec2 lower;
    vec2 upper;
    bool wraps;
    bool visible;
    float mask;
};

const float arcPi = 3.14159265358979323846;

ArcView arcView(vec2 position, float aspect, int eye, bool headset, bool eyeSwap, vec3 optics) {
    vec2 screen = position * 2.0 - 1.0;
    bool visible = true;
    if (headset) {
        eye = position.x < 0.5 ? 0 : 1;
        screen.x = (position.x * 2.0 - float(eye)) * 2.0 - 1.0;
        screen.x -= eye == 0 ? optics.x : -optics.x;
        float r2 = dot(screen, screen);
        screen *= 1.0 + r2 * (optics.y + r2 * optics.z);
        visible = max(abs(screen.x), abs(screen.y)) <= 1.0;
        aspect *= 0.5;
    }
    return ArcView(screen, aspect, eyeSwap ? 1 - eye : eye, visible);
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

float arcLongitude(vec3 ray) {
    return ray.z == 0.0 ? sign(ray.x) * (arcPi * 0.5) : atan(ray.x, ray.z);
}

ArcSample arcCube(vec3 ray, bool equiangular, vec2 fullEyePixels) {
    vec3 a = abs(ray);
    int face;
    vec2 withinFace;
    if (a.z >= max(a.x, a.y)) {
        face = ray.z > 0.0 ? 4 : 5;
        withinFace = vec2(ray.z > 0.0 ? ray.x : -ray.x, -ray.y) / a.z;
    } else if (a.x >= a.y) {
        face = ray.x > 0.0 ? 0 : 1;
        withinFace = vec2(ray.x > 0.0 ? -ray.z : ray.z, -ray.y) / a.x;
    } else {
        face = ray.y > 0.0 ? 2 : 3;
        withinFace = vec2(ray.x, ray.y > 0.0 ? ray.z : -ray.z) / a.y;
    }
    if (equiangular) {
        // EAC 3x2 uses left/front/right over down/back/up, with rotated bottom faces.
        const int faces[6] = int[6](2, 0, 5, 3, 1, 4);
        face = faces[face];
        if (face == 4) withinFace = vec2(-withinFace.y, withinFace.x);
        else if (face >= 3) withinFace = vec2(withinFace.y, -withinFace.x);
        withinFace = atan(withinFace) * (4.0 / arcPi);
    }
    vec2 grid = vec2(float(face % 3), float(face / 3));
    vec2 tile = vec2(1.0 / 3.0, 0.5);
    vec2 padding = min(vec2(equiangular ? 2.0 : viewarc_cube_padding) / fullEyePixels, tile * 0.49);
    vec2 lower = padding + grid * tile;
    if (equiangular) {
        tile.x = (1.0 - 2.0 * padding.x) / 3.0;
        lower.x = padding.x + grid.x * tile.x;
    } else {
        tile.x -= 2.0 * padding.x;
    }
    tile.y -= 2.0 * padding.y;
    vec2 upper = lower + tile;
    return ArcSample(lower + (withinFace * 0.5 + 0.5) * tile, lower, upper, false, true, 1.0);
}

ArcSample arcDualFisheye(vec3 ray, vec2 eyeSize) {
    // The v360 dual-fisheye atlas stores back on the left and front on the right.
    bool front = ray.z >= 0.0;
    float lensX = front ? 0.5 : 0.0;
    vec2 lensSize = eyeSize * vec2(0.5, 1.0);
    int stereo = int(viewarc_stereo);
    if (int(viewarc_packing) == 2) lensSize *= vec2(stereo == 1 ? 2.0 : 1.0, stereo == 2 ? 2.0 : 1.0);
    vec2 radius = 0.5 * min(lensSize.x, lensSize.y) / lensSize;
    float lengthXY = length(ray.xy);
    vec2 polar = lengthXY > 1e-6 ? vec2(front ? ray.x : -ray.x, -ray.y) / lengthXY : vec2(0.0);
    float theta = ray.z == 0.0 ? arcPi * 0.5 : atan(lengthXY, abs(ray.z));
    vec2 lensUV = 0.5 + polar * (theta * (2.0 / arcPi)) * radius;
    return ArcSample(vec2(lensX + lensUV.x * 0.5, lensUV.y),
                     vec2(lensX, 0.0), vec2(lensX + 0.5, 1.0), false, true, 1.0);
}

vec3 arcFisheye(vec3 ray, int eye, vec2 eyeSize, float theta, float t) {
    int curve = int(viewarc_fisheye_curve);
    float radius = t;
    if (curve == 1) radius = sin(theta * 0.5) / sin(viewarc_fisheye_half_fov * 0.5);
    else if (curve == 2) radius = tan(theta * 0.5) / tan(min(viewarc_fisheye_half_fov, 2.70526) * 0.5);
    else if (curve == 3) radius = t * (viewarc_fisheye_poly_linear + t * t * viewarc_fisheye_poly_cubic);

    int stereo = int(viewarc_stereo);
    bool halfPacking = int(viewarc_packing) == 2;
    vec2 pack = vec2(stereo == 1 && halfPacking ? 2.0 : 1.0, stereo == 2 && halfPacking ? 2.0 : 1.0);
    float aspect = (eyeSize.x * pack.x) / max(eyeSize.y * pack.y, 1.0);
    vec2 baseRadius = viewarc_fisheye_aspect_mode > 0.5 ? vec2(0.5) :
        (aspect >= 1.0 ? vec2(0.5 / aspect, 0.5) : vec2(0.5, 0.5 * aspect));
    float direction = eye == 0 ? 1.0 : -1.0;
    vec2 eyeShift = stereo == 0 ? vec2(0.0) :
        vec2(direction, -direction * 0.5) * vec2(viewarc_fisheye_eye_x, viewarc_fisheye_eye_y);
    vec2 center = vec2(0.5) + vec2(viewarc_fisheye_offset_x, viewarc_fisheye_offset_y) + eyeShift;
    float lengthXY = length(ray.xy);
    vec2 polar = lengthXY > 1e-6 ? vec2(ray.x, -ray.y) / lengthXY : vec2(0.0);
    vec2 uv = center + polar * (radius * viewarc_fisheye_circle_scale * baseRadius);
    float radialMask = 1.0 - smoothstep(max(0.0, 1.0 - viewarc_fisheye_feather), 1.0, t);
    vec2 edgeDist = min(uv, 1.0 - uv);
    vec2 rect = smoothstep(vec2(0.0), max(vec2(0.002), 2.0 / eyeSize), edgeDist);
    return vec3(uv, radialMask * rect.x * rect.y);
}

float arcFisheyeTheta(vec3 ray) {
    return ray.z == 0.0 ? 1.57079632679 : atan(length(ray.xy), ray.z);
}

ArcSample arcMap(ArcView view, vec4 rotation, int projection, int fill, float tangent, float videoAspect,
                 bool flipX, bool flipY, vec2 fullEyePixels) {
    vec2 uv = vec2(0.0);
    bool visible = view.visible;
    bool wraps = projection == 2;
    videoAspect = arcDisplayAspect(videoAspect, fill);
    if (projection == 0) {
        vec2 ratios = vec2(view.aspect / videoAspect, videoAspect / view.aspect);
        vec2 scale = fill == 1 ? min(vec2(1.0), ratios) : fill == 2 ? vec2(1.0) : max(vec2(1.0), ratios);
        vec2 fitted = view.screen * scale;
        visible = visible && max(abs(fitted.x), abs(fitted.y)) <= 1.0;
        uv = fitted * 0.5 + 0.5;
        if (flipX) uv.x = 1.0 - uv.x;
        if (flipY) uv.y = 1.0 - uv.y;
    } else {
        vec3 local = normalize(vec3(view.screen.x * tangent * view.aspect, -view.screen.y * tangent, 1.0));
        vec3 ray = local + 2.0 * cross(rotation.xyz, cross(rotation.xyz, local) + rotation.w * local);
        if (flipX) ray.x = -ray.x;
        if (flipY) ray.y = -ray.y;
        if (!visible) return ArcSample(uv, vec2(0.0), vec2(1.0), false, false, 0.0);
        if (projection == 8 || projection == 9) return arcCube(ray, projection == 9, fullEyePixels);
        if (projection == 10) return arcDualFisheye(ray, fullEyePixels);
        if (projection >= 4 && projection <= 7) {
            float theta = arcFisheyeTheta(ray);
            float t = theta / viewarc_fisheye_half_fov;
            // Extend source sampling before the RGB mask, so chroma interpolation sees the same edge as luma.
            float limit = 1.0 + 2.0 * viewarc_fisheye_feather;
            if (t >= limit) return ArcSample(uv, vec2(0.0), vec2(1.0), false, false, 0.0);
            vec3 fish = arcFisheye(ray, view.eye, fullEyePixels, theta, t);
            return ArcSample(fish.xy, vec2(0.0), vec2(1.0), false, true, 1.0);
        } else if (projection == 3 || projection == 11) {
            float halfArc = arcPi * (projection == 11 ? 0.5 : 0.35);
            uv = vec2(0.5 + arcLongitude(ray) / (2.0 * halfArc),
                      0.5 - ray.y * videoAspect / (2.0 * halfArc * max(length(ray.xz), 0.00001)));
            visible = min(uv.x, uv.y) >= 0.0 && max(uv.x, uv.y) <= 1.0;
        } else {
            if (projection == 1 && ray.z < 0.0) visible = false;
            uv = vec2(0.5 + arcLongitude(ray) / (wraps ? 2.0 * arcPi : arcPi),
                      0.5 - asin(clamp(ray.y, -1.0, 1.0)) / arcPi);
        }
    }
    return ArcSample(uv, vec2(0.0), vec2(1.0), wraps, visible, 1.0);
}

// Sampling keeps both eye and cube-face boundaries at texel centers.
vec4 arcSample(ArcSample mapped, vec2 eyeOrigin, vec2 eyeSize, vec2 shift) {
    vec2 pixel = mapped.uv * eyeSize + shift;
    vec2 first = eyeOrigin + ceil(mapped.lower * eyeSize) + 0.5;
    vec2 last = eyeOrigin + floor(mapped.upper * eyeSize) - 0.5;
    last = max(first, last);
    if (mapped.wraps) {
        pixel.x = mod(pixel.x, eyeSize.x);
        if (pixel.x < 0.5 || pixel.x > eyeSize.x - 0.5) {
            float y = clamp(eyeOrigin.y + pixel.y, first.y, last.y);
            float weight = pixel.x < 0.5 ? 0.5 - pixel.x : eyeSize.x + 0.5 - pixel.x;
            return mix(HOOKED_tex(vec2(first.x, y) / HOOKED_size),
                       HOOKED_tex(vec2(last.x, y) / HOOKED_size), weight);
        }
    }
    return HOOKED_tex(clamp(eyeOrigin + pixel, first, last) / HOOKED_size);
}

vec4 hook() {
    // ALIGN clears the output-plane offset. Apply the original chroma offset
    // only when sampling the source, after computing the common viewport ray.
    vec2 position = HOOKED_pos - HOOKED_off / HOOKED_size;
    // The MoltenVK swapchain and mpv's destination rectangle may resize on different frames.
    float aspect = viewarc_viewport_aspect > 0.0 ? viewarc_viewport_aspect : abs(target_size.x / target_size.y);
    ArcView view = arcView(position, aspect, int(viewarc_eye), viewarc_display > 0.5,
                           viewarc_eye_swap > 0.5, vec3(viewarc_ipd, viewarc_k1, viewarc_k2));
    int stereo = int(viewarc_stereo);
    vec2 source = input_size;
    vec2 split = stereo == 1 ? vec2(0.5, 1.0) : stereo == 2 ? vec2(1.0, 0.5) : vec2(1.0);
    vec4 rotation = vec4(viewarc_qx, viewarc_qy, viewarc_qz, viewarc_qw);
    ArcSample mapped = arcMap(view, rotation, int(viewarc_projection), int(viewarc_flat_fill),
                              tan(viewarc_fov * 0.5), arcFlatAspect(source.x / source.y, stereo, int(viewarc_packing)),
                              viewarc_flip_x > 0.5, viewarc_flip_y > 0.5, max(vec2(1.0), floor(source * split)));
    if (!mapped.visible) {
#ifdef CHROMA_size
        return vec4(0.5, 0.5, 0.0, 1.0);
#else
        return vec4(0.0, 0.0, 0.0, 1.0);
#endif
    }
    vec2 eyeSize = max(vec2(1.0), floor(HOOKED_size * split));
    vec2 origin = view.eye == 0 ? vec2(0.0) : ceil(HOOKED_size * (vec2(1.0) - split));
    return arcSample(mapped, origin, eyeSize, HOOKED_off);
}

//!HOOK MAIN
//!BIND HOOKED
//!WIDTH OUTPUT.w
//!HEIGHT OUTPUT.h
//!WHEN viewarc_plane_mode 0.5 > ! viewarc_projection 0.5 < + viewarc_projection 3 = + viewarc_projection 11 = +
//!DESC ViewArc panorama RGB projection

// Full RGB is the fallback for inputs and projections without plane sampling.
struct ArcView {
    vec2 screen;
    float aspect;
    int eye;
    bool visible;
};

struct ArcSample {
    vec2 uv;
    vec2 lower;
    vec2 upper;
    bool wraps;
    bool visible;
    float mask;
};

const float arcPi = 3.14159265358979323846;

ArcView arcView(vec2 position, float aspect, int eye, bool headset, bool eyeSwap, vec3 optics) {
    vec2 screen = position * 2.0 - 1.0;
    bool visible = true;
    if (headset) {
        eye = position.x < 0.5 ? 0 : 1;
        screen.x = (position.x * 2.0 - float(eye)) * 2.0 - 1.0;
        screen.x -= eye == 0 ? optics.x : -optics.x;
        float r2 = dot(screen, screen);
        screen *= 1.0 + r2 * (optics.y + r2 * optics.z);
        visible = max(abs(screen.x), abs(screen.y)) <= 1.0;
        aspect *= 0.5;
    }
    return ArcView(screen, aspect, eyeSwap ? 1 - eye : eye, visible);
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

float arcLongitude(vec3 ray) {
    return ray.z == 0.0 ? sign(ray.x) * (arcPi * 0.5) : atan(ray.x, ray.z);
}

ArcSample arcCube(vec3 ray, bool equiangular, vec2 fullEyePixels) {
    vec3 a = abs(ray);
    int face;
    vec2 withinFace;
    if (a.z >= max(a.x, a.y)) {
        face = ray.z > 0.0 ? 4 : 5;
        withinFace = vec2(ray.z > 0.0 ? ray.x : -ray.x, -ray.y) / a.z;
    } else if (a.x >= a.y) {
        face = ray.x > 0.0 ? 0 : 1;
        withinFace = vec2(ray.x > 0.0 ? -ray.z : ray.z, -ray.y) / a.x;
    } else {
        face = ray.y > 0.0 ? 2 : 3;
        withinFace = vec2(ray.x, ray.y > 0.0 ? ray.z : -ray.z) / a.y;
    }
    if (equiangular) {
        // EAC 3x2 uses left/front/right over down/back/up, with rotated bottom faces.
        const int faces[6] = int[6](2, 0, 5, 3, 1, 4);
        face = faces[face];
        if (face == 4) withinFace = vec2(-withinFace.y, withinFace.x);
        else if (face >= 3) withinFace = vec2(withinFace.y, -withinFace.x);
        withinFace = atan(withinFace) * (4.0 / arcPi);
    }
    vec2 grid = vec2(float(face % 3), float(face / 3));
    vec2 tile = vec2(1.0 / 3.0, 0.5);
    vec2 padding = min(vec2(equiangular ? 2.0 : viewarc_cube_padding) / fullEyePixels, tile * 0.49);
    vec2 lower = padding + grid * tile;
    if (equiangular) {
        tile.x = (1.0 - 2.0 * padding.x) / 3.0;
        lower.x = padding.x + grid.x * tile.x;
    } else {
        tile.x -= 2.0 * padding.x;
    }
    tile.y -= 2.0 * padding.y;
    vec2 upper = lower + tile;
    return ArcSample(lower + (withinFace * 0.5 + 0.5) * tile, lower, upper, false, true, 1.0);
}

ArcSample arcDualFisheye(vec3 ray, vec2 eyeSize) {
    // The v360 dual-fisheye atlas stores back on the left and front on the right.
    bool front = ray.z >= 0.0;
    float lensX = front ? 0.5 : 0.0;
    vec2 lensSize = eyeSize * vec2(0.5, 1.0);
    int stereo = int(viewarc_stereo);
    if (int(viewarc_packing) == 2) lensSize *= vec2(stereo == 1 ? 2.0 : 1.0, stereo == 2 ? 2.0 : 1.0);
    vec2 radius = 0.5 * min(lensSize.x, lensSize.y) / lensSize;
    float lengthXY = length(ray.xy);
    vec2 polar = lengthXY > 1e-6 ? vec2(front ? ray.x : -ray.x, -ray.y) / lengthXY : vec2(0.0);
    float theta = ray.z == 0.0 ? arcPi * 0.5 : atan(lengthXY, abs(ray.z));
    vec2 lensUV = 0.5 + polar * (theta * (2.0 / arcPi)) * radius;
    return ArcSample(vec2(lensX + lensUV.x * 0.5, lensUV.y),
                     vec2(lensX, 0.0), vec2(lensX + 0.5, 1.0), false, true, 1.0);
}

vec3 arcFisheye(vec3 ray, int eye, vec2 eyeSize, float theta, float t) {
    int curve = int(viewarc_fisheye_curve);
    float radius = t;
    if (curve == 1) radius = sin(theta * 0.5) / sin(viewarc_fisheye_half_fov * 0.5);
    else if (curve == 2) radius = tan(theta * 0.5) / tan(min(viewarc_fisheye_half_fov, 2.70526) * 0.5);
    else if (curve == 3) radius = t * (viewarc_fisheye_poly_linear + t * t * viewarc_fisheye_poly_cubic);

    int stereo = int(viewarc_stereo);
    bool halfPacking = int(viewarc_packing) == 2;
    vec2 pack = vec2(stereo == 1 && halfPacking ? 2.0 : 1.0, stereo == 2 && halfPacking ? 2.0 : 1.0);
    float aspect = (eyeSize.x * pack.x) / max(eyeSize.y * pack.y, 1.0);
    vec2 baseRadius = viewarc_fisheye_aspect_mode > 0.5 ? vec2(0.5) :
        (aspect >= 1.0 ? vec2(0.5 / aspect, 0.5) : vec2(0.5, 0.5 * aspect));
    float direction = eye == 0 ? 1.0 : -1.0;
    vec2 eyeShift = stereo == 0 ? vec2(0.0) :
        vec2(direction, -direction * 0.5) * vec2(viewarc_fisheye_eye_x, viewarc_fisheye_eye_y);
    vec2 center = vec2(0.5) + vec2(viewarc_fisheye_offset_x, viewarc_fisheye_offset_y) + eyeShift;
    float lengthXY = length(ray.xy);
    vec2 polar = lengthXY > 1e-6 ? vec2(ray.x, -ray.y) / lengthXY : vec2(0.0);
    vec2 uv = center + polar * (radius * viewarc_fisheye_circle_scale * baseRadius);
    float radialMask = 1.0 - smoothstep(max(0.0, 1.0 - viewarc_fisheye_feather), 1.0, t);
    vec2 edgeDist = min(uv, 1.0 - uv);
    vec2 rect = smoothstep(vec2(0.0), max(vec2(0.002), 2.0 / eyeSize), edgeDist);
    return vec3(uv, radialMask * rect.x * rect.y);
}

float arcFisheyeTheta(vec3 ray) {
    return ray.z == 0.0 ? 1.57079632679 : atan(length(ray.xy), ray.z);
}

ArcSample arcMap(ArcView view, vec4 rotation, int projection, int fill, float tangent, float videoAspect,
                 bool flipX, bool flipY, vec2 fullEyePixels) {
    vec2 uv = vec2(0.0);
    bool visible = view.visible;
    bool wraps = projection == 2;
    videoAspect = arcDisplayAspect(videoAspect, fill);
    if (projection == 0) {
        vec2 ratios = vec2(view.aspect / videoAspect, videoAspect / view.aspect);
        vec2 scale = fill == 1 ? min(vec2(1.0), ratios) : fill == 2 ? vec2(1.0) : max(vec2(1.0), ratios);
        vec2 fitted = view.screen * scale;
        visible = visible && max(abs(fitted.x), abs(fitted.y)) <= 1.0;
        uv = fitted * 0.5 + 0.5;
        if (flipX) uv.x = 1.0 - uv.x;
        if (flipY) uv.y = 1.0 - uv.y;
    } else {
        vec3 local = normalize(vec3(view.screen.x * tangent * view.aspect, -view.screen.y * tangent, 1.0));
        vec3 ray = local + 2.0 * cross(rotation.xyz, cross(rotation.xyz, local) + rotation.w * local);
        if (flipX) ray.x = -ray.x;
        if (flipY) ray.y = -ray.y;
        if (!visible) return ArcSample(uv, vec2(0.0), vec2(1.0), false, false, 0.0);
        if (projection == 8 || projection == 9) return arcCube(ray, projection == 9, fullEyePixels);
        if (projection == 10) return arcDualFisheye(ray, fullEyePixels);
        if (projection >= 4 && projection <= 7) {
            float theta = arcFisheyeTheta(ray);
            float t = theta / viewarc_fisheye_half_fov;
            if (t >= 1.0) return ArcSample(uv, vec2(0.0), vec2(1.0), false, false, 0.0);
            vec3 fish = arcFisheye(ray, view.eye, fullEyePixels, theta, t);
            return ArcSample(fish.xy, vec2(0.0), vec2(1.0), false, fish.z > 0.0, fish.z);
        } else if (projection == 3 || projection == 11) {
            float halfArc = arcPi * (projection == 11 ? 0.5 : 0.35);
            uv = vec2(0.5 + arcLongitude(ray) / (2.0 * halfArc),
                      0.5 - ray.y * videoAspect / (2.0 * halfArc * max(length(ray.xz), 0.00001)));
            visible = min(uv.x, uv.y) >= 0.0 && max(uv.x, uv.y) <= 1.0;
        } else {
            if (projection == 1 && ray.z < 0.0) visible = false;
            uv = vec2(0.5 + arcLongitude(ray) / (wraps ? 2.0 * arcPi : arcPi),
                      0.5 - asin(clamp(ray.y, -1.0, 1.0)) / arcPi);
        }
    }
    return ArcSample(uv, vec2(0.0), vec2(1.0), wraps, visible, 1.0);
}

// Sampling keeps both eye and cube-face boundaries at texel centers.
vec4 arcSample(ArcSample mapped, vec2 eyeOrigin, vec2 eyeSize, vec2 shift) {
    vec2 pixel = mapped.uv * eyeSize + shift;
    vec2 first = eyeOrigin + ceil(mapped.lower * eyeSize) + 0.5;
    vec2 last = eyeOrigin + floor(mapped.upper * eyeSize) - 0.5;
    last = max(first, last);
    if (mapped.wraps) {
        pixel.x = mod(pixel.x, eyeSize.x);
        if (pixel.x < 0.5 || pixel.x > eyeSize.x - 0.5) {
            float y = clamp(eyeOrigin.y + pixel.y, first.y, last.y);
            float weight = pixel.x < 0.5 ? 0.5 - pixel.x : eyeSize.x + 0.5 - pixel.x;
            return mix(HOOKED_tex(vec2(first.x, y) / HOOKED_size),
                       HOOKED_tex(vec2(last.x, y) / HOOKED_size), weight);
        }
    }
    return HOOKED_tex(clamp(eyeOrigin + pixel, first, last) / HOOKED_size);
}

vec4 hook() {
    vec2 position = HOOKED_pos;
    float aspect = viewarc_viewport_aspect > 0.0 ? viewarc_viewport_aspect : abs(target_size.x / target_size.y);
    ArcView view = arcView(position, aspect, int(viewarc_eye), viewarc_display > 0.5,
                           viewarc_eye_swap > 0.5, vec3(viewarc_ipd, viewarc_k1, viewarc_k2));
    int stereo = int(viewarc_stereo);
    vec2 source = HOOKED_size;
    vec2 split = stereo == 1 ? vec2(0.5, 1.0) : stereo == 2 ? vec2(1.0, 0.5) : vec2(1.0);
    vec4 rotation = vec4(viewarc_qx, viewarc_qy, viewarc_qz, viewarc_qw);
    ArcSample mapped = arcMap(view, rotation, int(viewarc_projection), int(viewarc_flat_fill),
                              tan(viewarc_fov * 0.5), arcFlatAspect(source.x / source.y, stereo, int(viewarc_packing)),
                              viewarc_flip_x > 0.5, viewarc_flip_y > 0.5, max(vec2(1.0), floor(source * split)));
    if (!mapped.visible) return vec4(0.0, 0.0, 0.0, 1.0);
    vec2 eyeSize = max(vec2(1.0), floor(HOOKED_size * split));
    vec2 origin = view.eye == 0 ? vec2(0.0) : ceil(HOOKED_size * (vec2(1.0) - split));
    vec4 color = arcSample(mapped, origin, eyeSize, vec2(0.0));
    return vec4(color.rgb * mapped.mask, color.a);
}

//!HOOK MAIN
//!BIND HOOKED
//!WIDTH OUTPUT.w
//!HEIGHT OUTPUT.h
//!WHEN viewarc_plane_mode 0.5 > viewarc_projection 0.5 > * viewarc_projection 3 = ! * viewarc_projection 11 = ! * viewarc_projection 1 = viewarc_projection 3.5 > viewarc_projection 7.5 < * + viewarc_display 0.5 > + *
//!DESC ViewArc mask after planar projection

struct ArcView {
    vec2 screen;
    float aspect;
    int eye;
    bool visible;
};

ArcView arcView(vec2 position, float aspect, int eye, bool headset, bool eyeSwap, vec3 optics) {
    vec2 screen = position * 2.0 - 1.0;
    bool visible = true;
    if (headset) {
        eye = position.x < 0.5 ? 0 : 1;
        screen.x = (position.x * 2.0 - float(eye)) * 2.0 - 1.0;
        screen.x -= eye == 0 ? optics.x : -optics.x;
        float r2 = dot(screen, screen);
        screen *= 1.0 + r2 * (optics.y + r2 * optics.z);
        visible = max(abs(screen.x), abs(screen.y)) <= 1.0;
        aspect *= 0.5;
    }
    return ArcView(screen, aspect, eyeSwap ? 1 - eye : eye, visible);
}

vec3 arcFisheye(vec3 ray, int eye, vec2 eyeSize, float theta, float t) {
    int curve = int(viewarc_fisheye_curve);
    float radius = t;
    if (curve == 1) radius = sin(theta * 0.5) / sin(viewarc_fisheye_half_fov * 0.5);
    else if (curve == 2) radius = tan(theta * 0.5) / tan(min(viewarc_fisheye_half_fov, 2.70526) * 0.5);
    else if (curve == 3) radius = t * (viewarc_fisheye_poly_linear + t * t * viewarc_fisheye_poly_cubic);

    int stereo = int(viewarc_stereo);
    bool halfPacking = int(viewarc_packing) == 2;
    vec2 pack = vec2(stereo == 1 && halfPacking ? 2.0 : 1.0, stereo == 2 && halfPacking ? 2.0 : 1.0);
    float aspect = (eyeSize.x * pack.x) / max(eyeSize.y * pack.y, 1.0);
    vec2 baseRadius = viewarc_fisheye_aspect_mode > 0.5 ? vec2(0.5) :
        (aspect >= 1.0 ? vec2(0.5 / aspect, 0.5) : vec2(0.5, 0.5 * aspect));
    float direction = eye == 0 ? 1.0 : -1.0;
    vec2 eyeShift = stereo == 0 ? vec2(0.0) :
        vec2(direction, -direction * 0.5) * vec2(viewarc_fisheye_eye_x, viewarc_fisheye_eye_y);
    vec2 center = vec2(0.5) + vec2(viewarc_fisheye_offset_x, viewarc_fisheye_offset_y) + eyeShift;
    float lengthXY = length(ray.xy);
    vec2 polar = lengthXY > 1e-6 ? vec2(ray.x, -ray.y) / lengthXY : vec2(0.0);
    vec2 uv = center + polar * (radius * viewarc_fisheye_circle_scale * baseRadius);
    float radialMask = 1.0 - smoothstep(max(0.0, 1.0 - viewarc_fisheye_feather), 1.0, t);
    vec2 edgeDist = min(uv, 1.0 - uv);
    vec2 rect = smoothstep(vec2(0.0), max(vec2(0.002), 2.0 / eyeSize), edgeDist);
    return vec3(uv, radialMask * rect.x * rect.y);
}

float arcFisheyeTheta(vec3 ray) {
    return ray.z == 0.0 ? 1.57079632679 : atan(length(ray.xy), ray.z);
}

// Plane sampling has already mapped both luma and chroma. Apply the shared mask after conversion to RGB.
vec4 hook() {
    vec2 position = HOOKED_pos;
    float aspect = viewarc_viewport_aspect > 0.0 ? viewarc_viewport_aspect : abs(target_size.x / target_size.y);
    ArcView view = arcView(position, aspect, int(viewarc_eye), viewarc_display > 0.5,
                           viewarc_eye_swap > 0.5, vec3(viewarc_ipd, viewarc_k1, viewarc_k2));
    if (!view.visible) return vec4(0.0, 0.0, 0.0, 1.0);
    int projection = int(viewarc_projection);
    float mask = 1.0;
    if (projection == 1 || (projection >= 4 && projection <= 7)) {
        float tangent = tan(viewarc_fov * 0.5);
        vec3 local = normalize(vec3(view.screen.x * tangent * view.aspect, -view.screen.y * tangent, 1.0));
        vec4 rotation = vec4(viewarc_qx, viewarc_qy, viewarc_qz, viewarc_qw);
        vec3 ray = local + 2.0 * cross(rotation.xyz, cross(rotation.xyz, local) + rotation.w * local);
        if (projection == 1 && ray.z < 0.0) return vec4(0.0, 0.0, 0.0, 1.0);
        if (projection >= 4) {
            if (viewarc_flip_x > 0.5) ray.x = -ray.x;
            if (viewarc_flip_y > 0.5) ray.y = -ray.y;
            float theta = arcFisheyeTheta(ray);
            float t = theta / viewarc_fisheye_half_fov;
            if (t >= 1.0) return vec4(0.0, 0.0, 0.0, 1.0);
            int stereo = int(viewarc_stereo);
            vec2 split = stereo == 1 ? vec2(0.5, 1.0) : stereo == 2 ? vec2(1.0, 0.5) : vec2(1.0);
            vec2 eyeSize = max(vec2(1.0), floor(input_size * split));
            mask = arcFisheye(ray, view.eye, eyeSize, theta, t).z;
            if (mask <= 0.0) return vec4(0.0, 0.0, 0.0, 1.0);
        }
    }
    vec4 color = HOOKED_tex(position);
    return vec4(color.rgb * mask, color.a);
}
