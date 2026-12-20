// Flores | Linear BT.2020 -> linear BT.709 | D65 | mpv OUTPUT
// Standalone gamut mapping. Input and output share RGB white = 1.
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
//
// Requires compute shaders and a floating-point intermediate texture.
// Pass 1 builds ZCAM response, J' and M' curves plus a 65^3 correction
// grid at the current white. Pass 2 reads the target from the curves,
// interpolates the first four updates and refines twice per pixel.
// Near black and white the first updates revert smoothly to per-pixel
// evaluation. The grid stores approximate residuals from the first fit.

//!PARAM reference_white
//!DESC Luminance of linear white in cd/m2 (shared with Astra)
//!TYPE float
//!MINIMUM 1.0
//!MAXIMUM 1000.0
203.0

//!HOOK OUTPUT
//!SAVE FLORES_LUT
//!WIDTH 520
//!HEIGHT 601
//!COMPONENTS 4
//!COMPUTE 16 8
//!DESC gamut mapping (flores, workspace LUT)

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

float lightness(float response, View view) {
    return pow(max(response - IZ_OFFSET, 1e-13) / view.izw, ALPHA_J);
}

vec2 opponent(vec3 r) {
    return vec2(dot(AZ, r), dot(BZ, r));
}

float eccentricity(vec2 axis) {
    return 1.015 + dot(ECC, axis);
}

const float RADIUS_POWER = 0.74;
const float ECC_POWER = 0.068;

Appearance appearance(vec3 rgb, View view) {
    vec3 slope;
    vec3 r = cone_response(max(rgb * TARGET_TO_MODEL, vec3(1e-11)), slope);
    float iz = max(r.g - IZ_OFFSET, 1e-13);
    float j = lightness(r.g, view);
    vec3 dj = (ALPHA_J * j * slope.g / iz) * TARGET_TO_MODEL[1];

    vec2 ab = opponent(r);
    float radius = max(length(ab), 1e-9);
    vec2 v = ab / radius;
    vec2 t = vec2(-v.y, v.x);
    float e = eccentricity(v);
    float m = view.scale * pow(radius, RADIUS_POWER) * pow(e, ECC_POWER);

    // Differentiate both the opponent radius and the hue-dependent eccentricity.
    vec3 da = TARGET_TO_MODEL * (AZ * slope);
    vec3 db = TARGET_TO_MODEL * (BZ * slope);
    vec3 dr = v.x * da + v.y * db;
    vec3 normal = t.x * da + t.y * db;
    vec3 dh = normal / radius;
    vec3 dm = m * (RADIUS_POWER * dr / radius + (ECC_POWER * dot(ECC, t) / e) * dh);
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
float project_lightness(float j) {
    return 170.0 * j / (1.0 + 0.7 * j);
}

float project_colourfulness(float m) {
    return log(1.0 + 0.0228 * m) / 0.0228;
}

vec3 project(Appearance p, out mat3 grad) {
    float den = 1.0 + 0.7 * p.j;
    float light = project_lightness(p.j);
    float radius = project_colourfulness(p.m);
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

vec3 initial_fit(vec3 raw, float d, float room, out vec3 low, out float high) {
    low = d * (LOW_BASE + LOW_GROWTH * d) * vec3(1.0, GREEN_SCALE, 1.0);
    high = HIGH_WIDTH * room * max(3.0 - room * room, 0.0);
    return fit(raw, low, high);
}

vec3 solve(vec3 target, View view, vec3 raw, vec3 low, float high, vec3 y, int steps) {
    mat3 grad;
    vec2 tangent = vec2(-target.z, target.y) / max(length(target.yz), 1e-9);

    // Damped diagonal Gauss-Newton. In addition to squared distance,
    // weight the lightness and hue-tangential residuals. Anchor the RGB
    // proposal to the source to retain separation beyond the first knee.
    for (int i = 0; i < steps; ++i) {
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
    return y;
}

const int GRID = 65;
const int TILES = 8;
const int CURVE_WIDTH = 512;
const int CURVE_ROWS = 8;
// Blue slices tile the top of one RGBA atlas. Below them, two 1D curves
// share the same shaper parameters in the generation and sampling passes.
const int GRID_HEIGHT = GRID * ((GRID + TILES - 1) / TILES);
const int CURVE_LAST = CURVE_WIDTH * CURVE_ROWS - 1;
const int PIXEL_STEPS = 2;
const float GRID_WHITE = 0.75 * float(GRID - 1);
const float CONE_LIMIT = 3.0;
const float CHROMA_LIMIT = 2.25;
const float UCS_SCALE = 256.0;
const float SPLIT = 1024.0;

// Tabulate ZCAM -> UCS in separable coordinates. The fourth-root shaper
// concentrates samples in shadows. J' depends only on the middle response.
// The radial curve takes sqrt(radius) * eccentricity^(0.068 / 1.48).
vec4 workspace_entry(ivec2 pos, View view) {
    int i = pos.x + (pos.y % CURVE_ROWS) * CURVE_WIDTH;
    float q = float(i) / float(CURVE_LAST);
    vec2 value;
    if (pos.y < CURVE_ROWS) {
        float x = max(CONE_LIMIT * q * q * q * q, 1e-11);
        vec3 unused;
        float r = cone_response(vec3(x), unused).x;
        float light = project_lightness(lightness(r, view));
        value = vec2(r, light / UCS_SCALE);
    } else {
        float m = view.scale * pow(CHROMA_LIMIT * q, 2.0 * RADIUS_POWER);
        value = vec2(project_colourfulness(m) / UCS_SCALE, 0.0);
    }
    // Split before half-float storage. Opponent differences are sensitive
    // to rounding of two almost equal cone responses near neutral.
    return vec4(floor(value * SPLIT), fract(value * SPLIT));
}

vec3 correction(ivec3 node, View view) {
    // The grid is in prepared source RGB. Its quadratic extension reaches
    // 22/9, beyond the 1 + sqrt(2) limit after superwhite compression.
    vec3 q = vec3(node) / GRID_WHITE;
    vec3 above = max(q - 1.0, 0.0);
    vec3 source = q * q + 6.0 * above * above;
    vec3 raw = convert_rgb(source);
    float room = length(max(1.0 - source, 0.0));
    vec3 low;
    float high;
    vec3 first = initial_fit(raw, length(source), room, low, high);
    if (all(equal(first, raw)))
        return vec3(0.0);

    mat3 grad;
    vec3 target = evaluate(raw, view, grad);
    vec3 y = solve(target, view, raw, low, high, first, ITERATIONS - PIXEL_STEPS);
    return y - first;
}

void hook() {
    ivec2 pos = ivec2(gl_GlobalInvocationID.xy);
    if (pos.y >= GRID_HEIGHT) {
        ivec2 p = pos - ivec2(0, GRID_HEIGHT);
        if (p.x < CURVE_WIDTH && p.y < 2 * CURVE_ROWS)
            imageStore(out_image, pos, workspace_entry(p, make_view()));
        return;
    }
    ivec3 node = ivec3(pos % GRID, (pos.y / GRID) * TILES + pos.x / GRID);
    if (pos.x < GRID * TILES && node.z < GRID)
        imageStore(out_image, pos, vec4(correction(node, make_view()), 1.0));
}

//!HOOK OUTPUT
//!BIND HOOKED
//!BIND FLORES_LUT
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

float lightness(float response, View view) {
    return pow(max(response - IZ_OFFSET, 1e-13) / view.izw, ALPHA_J);
}

vec2 opponent(vec3 r) {
    return vec2(dot(AZ, r), dot(BZ, r));
}

float eccentricity(vec2 axis) {
    return 1.015 + dot(ECC, axis);
}

const float RADIUS_POWER = 0.74;
const float ECC_POWER = 0.068;

Appearance appearance(vec3 rgb, View view) {
    vec3 slope;
    vec3 r = cone_response(max(rgb * TARGET_TO_MODEL, vec3(1e-11)), slope);
    float iz = max(r.g - IZ_OFFSET, 1e-13);
    float j = lightness(r.g, view);
    vec3 dj = (ALPHA_J * j * slope.g / iz) * TARGET_TO_MODEL[1];

    vec2 ab = opponent(r);
    float radius = max(length(ab), 1e-9);
    vec2 v = ab / radius;
    vec2 t = vec2(-v.y, v.x);
    float e = eccentricity(v);
    float m = view.scale * pow(radius, RADIUS_POWER) * pow(e, ECC_POWER);

    // Differentiate both the opponent radius and the hue-dependent eccentricity.
    vec3 da = TARGET_TO_MODEL * (AZ * slope);
    vec3 db = TARGET_TO_MODEL * (BZ * slope);
    vec3 dr = v.x * da + v.y * db;
    vec3 normal = t.x * da + t.y * db;
    vec3 dh = normal / radius;
    vec3 dm = m * (RADIUS_POWER * dr / radius + (ECC_POWER * dot(ECC, t) / e) * dh);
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
float project_lightness(float j) {
    return 170.0 * j / (1.0 + 0.7 * j);
}

float project_colourfulness(float m) {
    return log(1.0 + 0.0228 * m) / 0.0228;
}

vec3 project(Appearance p, out mat3 grad) {
    float den = 1.0 + 0.7 * p.j;
    float light = project_lightness(p.j);
    float radius = project_colourfulness(p.m);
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

vec3 initial_fit(vec3 raw, float d, float room, out vec3 low, out float high) {
    low = d * (LOW_BASE + LOW_GROWTH * d) * vec3(1.0, GREEN_SCALE, 1.0);
    high = HIGH_WIDTH * room * max(3.0 - room * room, 0.0);
    return fit(raw, low, high);
}

vec3 solve(vec3 target, View view, vec3 raw, vec3 low, float high, vec3 y, int steps) {
    mat3 grad;
    vec2 tangent = vec2(-target.z, target.y) / max(length(target.yz), 1e-9);

    // Damped diagonal Gauss-Newton. In addition to squared distance,
    // weight the lightness and hue-tangential residuals. Anchor the RGB
    // proposal to the source to retain separation beyond the first knee.
    for (int i = 0; i < steps; ++i) {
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
    return y;
}

const int GRID = 65;
const int TILES = 8;
const int CURVE_WIDTH = 512;
const int CURVE_ROWS = 8;
// Blue slices tile the top of one RGBA atlas. Below them, two 1D curves
// share the same shaper parameters in the generation and sampling passes.
const int GRID_HEIGHT = GRID * ((GRID + TILES - 1) / TILES);
const int CURVE_LAST = CURVE_WIDTH * CURVE_ROWS - 1;
const int PIXEL_STEPS = 2;
const float GRID_WHITE = 0.75 * float(GRID - 1);
const float CONE_LIMIT = 3.0;
const float CHROMA_LIMIT = 2.25;
const float UCS_SCALE = 256.0;
const float SPLIT = 1024.0;

vec2 curve_entry(int i, int row) {
    ivec2 pos = ivec2(i % CURVE_WIDTH, row + i / CURVE_WIDTH);
    vec4 pair = texelFetch(FLORES_LUT_raw, pos, 0);
    return (pair.xy + pair.zw) / SPLIT;
}

// Reconstruct the split values in float before interpolation.
vec2 curve(float q, int row) {
    float p = clamp(q, 0.0, 1.0) * float(CURVE_LAST);
    int i = min(int(p), CURVE_LAST - 1);
    return mix(curve_entry(i, row), curve_entry(i + 1, row), p - float(i));
}

// Interpolate responses, never hue angles. Combining the radial and
// eccentricity powers makes M' a single 1D lookup at every reference white.
vec3 workspace_target(vec3 rgb) {
    vec3 lms = max(rgb * TARGET_TO_MODEL, vec3(1e-11));
    vec3 q = sqrt(sqrt(lms / CONE_LIMIT));
    vec2 l = curve(q.x, GRID_HEIGHT);
    vec2 m = curve(q.y, GRID_HEIGHT);
    vec2 s = curve(q.z, GRID_HEIGHT);
    vec2 ab = opponent(vec3(l.x, m.x, s.x));
    float radius = max(length(ab), 1e-9);
    vec2 axis = ab / radius;
    float v = sqrt(radius) * pow(eccentricity(axis), ECC_POWER / (2.0 * RADIUS_POWER));
    float chroma = curve(v / CHROMA_LIMIT, GRID_HEIGHT + CURVE_ROWS).x;
    return UCS_SCALE * vec3(m.y, chroma * axis);
}

// Bilinear filtering remains within one blue slice. Blend adjacent slices
// explicitly, including at tile row boundaries.
vec3 slice_at(vec2 rg, int b) {
    vec2 origin = float(GRID) * vec2(b % TILES, b / TILES);
    vec2 uv = (origin + rg + 0.5) * FLORES_LUT_pt;
    return textureLod(FLORES_LUT_raw, uv, 0.0).rgb;
}

vec3 sample_correction(vec3 source) {
    // Invert the continuous-slope grid shaper on either side of white.
    vec3 below = sqrt(min(source, 1.0));
    vec3 above = (sqrt(1.0 + 7.0 * max(source - 1.0, 0.0)) - 1.0) / 7.0;
    vec3 p = min((below + above) * GRID_WHITE, float(GRID - 1));
    int b = min(int(p.z), GRID - 2);
    return mix(slice_at(p.xy, b), slice_at(p.xy, b + 1), p.z - float(b));
}

vec3 iterate(vec3 source, vec3 raw, float room, vec3 low, float high, vec3 first) {
    View view = make_view();
    vec3 target = workspace_target(raw);
    vec3 delta = sample_correction(source);
    // Fade the interpolated displacement to zero at the protected interval.
    delta *= min(1.0, 4.0 * length(raw - first) / max(length(delta), 1e-9));
    vec3 y = clamp(first + delta, 0.0, 1.0);

    // Near black and near white a cell can span several hue directions.
    // Smoothly restore the first updates there. Always finish with analytic
    // gradients at the pixel, so the RGB boundary follows the actual input.
    float coverage = min(room / 0.30, length(source) / 0.08);
    if (coverage < 1.0) {
        vec3 exact = solve(target, view, raw, low, high, first, ITERATIONS - PIXEL_STEPS);
        y = mix(exact, y, smoothstep(0.72, 1.0, coverage));
    }
    return solve(target, view, raw, low, high, y, PIXEL_STEPS);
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

vec3 map_gamut(vec3 source, vec3 raw, float room) {
    vec3 low;
    float high;
    vec3 first = initial_fit(raw, length(source), room, low, high);
    if (all(equal(first, raw)))
        return raw;

    vec3 y = iterate(source, raw, room, low, high, first);
    // Smoothly suppress ill-conditioned hue corrections at the white tip.
    return mix(first, y, room * room / (room * room + WHITE_FADE * WHITE_FADE));
}

// The mapping policy owns superwhite handling and knees in source RGB.
// Keep the unbounded target alongside the prepared source for the mapper.
vec4 hook() {
    vec4 pixel = HOOKED_tex(HOOKED_pos);
    float room;
    vec3 source = prepare_source(max(pixel.rgb, 0.0), room);
    vec3 raw = convert_rgb(source);
    pixel.rgb = clamp(map_gamut(source, raw, room), 0.0, 1.0);
    return pixel;
}
