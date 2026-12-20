// Flores | Linear BT.2020 -> linear BT.709 | D65 | mpv OUTPUT
// Standalone single-pass gamut mapping. Input and output share RGB white = 1.
// Use after linearization and tone mapping, before the display transfer function.
// Negative inputs clamp to zero. Superwhite channels roll off toward white.
// Output RGB is bounded to [0, 1]. Alpha passes through unchanged.
//
// ZCAM with average surround and a 20% background. Set reference_white
// to the luminance of RGB white in cd/m^2 (default 203), matching the tone mapper.
// Safdar et al. (2021), doi:10.1364/OE.413659.
// The working coordinates apply CAM16-UCS scaling to this model's J, M and h.
// Li et al. (2017), Appendix B, Eq. A3, doi:10.1002/col.22131.
//
// Soft RGB knees protect the gamut interior. Damped Gauss-Newton updates
// reduce perceptual error with extra weight on lightness and hue.
// Highly saturated colours, especially reds, may lose some chroma.

//!PARAM reference_white
//!DESC Luminance of linear white in cd/m2 (shared with Astra)
//!TYPE float
//!MINIMUM 1.0
//!MAXIMUM 1000.0
203.0

//!HOOK OUTPUT
//!BIND HOOKED
//!DESC gamut mapping (flores)

// Row vectors. The columns give channel gradients.
const mat3 SOURCE_TO_TARGET = mat3(
     1.660491002108, -0.587641138789, -0.072849863320,
    -0.124550474522,  1.132899897126, -0.008349422604,
    -0.018150763355, -0.100578898008,  1.118729661363
);
const mat3 TARGET_TO_MODEL = mat3(
     0.358515604390,  0.509182112314,  0.104099482996,
     0.220448033923,  0.592272879605,  0.159543683074,
     0.079388342280,  0.230332142661,  0.663198985825
);

// Linear source RGB -> linear target RGB. Preserve neutrals exactly.
// Leave excursions intact for the mapper.
vec3 convert_rgb(vec3 source) {
    return source.g + (source - source.ggg) * SOURCE_TO_TARGET;
}

// Interface between the appearance model and the working space.
// All derivatives are with respect to linear target RGB.
struct Appearance {
    float j;       // lightness / 100
    float m;       // colourfulness
    vec2 axis;     // (cos h, sin h)
    vec3 dj;
    vec3 dm;
    vec3 dh;       // radians
    vec3 hueNormal; // unnormalized local hue-plane normal, finite near neutral
};

// Safdar et al., ZCAM (2021). TARGET_TO_MODEL is the absolute cone basis.
const vec3 AZ = vec3(3.524, -4.066708, 0.542708);
const vec3 BZ = vec3(0.199076, 1.096799, -1.295875);
const vec2 ECC = vec2(0.01678927854, -0.99985905013); // cos(h + 89.038°)
const float N = 2610.0 / 16384.0;
const float P = 1.7 * 2523.0 / 32.0;
const float C1 = 3424.0 / 4096.0;
const float C2 = 2413.0 / 128.0;
const float C3 = 2392.0 / 128.0;
const float IZ_OFFSET = 3.703522621019e-11;
// Average surround Fs = 0.69, background 20%, adapting field 0.2 * white.
const float ALPHA_J = 1.215926360123;

struct View {
    float izw;
    float scale;
};

// The PQ-like ratio is nearly one. Raising a rounded ratio to P amplifies
// its error and produces false hue changes. Evaluate its log via atanh:
// ratio = 1 - z, log(1 - z) = -2 atanh(z / (2 - z)). Here z <= 1-C1.
vec3 cone_response(vec3 lms, out vec3 slope) {
    vec3 u = pow(lms * (reference_white * 1e-4), vec3(N));
    vec3 den = 1.0 + C3 * u;
    vec3 z = (1.0 - C1) * (1.0 - u) / den;
    vec3 t = z / (2.0 - z);
    vec3 q = t * t;
    vec3 log_ratio = -2.0 * t * (1.0 + q * (1.0/3.0 + q * (1.0/5.0 + q / 7.0)));
    vec3 r = exp(P * log_ratio);
    slope = (P * N * (C2 - C1 * C3)) * r * u / (lms * den * (C1 + C2 * u));
    return r;
}

View make_view() {
    vec3 unused;
    float izw = cone_response(vec3(1.0) * TARGET_TO_MODEL, unused).g - IZ_OFFSET;
    float la = 0.2 * reference_white;
    float fl = 0.171 * pow(la, 1.0 / 3.0) * (1.0 - exp((-48.0 / 9.0) * la));
    float scale = 100.0 * pow(fl, 0.2) / (pow(0.2, 0.05) * pow(izw, 0.78));
    return View(izw, scale);
}

Appearance appearance(vec3 rgb, View view) {
    vec3 slope;
    vec3 r = cone_response(max(rgb * TARGET_TO_MODEL, vec3(1e-11)), slope);
    float iz = max(r.g - IZ_OFFSET, 1e-13);
    float j = pow(iz / view.izw, ALPHA_J);
    vec3 dj = (ALPHA_J * j * slope.g / iz) * TARGET_TO_MODEL[1];

    vec2 ab = vec2(dot(AZ, r), dot(BZ, r));
    float radius = max(length(ab), 1e-9);
    vec2 v = ab / radius;
    vec2 t = vec2(-v.y, v.x);
    float e = 1.015 + dot(ECC, v);
    float m = view.scale * pow(radius, 0.74) * pow(e, 0.068);

    // Differentiate both the opponent radius and the hue-dependent eccentricity.
    vec3 da = TARGET_TO_MODEL * (AZ * slope);
    vec3 db = TARGET_TO_MODEL * (BZ * slope);
    vec3 dr = v.x * da + v.y * db;
    vec3 normal = t.x * da + t.y * db;
    vec3 dh = normal / radius;
    vec3 dm = m * (0.74 * dr / radius + (0.068 * dot(ECC, t) / e) * dh);
    return Appearance(j, m, v, dj, dm, dh, normal);
}

// Return (lightness, a, b). Each matrix column is one coordinate gradient.
// Use a unit hue vector and its tangent to avoid a seam at the angle wrap.
vec3 cartesian(Appearance p, float light, float radius, vec3 dl, vec3 dr, out mat3 grad) {
    vec2 v = p.axis;
    grad = mat3(dl, v.x * dr - v.y * radius * p.dh, v.y * dr + v.x * radius * p.dh);
    return vec3(light, radius * v);
}

// Li et al., CAM16-UCS A3 applied to the supplied J, M, h correlates.
vec3 project(Appearance p, out mat3 grad) {
    float den = 1.0 + 0.7 * p.j;
    float light = 170.0 * p.j / den;
    float radius = log(1.0 + 0.0228 * p.m) / 0.0228;
    return cartesian(p, light, radius, (170.0 / (den * den)) * p.dj,
                     p.dm / (1.0 + 0.0228 * p.m), grad);
}

// Contract consumed by both mapping algorithms. Only this adapter joins
// model correlates with the chosen coordinate projection.
vec3 evaluate(vec3 rgb, View view, out mat3 grad) {
    return project(appearance(rgb, view), grad);
}

// Monotone radial projections preserve the lightness and hue planes.
// Use their original normals to retain the falloff near neutral.
void local_axes(vec3 rgb, View view, out vec3 light, out vec3 hue) {
    Appearance p = appearance(rgb, view);
    light = normalize(p.dj);
    hue = p.hueNormal;
}

// Signed distance beyond a knee of width w. The slope at the join is one.
vec3 shoulder(vec3 t, vec3 w) {
    return t * w * inversesqrt(max(w * w + t * t, vec3(1e-20)));
}

const float LOW_BASE = 0.015;
const float LOW_GROWTH = 0.012;
const float GREEN_SCALE = 0.50;
const float HIGH_WIDTH = 0.032;
const float WHITE_RADIUS = 0.12;
const float WHITE_ROLLOFF = 7.0;
const float WHITE_FADE = 0.04;
const float J_WEIGHT = 1.15;
const float HUE_WEIGHT = 1.60;
const float REGULARIZATION = 0.08;
const float RELAXATION = 0.65;
const int ITERATIONS = 6;

vec3 fit(vec3 rgb, vec3 low, float high) {
    vec3 core = clamp(rgb, low, vec3(1.0 - high));
    vec3 t = rgb - core;
    vec3 w = mix(low, vec3(high), greaterThan(t, vec3(0.0)));
    return core + shoulder(t, w);
}

vec3 prepare_source(vec3 source, out float room) {
    room = length(max(1.0 - source, 0.0));
    if (room == 0.0)
        return vec3(1.0);
    vec3 excess = shoulder(max(source - 1.0, 0.0), vec3(room));
    source = min(source, 1.0) + excess;

    // Roll superwhites toward white along a single ray. Only the part of
    // the radius above white drives this contraction. Scale the remaining
    // headroom with it so the knee follows the contracted source.
    float e2 = dot(excess, excess);
    if (e2 > 0.0) {
        float r2 = room * room;
        float radius2 = WHITE_RADIUS * WHITE_RADIUS;
        float fraction = e2 / (r2 + e2);
        float scale = inversesqrt(1.0 + WHITE_ROLLOFF * fraction * radius2 / (r2 + radius2));
        source += (1.0 - source) * (1.0 - scale);
        room *= scale;
    }
    return source;
}

vec3 map_gamut(vec3 raw, float d, float room) {
    vec3 low = d * (LOW_BASE + LOW_GROWTH * d) * vec3(1.0, GREEN_SCALE, 1.0);
    float high = HIGH_WIDTH * room * max(3.0 - room * room, 0.0);
    vec3 first = fit(raw, low, high);
    if (all(equal(first, raw)))
        return raw;

    View view = make_view();
    mat3 grad;
    vec3 target = evaluate(raw, view, grad);
    vec2 tangent = vec2(-target.z, target.y) / max(length(target.yz), 1e-9);

    // Damped diagonal Gauss-Newton. In addition to squared distance,
    // weight the lightness and hue-tangential residuals. Anchor the RGB
    // proposal to the source to retain separation beyond the first knee.
    vec3 y = first;
    for (int i = 0; i < ITERATIONS; ++i) {
        vec3 error = target - evaluate(y, view, grad);
        vec3 hue = tangent.x * grad[1] + tangent.y * grad[2];
        vec3 force = J_WEIGHT * error.x * grad[0] + error.y * grad[1] + error.z * grad[2]
                   + (HUE_WEIGHT - 1.0) * dot(tangent, error.yz) * hue;
        vec3 diag = J_WEIGHT * grad[0] * grad[0] + grad[1] * grad[1] + grad[2] * grad[2]
                  + (HUE_WEIGHT - 1.0) * hue * hue;
        float anchor = REGULARIZATION * dot(diag, vec3(1.0 / 3.0));
        vec3 proposal = y + (force + anchor * (raw - y)) / (diag + anchor);
        y = mix(y, fit(proposal, low, high), RELAXATION);
    }
    // Smoothly suppress ill-conditioned hue corrections at the white tip.
    return mix(first, y, room * room / (room * room + WHITE_FADE * WHITE_FADE));
}

// The mapping policy owns superwhite handling and knees in source RGB.
// The solver receives unconstrained target RGB and two scalar distances.
vec4 hook() {
    vec4 pixel = HOOKED_tex(HOOKED_pos);
    float room;
    vec3 source = prepare_source(max(pixel.rgb, 0.0), room);
    vec3 raw = convert_rgb(source);
    pixel.rgb = clamp(map_gamut(raw, length(source), room), 0.0, 1.0);
    return pixel;
}
