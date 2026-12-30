// flores, a gamut mapping operator designed to preserve the creator's intent

//!PARAM reference_white
//!DESC Luminance of reference white in cd/m2
//!TYPE float
//!MINIMUM 1.0
//!MAXIMUM 1000.0
203.0

//!PARAM contrast_ratio
//!DESC Display contrast ratio (white / black, 0 for ideal black)
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 100000000.0
1000.0

//!PARAM flores_source
//!DESC Linear source RGB profile (0 = bt2020, 1 = bt709, 2 = p3-d65, 3 = p3-dci)
//!TYPE DEFINE
//!MINIMUM 0
//!MAXIMUM 3
0

//!PARAM flores_target
//!DESC Linear target RGB profile (0 = bt2020, 1 = bt709, 2 = p3-d65, 3 = p3-dci)
//!TYPE DEFINE
//!MINIMUM 0
//!MAXIMUM 3
1

//!PARAM flores_adaptation
//!DESC CAT16 degree (-1 auto, 0 none, 1 full)
//!TYPE float
//!MINIMUM -1.0
//!MAXIMUM 1.0
-1.0

//!PARAM flores_source_white
//!DESC Source white luminance in cd/m2 (0 inherits reference_white)
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 10000.0
0.0

//!PARAM flores_source_adaptation
//!DESC Source CAT16 D (-1 inherits flores_adaptation)
//!TYPE float
//!MINIMUM -1.0
//!MAXIMUM 1.0
-1.0

//!PARAM flores_source_surround
//!DESC Source automatic CAT16 surround F (0.8 dark, 0.9 dim, 1 average)
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 1.0
1.0

//!PARAM flores_target_white
//!DESC Target white luminance in cd/m2 (0 inherits reference_white)
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 10000.0
0.0

//!PARAM flores_target_adaptation
//!DESC Target CAT16 D (-1 inherits flores_adaptation)
//!TYPE float
//!MINIMUM -1.0
//!MAXIMUM 1.0
-1.0

//!PARAM flores_target_surround
//!DESC Target automatic CAT16 surround F (0.8 dark, 0.9 dim, 1 average)
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 1.0
1.0

//!BUFFER FLORES_TRANSFORM
//!VAR mat3 flores_rgb_axes
//!VAR mat3 flores_source_xyz
//!VAR mat3 flores_target_xyz
//!VAR vec3 flores_white_xyz
//!VAR vec3 flores_extent
//!VAR float flores_input_scale
//!STORAGE

//!HOOK OUTPUT
//!BIND FLORES_TRANSFORM
//!SAVE FLORES_SETUP
//!WIDTH 1
//!HEIGHT 1
//!COMPUTE 1 1
//!DESC gamut mapping (flores, matrix generation)

const vec3 D65 = vec3(0.950455927052, 1.000000000000, 1.089057750760); // xy (0.3127, 0.329)
const vec3 DCI = vec3(0.894586894587, 1.000000000000, 0.954415954416); // xy (0.314, 0.351)
struct RGBProfile { vec2 r; vec2 g; vec2 b; vec3 white; };
// Each profile specifies primaries and a white point. P3-DCI uses cinema
// white with the same primaries as P3-D65.
const RGBProfile PROFILES[4] = RGBProfile[4](
    // 0 = BT.2020
    RGBProfile(vec2(0.708, 0.292), vec2(0.17, 0.797), vec2(0.131, 0.046), D65),
    // 1 = BT.709
    RGBProfile(vec2(0.64, 0.33), vec2(0.3, 0.6), vec2(0.15, 0.06), D65),
    // 2 = P3-D65
    RGBProfile(vec2(0.68, 0.32), vec2(0.265, 0.69), vec2(0.15, 0.06), D65),
    // 3 = P3-DCI
    RGBProfile(vec2(0.68, 0.32), vec2(0.265, 0.69), vec2(0.15, 0.06), DCI)
);

const mat3 M16 = mat3(
     0.401288000000, -0.250268000000, -0.002079000000,
     0.650173000000,  1.204414000000,  0.048952000000,
    -0.051461000000,  0.045854000000,  0.953127000000
);

// Automatic CAT16 adaptation uses the endpoint's surround and an adapting
// luminance of 20% of its white level.
// Li et al. (2017), Appendix A, Step 0. doi:10.1002/col.22131
float adaptation_degree(float luminance, float surround, float setting) {
    float la = 0.2 * luminance;
    return setting < 0.0
        ? surround * (1.0 - exp(-(la + 42.0) / 92.0) / 3.6)
        : setting;
}

// Two-step CAT16 uses equal-energy white E as the intermediate white.
// For a unit-Y white W and rho = Yw / reference_white, the cone gain is
//   (1 - D) * rho + D / (M16 * W).
// Separating the luminance scale from the chromatic gain lets the LUT
// and the soft knees use the target's headroom.
// Smet & Ma (2020), Eq. 10. doi:10.1002/col.22457
struct Adaptation {
    float scale;
    float weight;
};

// Each endpoint white specifies the luminance of RGB (1, 1, 1) in cd/m^2.
// Set it to 0 to use reference_white. Match reference_white to the tone
// mapper's white level.
Adaptation adaptation(float white, float surround, float setting) {
    float y = white > 0.0 ? white : reference_white;
    // A negative endpoint setting inherits flores_adaptation.
    // If the inherited value is negative, compute D automatically.
    float d = adaptation_degree(y, surround, setting < 0.0 ? flores_adaptation : setting);
    if (y == reference_white || d == 1.0)
        return Adaptation(1.0, d);
    float scale = (1.0 - d) * (y / reference_white) + d;
    return Adaptation(scale, d / scale);
}

vec3 gains_to_e(vec3 white, float weight) {
    return (1.0 - weight) + weight / (M16 * white);
}

// Compute the gain ratio as a small correction to the identity matrix
// to preserve precision when the adapted whites nearly match.
mat3 cat16(vec3 src, vec3 dst, float a, float b) {
    if (a == b && (a == 0.0 || all(equal(src, dst))))
        return mat3(1.0);
    vec3 inv_dst = 1.0 / (M16 * dst);
    vec3 delta = a * (1.0 / (M16 * src) - inv_dst) + (a - b) * (inv_dst - 1.0);
    vec3 k = delta / gains_to_e(dst, b);
    return mat3(1.0) + inverse(M16) * mat3(k * M16[0], k * M16[1], k * M16[2]);
}

// Compute the difference directly to preserve small shifts in neutral RGB.
vec3 adapted_white_delta(vec3 src, vec3 dst, float a, float b, vec3 work_gain) {
    vec3 offset = (1.0 - a) * (M16 * (src - dst)) + (a - b) * (1.0 - M16 * dst);
    return inverse(M16) * (offset / work_gain);
}

vec3 primary_xyz(vec2 xy) {
    return vec3(xy, 1.0 - (xy.x + xy.y));
}

// Scale the three primary columns so RGB (1, 1, 1) maps to the profile
// white with Y = 1.
mat3 rgb_to_xyz(RGBProfile p) {
    mat3 axes = mat3(primary_xyz(p.r), primary_xyz(p.g), primary_xyz(p.b));
    vec3 scale = inverse(axes) * p.white;
    return mat3(axes[0] * scale.x, axes[1] * scale.y, axes[2] * scale.z);
}

// Both profiles use the same D65 viewing white for ZCAM. This common
// adaptation cancels in the direct RGB conversion.
mat3 workspace_matrix(RGBProfile p, float weight, float work_d) {
    return cat16(p.white, D65, weight, work_d) * rgb_to_xyz(p);
}

// The LUT and pixel passes read the resulting matrices from the shared
// FLORES_TRANSFORM storage buffer.
void prepare_transform() {
    RGBProfile input_profile = PROFILES[flores_source];
    RGBProfile output_profile = PROFILES[flores_target];
    Adaptation a = adaptation(flores_source_white, flores_source_surround, flores_source_adaptation);
    Adaptation b = adaptation(flores_target_white, flores_target_surround, flores_target_adaptation);
    // Keep reference_white fixed across conversions. It sets the luminance
    // of both E and the D65 viewing white.
    float work_d = adaptation_degree(reference_white, 1.0, flores_adaptation);
    mat3 src = workspace_matrix(input_profile, a.weight, work_d);
    mat3 dst = workspace_matrix(output_profile, b.weight, work_d);

    // Apply the source-to-target scale ratio before fitting. Both XYZ
    // matrices then use the target scale. Transpose them for the solver's
    // RGB row vectors.
    flores_input_scale = a.scale / b.scale;
    float luminance = reference_white * b.scale;
    flores_white_xyz = reference_white * D65;
    flores_source_xyz = luminance * transpose(src);
    flores_target_xyz = luminance * transpose(dst);

    mat3 from_xyz = inverse(dst);
    // Matching whites and adaptation weights cancel, so the native RGB
    // matrices give the direct conversion.
    mat3 m;
    if (a.weight == b.weight && all(equal(input_profile.white, output_profile.white)))
        m = inverse(rgb_to_xyz(output_profile)) * rgb_to_xyz(input_profile);
    else
        m = from_xyz * src;
    // With D = 0 at both ends, the linear transform preserves absolute XYZ.
    // With D = 1 at both ends, it maps source white to target white.
    vec3 delta = adapted_white_delta(input_profile.white, output_profile.white,
                                     a.weight, b.weight, gains_to_e(D65, work_d));
    vec3 gray = 1.0 + from_xyz * delta;
    // Use (R - G, B - G, G) so neutral inputs depend on the gray axis alone.
    flores_rgb_axes = mat3(m[0], m[2], gray);

    // Support of the transformed unit cube along each positive target
    // axis. A face reached from a wider interval needs a wider soft knee.
    flores_extent = max(m[0], 0.0) + max(m[1], 0.0) + max(m[2], 0.0);
}

void hook() { prepare_transform(); }

//!HOOK OUTPUT
//!BIND FLORES_TRANSFORM
//!SAVE FLORES_LUT
//!WIDTH 512
//!HEIGHT 512
//!COMPONENTS 4
//!COMPUTE 16 8
//!DESC gamut mapping (flores, lut generation)

// Even identical profiles can shift gray if their viewing conditions differ.
vec3 convert_rgb(vec3 source, mat3 axes) {
    if (flores_source == flores_target && all(equal(axes[2], vec3(1.0))))
        return source;
    vec2 d = source.rb - source.g;
    return source.g * axes[2] + (d.x * axes[0] + d.y * axes[1]);
}

// Zero selects ideal black. A physical white-to-black ratio must exceed one.
float display_black() {
    if (contrast_ratio <= 1.0)
        return 0.0;
    return 1.0 / contrast_ratio;
}

// Reserve at most half the usable range for either knee.
float knee_limit() {
    return 0.5 * (1.0 - display_black());
}

// The shoulder has unit slope at the join and bounds the displacement by w.
vec3 shoulder(vec3 t, vec3 w) {
    return t * w * inversesqrt(max(w * w + t * t, vec3(1e-20)));
}

// Partial adaptation can push gray outside the target gamut. Keep the soft
// fit for neutral colors and fade in the LUT correction as chroma grows
// relative to the white-point shift.
float correction_weight(vec3 source, vec3 gray) {
    vec3 shift = gray - 1.0;
    float bias2 = dot(shift, shift);
    if (bias2 == 0.0)
        return 1.0;
    vec3 delta = source - source.gbr;
    float chroma2 = dot(delta, delta) / 3.0;
    float level = dot(source, vec3(1.0 / 3.0));
    return chroma2 / max(chroma2 + level * level * bias2, 1e-20);
}

// Keep the fitted toe on shifted grays. Compute the gap at white
// first to avoid reversals in an FP16 gray ramp.
vec3 fit_gray(vec3 raw, vec3 first, float high) {
    vec3 t = (raw - 1.0) + high;
    vec3 gap = high - shoulder(t, vec3(high));
    return mix(first, 1.0 - gap, greaterThan(t, vec3(0.0)));
}

const mat3 XYZ_TO_XYZP = mat3(
     1.150000000000,  0.000000000000, -0.150000000000,
     0.340000000000,  0.660000000000,  0.000000000000,
     0.000000000000,  0.000000000000,  1.000000000000
);

const mat3 XYZP_TO_LMS = mat3(
     0.414789720000,  0.579999000000,  0.014648000000,
    -0.201510000000,  1.120649000000,  0.053100800000,
    -0.016600800000,  0.264800000000,  0.668479900000
);

// All gradients are with respect to absolute D65 XYZ, with Y in cd/m^2.
struct Appearance {
    float j;       // lightness / 100
    float m;       // colorfulness
    vec2 axis;     // (cos h, sin h)
    vec3 dj;
    vec3 dm;
    vec3 dh;       // gradient of hue in radians
    vec3 hueNormal; // radius * dh, finite near neutral
};

// The combined XYZ-to-LMS matrix implements ZCAM equations 4 and 5.
// Safdar et al. (2021), Section 4. doi:10.1364/OE.413659
const mat3 XYZ_TO_LMS = XYZ_TO_XYZP * XYZP_TO_LMS;
const vec3 AZ = vec3(3.524, -4.066708, 0.542708);
const vec3 BZ = vec3(0.199076, 1.096799, -1.295875);
const vec2 ECC = vec2(0.01678927854, -0.99985905013); // dot(ECC, axis) = cos(h + 89.038°)
const float N = 2610.0 / 16384.0;
const float P = 1.7 * 2523.0 / 32.0;
const float C1 = 3424.0 / 4096.0;
const float C2 = 2413.0 / 128.0;
const float C3 = 2392.0 / 128.0;
const float IZ_OFFSET = 3.703522621019e-11;
// ZCAM lightness assumes an average surround (Fs = 0.69) and a background
// at 20% of the viewing white.
const float ALPHA_J = 1.215926360123;

struct View {
    float lms_floor;
    float izw;
    float scale;
};

// Raising a ratio near 1 to the large power P amplifies rounding errors
// and can shift hue. Evaluate log(1 - z) with the seventh-order series
// for -2 atanh(z / (2 - z)) before exponentiation.
vec3 cone_response(vec3 lms, out vec3 slope) {
    vec3 u = pow(lms * 1e-4, vec3(N));
    vec3 den = 1.0 + C3 * u;
    vec3 z = (1.0 - C1) * (1.0 - u) / den;
    vec3 t = z / (2.0 - z);
    vec3 q = t * t;
    vec3 log_ratio = -2.0 * t * (1.0 + q * (1.0/3.0 + q * (1.0/5.0 + q / 7.0)));
    vec3 r = exp(P * log_ratio);
    slope = (P * N * (C2 - C1 * C3)) * r * u / (lms * den * (C1 + C2 * u));
    return r;
}

View model_view(vec3 white_xyz) {
    vec3 unused;
    float izw = cone_response(white_xyz * XYZ_TO_LMS, unused).g - IZ_OFFSET;
    // The adapting luminance is 20% of the common D65 viewing white.
    float la = 0.2 * white_xyz.y;
    float fl = 0.171 * pow(la, 1.0 / 3.0) * (1.0 - exp((-48.0 / 9.0) * la));
    float scale = 100.0 * pow(fl, 0.2) / (pow(0.2, 0.05) * pow(izw, 0.78));
    return View(1e-11 * white_xyz.y, izw, scale);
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

Appearance appearance(vec3 xyz, View view) {
    vec3 slope;
    vec3 r = cone_response(max(xyz * XYZ_TO_LMS, vec3(view.lms_floor)), slope);
    float iz = max(r.g - IZ_OFFSET, 1e-13);
    float j = lightness(r.g, view);
    vec3 dj = (ALPHA_J * j * slope.g / iz) * XYZ_TO_LMS[1];

    vec2 ab = opponent(r);
    float radius = max(length(ab), 1e-9);
    vec2 v = ab / radius;
    vec2 t = vec2(-v.y, v.x);
    float e = eccentricity(v);
    float m = view.scale * pow(radius, RADIUS_POWER) * pow(e, ECC_POWER);

    // Colorfulness depends on both the opponent radius and hue.
    vec3 da = XYZ_TO_LMS * (AZ * slope);
    vec3 db = XYZ_TO_LMS * (BZ * slope);
    vec3 dr = v.x * da + v.y * db;
    vec3 normal = t.x * da + t.y * db;
    vec3 dh = normal / radius;
    vec3 dm = m * (RADIUS_POWER * dr / radius + (ECC_POWER * dot(ECC, t) / e) * dh);
    return Appearance(j, m, v, dj, dm, dh, normal);
}

// The hue vector and its tangent avoid a discontinuity at the angle wrap.
// Each column of grad holds the XYZ gradient of one Cartesian coordinate.
vec3 cartesian(Appearance p, float light, float radius, vec3 dl, vec3 dr, out mat3 grad) {
    vec2 v = p.axis;
    grad = mat3(dl, v.x * dr - v.y * radius * p.dh, v.y * dr + v.x * radius * p.dh);
    return vec3(light, radius * v);
}

// Apply CAM16-UCS scaling to ZCAM lightness and colorfulness, preserving hue.
// Li et al. (2017), Appendix B, Eq. A3. doi:10.1002/col.22131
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

vec3 evaluate_xyz(vec3 xyz, View view, out mat3 grad) {
    return project(appearance(xyz, view), grad);
}

View make_view() {
    return model_view(flores_white_xyz);
}

// Evaluate the desired appearance in the source profile before fitting
// any channels to the target gamut.
vec3 source_coordinates(vec3 source, View view) {
    mat3 unused;
    return evaluate_xyz(source * flores_source_xyz, view, unused);
}

// Convert each XYZ gradient to a gradient in linear target RGB.
vec3 evaluate_target(vec3 rgb, View view, out mat3 grad) {
    mat3 xyz_grad;
    vec3 xyz = rgb * flores_target_xyz;
    vec3 value = evaluate_xyz(xyz, view, xyz_grad);
    grad = flores_target_xyz * xyz_grad;
    return value;
}

void local_axes(vec3 rgb, View view, out vec3 light, out vec3 hue) {
    mat3 basis = flores_target_xyz;
    Appearance p = appearance(rgb * basis, view);
    light = normalize(basis * p.dj);
    hue = basis * p.hueNormal;
}

// Width is relative to the reachable channel extent in the target basis.
const float LOW_WIDTH = 0.02;
const float HIGH_WIDTH = 0.044;
const float WHITE_RADIUS = 0.12;
const float WHITE_ROLLOFF = 7.0;
const float WHITE_FADE = 0.04;
const float SHADOW_SIGNAL_WEIGHT = 0.01;
const float SHADOW_LIGHTNESS = 1.25;
// Dimensionless limits shared by all profiles and viewing conditions.
const float HUE_PRIORITY = 4.5;
const float REGULARIZATION = 0.025;
const float RELAXATION = 0.65;
const int ITERATIONS = 6;

// The soft knees preserve each channel within [low, 1 - high].
// Highly saturated colors, especially reds, can lose some chroma.
vec3 fit(vec3 rgb, vec3 low, float high) {
    vec3 core = clamp(rgb, low, vec3(1.0 - high));
    vec3 t = rgb - core;
    vec3 w = mix(low - display_black(), vec3(high), greaterThan(t, vec3(0.0)));
    return core + shoulder(t, w);
}

vec3 initial_fit(vec3 raw, float d, float room, out vec3 low, out float high) {
    low = display_black() + min((d * LOW_WIDTH) * flores_extent, knee_limit());
    // Squared distance to white is one at a secondary and two at a
    // primary. Start rolling off saturated primaries earlier, with no
    // change in width or slope at the secondary boundary.
    float room2 = room * room;
    float primary = max(room2 - 1.0, 0.0);
    float width = HIGH_WIDTH * room * max(3.0 - room2, 0.0);
    high = min(width * (1.0 + primary * primary), knee_limit());
    return fit(raw, low, high);
}

vec3 solve(vec3 target, View view, vec3 raw, vec3 low, float high, vec3 first, vec3 gray) {
    vec3 y = first;
    mat3 grad;
    vec2 tangent = vec2(-target.z, target.y) / max(length(target.yz), 1e-9);

    // Each primary contributes Y_i (1 - Y_i) to the luminance-weighted
    // variance of a unit impulse. Normalize the mean to one half. This
    // keeps the hue penalty active farther along low-luminance primaries.
    vec3 luma = flores_target_xyz[1] / dot(flores_target_xyz[1], vec3(1.0));
    vec3 variance = luma * (1.0 - luma);
    float radius2 = 1.5 * dot(first * first, variance) / max(dot(variance, vec3(1.0)), 1e-12);
    float spare = max(1.0 - radius2, 0.0);

    // Near a dark primary, a hue correction can lift the other channels
    // enough to reverse a lightness ramp. Measure channel separation at
    // the first fit. Dividing by Y and the RGB sum favors saturated colors
    // with low luminance. Fade the extra weight at both black and high Y.
    float level = max(dot(first, luma), 1e-10);
    float floor_share = min(display_black() / level, 1.0);
    vec3 spread = first - first.gbr;
    float contrast = 0.5 * dot(spread, spread) / max(level * dot(first, vec3(1.0)), 1e-20);
    float shadow = SHADOW_LIGHTNESS * floor_share * (1.0 - floor_share) * contrast;

    float j_weight = 1.0;
    float hue_weight = 1.0;
    float regularization = REGULARIZATION;

    // Damped diagonal Gauss-Newton steps give extra weight to lightness and
    // hue errors. Anchoring each proposal to the unbounded target RGB helps
    // keep colors distinct beyond the knees.
    for (int i = 0; i < ITERATIONS; ++i) {
        vec3 error = target - evaluate_target(y, view, grad);
        vec3 hue = tangent.x * grad[1] + tangent.y * grad[2];
        if (i == 0) {
            // Measure the local metric at the first feasible point. The
            // squared gradient fractions are independent of RGB ordering.
            float light = dot(grad[0], grad[0]);
            float total = max(light + dot(grad[1], grad[1]) + dot(grad[2], grad[2]), 1e-20);
            float angular = dot(hue, hue) / total;
            j_weight = (1.0 + (1.0 - light / total) / 3.0) * (1.0 + shadow);
            hue_weight = 1.0 + 0.25 * (1.0 - angular) + (HUE_PRIORITY - angular) * spare * spare;
            // Geometric over arithmetic mean of squared singular values,
            // cubed. As the metric loses rank, strengthen the RGB anchor.
            float volume = determinant(grad * inversesqrt(total));
            float isotropy = clamp(27.0 * volume * volume, 0.0, 1.0);
            regularization *= 1.0 - 0.5 * isotropy;
        }
        vec3 force = j_weight * error.x * grad[0] + error.y * grad[1] + error.z * grad[2]
                   + (hue_weight - 1.0) * dot(tangent, error.yz) * hue;
        vec3 diag = j_weight * grad[0] * grad[0] + grad[1] * grad[1] + grad[2] * grad[2]
                  + (hue_weight - 1.0) * hue * hue;
        float anchor = regularization * dot(diag, vec3(1.0 / 3.0));
        vec3 proposal = y + (force + anchor * (raw - y)) / (diag + anchor);
        y = mix(y, fit(proposal, low, high), RELAXATION);
    }

    if (all(equal(gray, vec3(1.0))))
        return y;

    // When the first fit crosses the neutral axis, the hue correction can
    // be unstable. Reduce its weight when the error is large relative to
    // either chroma radius. The white-point shift limits this reduction.
    vec2 actual = evaluate_target(first, view, grad).yz;
    vec2 error = target.yz - actual;
    vec3 shift = gray - 1.0;
    float limit = dot(shift, shift) * target.x * target.x;
    float penalty = min(limit, 2.0 * dot(error, error));
    float r2 = min(dot(actual, actual), dot(target.yz, target.yz));
    float weight = r2 / max(r2 + penalty, 1e-20);
    return mix(first, y, weight);
}

// The 64^3 LUT uses an 8x8 grid of blue slices. Within each slice,
// red varies along x and green along y.
const int GRID = 64;
const int TILES = 8;
const float GRID_WHITE = 46.0;
float peak_rgb(vec3 v) {
    return max(v.r, max(v.g, v.b));
}

// Two quadratics meet with equal slope at JOIN. White lies on node 46.
// The rational extension above white keeps samples dense near white and
// covers the per-channel bound of 1 + sqrt(2).
const float JOIN = 0.625;
const float WHITE_SLOPE = 0.4;
const float EXTENSION = 0.625;
const float HEADROOM = 1.42;
const float KNOT = JOIN * (1.0 - 0.5 * WHITE_SLOPE * (1.0 - JOIN));
const float TOE = KNOT / (JOIN * JOIN);
const float SHOULDER = (1.0 - KNOT - WHITE_SLOPE * (1.0 - JOIN))
                     / ((1.0 - JOIN) * (1.0 - JOIN));
const float SPAN = float(GRID - 1) / GRID_WHITE - 1.0;
const float ABOVE = (HEADROOM / (1.0 + EXTENSION * HEADROOM)
                   - WHITE_SLOPE * SPAN) / (SPAN * SPAN);

// Invert the soft knees before interpolation. Limit the inverse gain
// when rounding puts a channel at the endpoint.
vec3 undo_fit(vec3 y, vec3 low, float high) {
    vec3 core = clamp(y, low, vec3(1.0 - high));
    vec3 t = y - core;
    vec3 w = mix(low - display_black(), vec3(high), greaterThan(t, vec3(0.0)));
    vec3 denom = max(w * w - t * t, max(1e-6 * w * w, vec3(1e-24)));
    return core + t * w * inversesqrt(denom);
}

// Store the signed correction in a floating-point LUT. Adding it to raw
// target RGB before fitting lets each pixel use its own knee widths.
vec3 correction(vec3 source) {
    vec3 raw = convert_rgb(source, flores_rgb_axes);
    float room = length(max(1.0 - source, 0.0));
    vec3 low;
    float high;
    float signal = length(max(source - display_black(), 0.0));
    vec3 first = initial_fit(raw, signal, room, low, high);
    if (signal == 0.0 || all(equal(first, raw)))
        return vec3(0.0);

    View view = make_view();
    vec3 target = source_coordinates(source, view);
    vec3 y = solve(target, view, raw, low, high, first, flores_rgb_axes[2]);
    return undo_fit(y, low, high) - raw;
}

vec3 from_grid(vec3 q) {
    vec3 d = q - 1.0;
    vec3 c = mix(vec3(-SHOULDER), vec3(ABOVE), greaterThan(d, vec3(0.0)));
    vec3 x = mix(TOE * q * q, 1.0 + d * (WHITE_SLOPE + c * d),
                 greaterThan(q, vec3(JOIN)));
    vec3 excess = max(x - 1.0, 0.0);
    return min(x, 1.0) + excess / (1.0 - EXTENSION * excess);
}

vec3 grid_entry(ivec3 node) {
    vec3 q = vec3(node) / GRID_WHITE;
    // The superwhite roll-off bounds each channel's excess by the distance
    // remaining to white in the other channels. Skip nodes whose neighboring
    // cells lie entirely beyond that bound.
    vec3 lower = from_grid(max(q - 1.0 / GRID_WHITE, 0.0));
    vec3 gap = max(1.0 - lower, 0.0);
    float excess = peak_rgb(lower) - 1.0;
    if (excess > 0.0 && excess * excess > dot(gap, gap))
        return vec3(0.0);

    vec3 x = from_grid(q);
    // Below white, the square-root spacing gives shadows more samples.
    // Store the correction divided by the square root of the source peak.
    float scale = min(peak_rgb(x), 1.0);
    return correction(x * scale) / max(scale, 1e-10);
}

void hook() {
    ivec2 pos = ivec2(gl_GlobalInvocationID.xy);
    ivec3 node = ivec3(pos % GRID, (pos.y / GRID) * TILES + pos.x / GRID);
    if (pos.x < GRID * TILES && node.z < GRID)
        imageStore(out_image, pos, vec4(grid_entry(node), 1.0));
}

//!HOOK OUTPUT
//!BIND HOOKED
//!BIND FLORES_TRANSFORM
//!BIND FLORES_LUT
//!COMPUTE 16 8
//!DESC gamut mapping (flores)

// Even identical profiles can shift gray if their viewing conditions differ.
vec3 convert_rgb(vec3 source, mat3 axes) {
    if (flores_source == flores_target && all(equal(axes[2], vec3(1.0))))
        return source;
    vec2 d = source.rb - source.g;
    return source.g * axes[2] + (d.x * axes[0] + d.y * axes[1]);
}

// Zero selects ideal black. A physical white-to-black ratio must exceed one.
float display_black() {
    if (contrast_ratio <= 1.0)
        return 0.0;
    return 1.0 / contrast_ratio;
}

// Reserve at most half the usable range for either knee.
float knee_limit() {
    return 0.5 * (1.0 - display_black());
}

// The shoulder has unit slope at the join and bounds the displacement by w.
vec3 shoulder(vec3 t, vec3 w) {
    return t * w * inversesqrt(max(w * w + t * t, vec3(1e-20)));
}

// Partial adaptation can push gray outside the target gamut. Keep the soft
// fit for neutral colors and fade in the LUT correction as chroma grows
// relative to the white-point shift.
float correction_weight(vec3 source, vec3 gray) {
    vec3 shift = gray - 1.0;
    float bias2 = dot(shift, shift);
    if (bias2 == 0.0)
        return 1.0;
    vec3 delta = source - source.gbr;
    float chroma2 = dot(delta, delta) / 3.0;
    float level = dot(source, vec3(1.0 / 3.0));
    return chroma2 / max(chroma2 + level * level * bias2, 1e-20);
}

// Keep the fitted toe on shifted grays. Compute the gap at white
// first to avoid reversals in an FP16 gray ramp.
vec3 fit_gray(vec3 raw, vec3 first, float high) {
    vec3 t = (raw - 1.0) + high;
    vec3 gap = high - shoulder(t, vec3(high));
    return mix(first, 1.0 - gap, greaterThan(t, vec3(0.0)));
}

// Width is relative to the reachable channel extent in the target basis.
const float LOW_WIDTH = 0.02;
const float HIGH_WIDTH = 0.044;
const float WHITE_RADIUS = 0.12;
const float WHITE_ROLLOFF = 7.0;
const float WHITE_FADE = 0.04;
const float SHADOW_SIGNAL_WEIGHT = 0.01;
const float SHADOW_LIGHTNESS = 1.25;
// Dimensionless limits shared by all profiles and viewing conditions.
const float HUE_PRIORITY = 4.5;
const float REGULARIZATION = 0.025;
const float RELAXATION = 0.65;
const int ITERATIONS = 6;

// The soft knees preserve each channel within [low, 1 - high].
// Highly saturated colors, especially reds, can lose some chroma.
vec3 fit(vec3 rgb, vec3 low, float high) {
    vec3 core = clamp(rgb, low, vec3(1.0 - high));
    vec3 t = rgb - core;
    vec3 w = mix(low - display_black(), vec3(high), greaterThan(t, vec3(0.0)));
    return core + shoulder(t, w);
}

vec3 initial_fit(vec3 raw, float d, float room, out vec3 low, out float high) {
    low = display_black() + min((d * LOW_WIDTH) * flores_extent, knee_limit());
    // Squared distance to white is one at a secondary and two at a
    // primary. Start rolling off saturated primaries earlier, with no
    // change in width or slope at the secondary boundary.
    float room2 = room * room;
    float primary = max(room2 - 1.0, 0.0);
    float width = HIGH_WIDTH * room * max(3.0 - room2, 0.0);
    high = min(width * (1.0 + primary * primary), knee_limit());
    return fit(raw, low, high);
}

// The 64^3 LUT uses an 8x8 grid of blue slices. Within each slice,
// red varies along x and green along y.
const int GRID = 64;
const int TILES = 8;
const float GRID_WHITE = 46.0;
float peak_rgb(vec3 v) {
    return max(v.r, max(v.g, v.b));
}

// Two quadratics meet with equal slope at JOIN. White lies on node 46.
// The rational extension above white keeps samples dense near white and
// covers the per-channel bound of 1 + sqrt(2).
const float JOIN = 0.625;
const float WHITE_SLOPE = 0.4;
const float EXTENSION = 0.625;
const float HEADROOM = 1.42;
const float KNOT = JOIN * (1.0 - 0.5 * WHITE_SLOPE * (1.0 - JOIN));
const float TOE = KNOT / (JOIN * JOIN);
const float SHOULDER = (1.0 - KNOT - WHITE_SLOPE * (1.0 - JOIN))
                     / ((1.0 - JOIN) * (1.0 - JOIN));
const float SPAN = float(GRID - 1) / GRID_WHITE - 1.0;
const float ABOVE = (HEADROOM / (1.0 + EXTENSION * HEADROOM)
                   - WHITE_SLOPE * SPAN) / (SPAN * SPAN);

// Filter red and green within one blue slice. Adjacent slices can lie
// on different tile rows, so interpolate blue explicitly.
vec3 slice_at(vec2 rg, int b) {
    vec2 origin = float(GRID) * vec2(b % TILES, b / TILES);
    vec2 uv = (origin + rg + 0.5) * FLORES_LUT_pt;
    return textureLod(FLORES_LUT_raw, uv, 0.0).rgb;
}

// Invert the LUT grid spacing. The rationalized quadratic root avoids
// cancellation near white.
vec3 to_grid(vec3 x) {
    vec3 d = x - 1.0;
    d /= 1.0 + EXTENSION * max(d, 0.0);
    vec3 c = mix(vec3(-SHOULDER), vec3(ABOVE), greaterThan(d, vec3(0.0)));
    vec3 upper = 1.0 + 2.0 * d / (sqrt(WHITE_SLOPE * WHITE_SLOPE + 4.0 * c * d)
                                + WHITE_SLOPE);
    vec3 q = mix(sqrt(x / TOE), upper, greaterThan(x, vec3(KNOT)));
    return min(q * GRID_WHITE, float(GRID - 1));
}

vec3 iterate(vec3 source, vec3 raw, vec3 low, float high, vec3 first) {
    // Below white, use the square root of the peak to recover the grid
    // coordinates and rescale the interpolated correction.
    float scale = sqrt(min(peak_rgb(source), 1.0));
    vec3 p = to_grid(source / max(scale, 1e-10));
    int b = min(int(p.z), GRID - 2);
    vec3 delta = scale * mix(slice_at(p.xy, b), slice_at(p.xy, b + 1), p.z - float(b));

    // Limit the correction to four times the initial displacement so it
    // vanishes smoothly at the inner edge of each knee.
    vec3 move = raw - first;
    delta *= sqrt(min(1.0, 16.0 * dot(move, move) / max(dot(delta, delta), 1e-20)));
    return fit(raw + delta, low, high);
}

// The distance to white in channels below 1 sets the available headroom
// for channels above 1. If all channels reach 1, the result is white.
vec3 prepare_source(vec3 source, out float room) {
    room = length(max(1.0 - source, 0.0));
    if (room == 0.0)
        return vec3(1.0);
    vec3 excess = shoulder(max(source - 1.0, 0.0), vec3(room));
    source = min(source, 1.0) + excess;

    // Move superwhite colors toward white along a straight line. Reduce the
    // headroom by the same factor to keep the upper knee aligned.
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

vec3 map_gamut(vec3 source, vec3 raw, float room, vec3 gray) {
    vec3 low;
    float high;
    float signal = length(max(source - display_black(), 0.0));
    vec3 first = initial_fit(raw, signal, room, low, high);
    // Skip the LUT when every channel lies inside its protected interval.
    if (all(equal(first, raw)))
        return raw;

    float weight = correction_weight(source, gray);
    if (weight == 0.0)
        return fit_gray(raw, first, high);

    // Near black, an interpolated correction can exceed a small toe
    // displacement. Keep more of it for colors far outside the gamut.
    if (signal == 0.0)
        return first;
    float black = display_black();
    if (black > 0.0) {
        vec3 move = raw - first;
        float energy = dot(move, move) + SHADOW_SIGNAL_WEIGHT * signal * signal;
        weight *= smoothstep(0.4 * black, black, signal) * energy / (energy + black * black);
    }
    vec3 y = iterate(source, raw, low, high, first);
    // Fade out the correction near white, where hue becomes unstable.
    float fade = room * room / (room * room + WHITE_FADE * WHITE_FADE);
    return mix(first, y, fade * weight);
}

// Both input and output use linear RGB with 1 at the respective reference white.
vec4 map_pixel(vec4 pixel, mat3 axes, float input_scale) {
    float room;
    // Clamp negative inputs and rescale before roll-off. Values above source
    // white can still fall within the target range.
    vec3 source = prepare_source(max(pixel.rgb, 0.0) * input_scale, room);
    vec3 raw = convert_rgb(source, axes);
    // Output RGB stays in [display black, 1]. Alpha passes through unchanged.
    pixel.rgb = clamp(map_gamut(source, raw, room, axes[2]), display_black(), 1.0);
    return pixel;
}

// Load the transform once per 16x8 workgroup.
shared mat3 rgb_axes;
shared float input_scale;

void hook() {
    if (gl_LocalInvocationIndex == 0u) {
        rgb_axes = flores_rgb_axes;
        input_scale = flores_input_scale;
    }
    // All lanes must reach the barrier, including those outside the image.
    barrier();

    ivec2 pos = ivec2(gl_GlobalInvocationID.xy);
    if (all(lessThan(pos, imageSize(out_image))))
        imageStore(out_image, pos, map_pixel(HOOKED_tex(HOOKED_pos), rgb_axes, input_scale));
}
