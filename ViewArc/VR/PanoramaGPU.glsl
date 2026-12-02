//!PARAM viewarc_projection
//!TYPE DYNAMIC float
//!MINIMUM 0
//!MAXIMUM 2
0.0

//!PARAM viewarc_stereo
//!TYPE DYNAMIC float
//!MINIMUM 0
//!MAXIMUM 2
0.0

//!PARAM viewarc_packing
//!TYPE DYNAMIC float
//!MINIMUM 0
//!MAXIMUM 2
0.0

//!PARAM viewarc_eye
//!TYPE DYNAMIC float
//!MINIMUM 0
//!MAXIMUM 1
0.0

//!PARAM viewarc_viewport_aspect
//!TYPE DYNAMIC float
//!MINIMUM 0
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
//!MINIMUM 0
//!MAXIMUM 1
0.0

//!HOOK LUMA
//!HOOK CHROMA
//!BIND HOOKED
//!WIDTH OUTPUT.w
//!HEIGHT OUTPUT.h
//!OFFSET ALIGN
//!WHEN viewarc_plane_mode 0.5 > viewarc_projection 0.5 > *
//!DESC ViewArc panorama from input planes

// The host selects this pass for full, upright planes with known geometry.
// The eye split must fall on a sample boundary in every plane.
vec4 viewarc_plane_sample(vec2 uv, vec2 eyeOrigin, vec2 eyeSize, bool wraps) {
    vec2 pixel = uv * eyeSize + HOOKED_off;
    if (wraps) {
        pixel.x = mod(pixel.x, eyeSize.x);
        if (pixel.x < 0.5 || pixel.x > eyeSize.x - 0.5) {
            float y = eyeOrigin.y + clamp(pixel.y, 0.5, eyeSize.y - 0.5);
            float left = eyeOrigin.x + 0.5;
            float right = eyeOrigin.x + eyeSize.x - 0.5;
            float rightWeight = pixel.x < 0.5 ? 0.5 - pixel.x : eyeSize.x + 0.5 - pixel.x;
            vec4 a = HOOKED_tex(vec2(left, y) / HOOKED_size);
            vec4 b = HOOKED_tex(vec2(right, y) / HOOKED_size);
            return mix(a, b, rightWeight);
        }
    }
    pixel = eyeOrigin + clamp(pixel, vec2(0.5), eyeSize - vec2(0.5));
    return HOOKED_tex(pixel / HOOKED_size);
}

vec4 hook() {
    const float pi = 3.14159265358979323846;
    // ALIGN incorporates the plane offset in the varying. Cancel it for the
    // common view ray, then apply it only when sampling the source plane.
    vec2 screen = (HOOKED_pos - HOOKED_off / HOOKED_size) * 2.0 - 1.0;
    float aspect = viewarc_viewport_aspect > 0.0 ? viewarc_viewport_aspect : abs(target_size.x / target_size.y);
    float tangent = tan(viewarc_fov * 0.5);
    vec3 localRay = normalize(vec3(screen.x * tangent * aspect, -screen.y * tangent, 1.0));
    vec4 rotation = vec4(viewarc_qx, viewarc_qy, viewarc_qz, viewarc_qw);
    vec3 ray = localRay + 2.0 * cross(rotation.xyz, cross(rotation.xyz, localRay) + rotation.w * localRay);
    bool fullSphere = viewarc_projection > 1.5;
    float longitude = ray.z == 0.0 ? sign(ray.x) * (pi * 0.5) : atan(ray.x, ray.z);
    float latitude = asin(clamp(ray.y, -1.0, 1.0));
    vec2 uv = vec2(0.5 + longitude / (fullSphere ? 2.0 * pi : pi), 0.5 - latitude / pi);

    vec2 eyeSize = HOOKED_size;
    vec2 eyeOrigin = vec2(0.0);
    if (viewarc_stereo > 1.5) {
        eyeSize.y *= 0.5;
        if (viewarc_eye > 0.5) eyeOrigin.y = eyeSize.y;
    } else if (viewarc_stereo > 0.5) {
        eyeSize.x *= 0.5;
        if (viewarc_eye > 0.5) eyeOrigin.x = eyeSize.x;
    }
    return viewarc_plane_sample(uv, eyeOrigin, eyeSize, fullSphere);
}

//!HOOK MAIN
//!BIND HOOKED
//!WIDTH OUTPUT.w
//!HEIGHT OUTPUT.h
//!WHEN viewarc_plane_mode 0.5 < viewarc_projection 1.5 < +
//!DESC ViewArc panorama projection

// MAIN either projects the full RGB input, or masks the output-sized VR180
// image from the input-plane pass. Full-sphere input-plane output needs no mask.
const float viewarc_pi = 3.14159265358979323846;

float viewarc_flat_aspect(float packedAspect) {
    bool automaticPacking = viewarc_packing < 0.5;
    bool halfPacking = viewarc_packing > 1.5;
    if (viewarc_stereo > 1.5) {
        return halfPacking || (automaticPacking && packedAspect > 1.2) ? packedAspect : packedAspect * 2.0;
    }
    if (viewarc_stereo > 0.5) {
        return halfPacking || (automaticPacking && packedAspect < 2.65) ? packedAspect : packedAspect * 0.5;
    }
    return packedAspect;
}

vec3 viewarc_rotate(vec4 rotation, vec3 direction) {
    return direction + 2.0 * cross(rotation.xyz, cross(rotation.xyz, direction) + rotation.w * direction);
}

vec4 viewarc_sample(vec2 uv, vec2 eyeOrigin, vec2 eyeSize, bool wraps) {
    vec2 pixel = uv * eyeSize;
    if (wraps) {
        pixel.x = fract(uv.x) * eyeSize.x;
        // Wrap within the selected eye. A repeated sampler for the whole
        // texture would blend across the other eye in a side-by-side frame.
        if (pixel.x < 0.5 || pixel.x > eyeSize.x - 0.5) {
            float y = eyeOrigin.y + clamp(pixel.y, 0.5, eyeSize.y - 0.5);
            float left = eyeOrigin.x + 0.5;
            float right = eyeOrigin.x + eyeSize.x - 0.5;
            float rightWeight = pixel.x < 0.5 ? 0.5 - pixel.x : eyeSize.x + 0.5 - pixel.x;
            vec3 a = HOOKED_tex(vec2(left, y) / HOOKED_size).rgb;
            vec3 b = HOOKED_tex(vec2(right, y) / HOOKED_size).rgb;
            return vec4(mix(a, b, rightWeight), 1.0);
        }
    }
    // Clamp to texel centers so the linear filter stays within the active eye.
    pixel = eyeOrigin + clamp(pixel, vec2(0.5), eyeSize - vec2(0.5));
    return vec4(HOOKED_tex(pixel / HOOKED_size).rgb, 1.0);
}

vec4 hook() {
    vec2 sourceSize = HOOKED_size;
    // libplacebo binds HOOKED_pos over the whole texture in top-down order.
    vec2 screen = HOOKED_pos * 2.0 - 1.0;
    float aspect = viewarc_viewport_aspect > 0.0 ? viewarc_viewport_aspect : abs(target_size.x / target_size.y);
    bool flat = viewarc_projection < 0.5;
    vec3 ray;
    if (!flat) {
        float tangent = tan(viewarc_fov * 0.5);
        vec3 localRay = normalize(vec3(screen.x * tangent * aspect, -screen.y * tangent, 1.0));
        vec4 rotation = vec4(viewarc_qx, viewarc_qy, viewarc_qz, viewarc_qw);
        ray = viewarc_rotate(rotation, localRay);
        if (viewarc_projection < 1.5 && ray.z < 0.0) return vec4(0.0, 0.0, 0.0, 1.0);
        if (viewarc_plane_mode > 0.5) return HOOKED_tex(HOOKED_pos);
    }

    vec2 eyeSize = sourceSize;
    vec2 eyeOrigin = vec2(0.0);
    if (viewarc_stereo > 1.5) {
        eyeSize.y = max(1.0, floor(sourceSize.y * 0.5));
        if (viewarc_eye > 0.5) eyeOrigin.y = ceil(sourceSize.y * 0.5);
    } else if (viewarc_stereo > 0.5) {
        eyeSize.x = max(1.0, floor(sourceSize.x * 0.5));
        if (viewarc_eye > 0.5) eyeOrigin.x = ceil(sourceSize.x * 0.5);
    }

    if (flat) {
        float videoAspect = viewarc_flat_aspect(sourceSize.x / sourceSize.y);
        vec2 fitted = screen * max(vec2(1.0), vec2(aspect / videoAspect, videoAspect / aspect));
        if (any(greaterThan(abs(fitted), vec2(1.0)))) return vec4(0.0, 0.0, 0.0, 1.0);
        return viewarc_sample(fitted * 0.5 + 0.5, eyeOrigin, eyeSize, false);
    }

    bool fullSphere = viewarc_projection > 1.5;

    // Handle the hemisphere boundary and the poles without atan's zero denominator.
    float longitude = ray.z == 0.0 ? sign(ray.x) * (viewarc_pi * 0.5) : atan(ray.x, ray.z);
    float latitude = asin(clamp(ray.y, -1.0, 1.0));
    vec2 uv = vec2(0.5 + longitude / (fullSphere ? 2.0 * viewarc_pi : viewarc_pi),
                   0.5 - latitude / viewarc_pi);
    return viewarc_sample(uv, eyeOrigin, eyeSize, fullSphere);
}
