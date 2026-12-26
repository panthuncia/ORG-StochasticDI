// Stochastic lighting's guide (docs/stochastic_lighting.md "Denoiser", "Overhaul phase 2", "Overhaul phase 5"): per pixel, at full
// resolution, a deterministic prediction of the unshadowed light the pixel's light grid froxel brings, the sun included, as the
// reference's loop (stochasticReference.hlsl) evaluates it but with no rays. Deterministic: no random numbers; the same surfaces
// and lights give the same value. In froxels of at most STOCHASTIC_GUIDE_SMALL_FROXEL lights (every froxel at 16-64 lights in
// the test scene) it is exact: every light through the estimator's own contribution function (StochasticEvaluateLightUnshadowed)
// over the population selection draws from (the froxel's run, directional lights included; a listed light outside the run is out
// of range and contributes 0 there too). In larger froxels the far-field guide (STOCHASTIC_GUIDE_FAR_FIELD, below) evaluates the
// lights near the pixel's 8x8 group, or carrying a large share of its light, exactly, and the many others as one virtual light per
// group, so its cost stops growing with the light count (2.7 ms at 256 and at 1024 lights, where the exact walk costs 4.6 and 21).
//
// The denoiser accumulates the noisy signal divided by the guide (shading divides at the sampled pixel) and multiplies by the
// guide at the output pixel after the spatial filter, averaging ratios of sums (sum S / sum G over the same weights). For a
// deterministic guide P > 0 that keeps the converged mean whatever P's accuracy where the ratio S / P does not vary with P at the
// averaging scale; the closer P is to S, the less is left to accumulate (and a P whose pixel-scale structure is not the light's,
// such as a guide without Fresnel, biases: "Overhaul phase 5").
//
// Output, R32G32_Float (fp16 can't hold 250 / (1 cm)^2), in the denoiser's demodulated domain
// (STOCHASTIC_DEMODULATION_FLOOR, StochasticDemodulatedLuminance in stochasticLightingRootConstants.h):
//   r = lum(sum of the lights' unshadowed diffuse / max(BaseColorOpacity.rgb, 0.02)), weights (0.25, 0.5, 0.25)
//   g = lum(sum of the lights' unshadowed specular / max(SpecularAo.rgb, 0.02)), the same weights
// Background pixels get 0.
// With STOCHASTIC_FLAG_MIXTURE (docs/stochastic_lighting.md "Guide-normalized accumulation"), also the light-mixture signature
// (STOCHASTIC_GUIDE_SIGNATURE_UAV, R32G32_UInt): each light's share of the pixel's light (GUIDE_SIGNATURE_MEASURE), summed into 8
// buckets by light (StochasticSignatureBucket), a byte each; per pixel, or averaged per 4x4 block (STOCHASTIC_SIGNATURE_LOWRES).
#define STOCHASTIC_USES_SURFACE 1
#define STOCHASTIC_SURFACE_GUIDES 1
#include "StochasticShaders/include/stochasticCommon.hlsli"

// Which normal the guide's lights are evaluated with. 0: the shading normal (normal-mapped), exactly what the estimator's
// samples use. 1: the geometric normal, from the depth buffer (STOCHASTIC_GUIDE_SHADING_FLOOR below keeps it positive where
// the samples are). The denoiser filters the ratio sample / guide across pixels (the reduced-resolution reconstruction, the
// spatial filter) and over jittered frames, then multiplies by the output pixel's guide; that is unbiased only where the
// ratio does not vary with the guide's own fine detail. Normal maps make the two anticorrelated at pixel scale (a bump facing
// the light has a large guide and is the likeliest to be shadowed by the coarser BVH), which brightened shadowed pixels.
#ifndef STOCHASTIC_GUIDE_NORMAL
#define STOCHASTIC_GUIDE_NORMAL 0
#endif
// With the geometric normal: the guide is at least this fraction of the shading normal's, so it is positive wherever a
// sample can be (a lobe whose guide is 0 is written as 0, which would lose light at the geometric terminator). 0: off (and
// the shading normal's guide is not evaluated).
#ifndef STOCHASTIC_GUIDE_SHADING_FLOOR
#define STOCHASTIC_GUIDE_SHADING_FLOOR 0.25f
#endif

// The geometric normal in world space from the linear depth, as the denoiser's DenoiseGeometricNormal: along each axis the
// neighbour nearer in depth, facing the camera. The shading normal where an axis has no valid neighbour.
float3 StochasticGuideGeometricNormal(uint2 pixel, float3 shadingNormal)
{
    const StochasticFrameConstants frameConstants = StochasticFrame();
    const OrgCamera camera = frameConstants.camera;
    const int2 screen = int2(frameConstants.screenWidth, frameConstants.screenHeight);
    const float2 resolution = float2(screen);
    const int2 center = int2(pixel);
    const float centerDepth = StochasticLoadLinearDepth(uint2(center));
    const float3 centerVS = StochasticViewPosition(float2(center), centerDepth, resolution, camera);
    float3 axes[2];
    [unroll]
    for (uint axis = 0; axis < 2u; ++axis)
    {
        const int2 step = axis == 0u ? int2(1, 0) : int2(0, 1);
        const int2 plus = min(center + step, screen - 1);
        const int2 minus = max(center - step, int2(0, 0));
        const float depthPlus = StochasticLoadLinearDepth(uint2(plus));
        const float depthMinus = StochasticLoadLinearDepth(uint2(minus));
        const bool validPlus = asuint(depthPlus) != STOCHASTIC_NO_DEPTH && any(plus != center);
        const bool validMinus = asuint(depthMinus) != STOCHASTIC_NO_DEPTH && any(minus != center);
        const bool usePlus = validPlus && (!validMinus || abs(depthPlus - centerDepth) <= abs(depthMinus - centerDepth));
        axes[axis] = usePlus ? StochasticViewPosition(float2(plus), depthPlus, resolution, camera) - centerVS
            : validMinus ? centerVS - StochasticViewPosition(float2(minus), depthMinus, resolution, camera) : 0.0f;
    }
    float3 normalVS = cross(axes[0], axes[1]);
    const float lengthSquared = dot(normalVS, normalVS);
    if (lengthSquared <= 1e-20f)
    {
        return shadingNormal;
    }
    normalVS *= rsqrt(lengthSquared);
    if (dot(normalVS, centerVS) > 0.0f)
    {
        normalVS = -normalVS;
    }
    return normalize(mul(normalVS, (float3x3)camera.viewInverse));
}

// The light-mixture signature (STOCHASTIC_FLAG_MIXTURE; stochasticLightingRootConstants.h, docs/stochastic_lighting.md
// "Overhaul phase 4"): what each light's share is measured in. 0: its unshadowed radiance (diffuse + specular as shaded,
// luminance with the guide's weights), so a light's share is its share of what the pixel shows, and one signature serves
// both lobes' histories (the light whose visibility the history holds is the same for both). 1: its diffuse alone (no
// view dependence, so steadier under jitter where a normal map moves a highlight from light to light). 2: its incident
// radiance times a wrapped cosine, 0.5 + 0.5 N.L (no BRDF, and a normal map's bumps move it half as much as N.L, with no
// cut-off at the terminator). 2 by default: one signature serves both lobes either way, and with 0 or 1 the shares of lights
// low over the ground swing with the normal map from pixel to pixel and with the jitter from frame to frame, which read as a
// mixture change on 7-13% of the pixels of a still view (2: 0.07-0.5%, stochasticDenoise.hlsl DENOISE_MIXTURE_RADIUS).
// The shares need not match the guide's lobes: they only have to move when the light comes from other lights.
// 3: its incident radiance alone (no normal at all). The far-field guide (STOCHASTIC_GUIDE_FAR_FIELD, below) always uses 3,
// since it knows its far lights only at a point per group of pixels, not at each pixel's normal.
#ifndef STOCHASTIC_GUIDE_SIGNATURE_LOBES
#define STOCHASTIC_GUIDE_SIGNATURE_LOBES 2
#endif

// The far-field guide (docs/stochastic_lighting.md). 0: every pixel walks every light of its froxel through
// the full BRDF (phase 2's guide; its cost grows with the lights a froxel holds: 1.0 ms at 16 lights, 21 ms at 1024). 1: froxels of
// more than STOCHASTIC_GUIDE_SMALL_FROXEL lights (smaller ones keep the exact walk): each 8x8 group splits each of its froxels' lights,
// cooperatively, into exact and far ones relative to the box its pixels' surface points span and their share of its light
// (GuideNearWeight): an exact light (or the sun) is evaluated at every pixel, as before; the far ones are summed once
// per group into a first-order expansion of their irradiance about the box's centre (GuideAddFar) and turned into a light
// per pixel (GuideFarLight). The guide stays deterministic (no random numbers; the split and the sums depend only on this
// frame's surfaces and lights) and continuous (the split weight fades, the expansion's first order matches its neighbours'
// to second order). Only the paired ratio needs the exact guide (it assumes E[X] = G).
#ifndef STOCHASTIC_GUIDE_FAR_FIELD
#define STOCHASTIC_GUIDE_FAR_FIELD 1
#endif
#if STOCHASTIC_GUIDE_FAR_FIELD
#define GUIDE_SIGNATURE_MEASURE 3
#else
#define GUIDE_SIGNATURE_MEASURE STOCHASTIC_GUIDE_SIGNATURE_LOBES
#endif

// The guide's per-light term is the host's (stochastic.surface, StochasticHostEvaluateLightGuide): its full contribution, or
// a cheaper term (fast) where the host says it matches the full one for this surface (StochasticHostGuideFast). Any
// deterministic positive guide keeps the stationary mean (the ratio of sums is S / G times G); one whose pixel-scale structure
// is not the light's (without Fresnel, say) biases it.
// Performance pass (docs/stochastic_lighting.md), each exact (the same values):
//   The host's per-view terms are built once per pixel (StochasticHostMakeGuideContext), not per light.
//   STOCHASTIC_GUIDE_FRAGMENT_ALBEDO 1: the demodulation albedos from the surface already loaded (StochasticHostSurfaceAlbedo,
//     which must equal the DiffuseAlbedo and SpecularAlbedo inputs), not two more texture loads after the group's barriers.
//   STOCHASTIC_GUIDE_SKIP_EMPTY_FAR 1: a group none of whose pixels is in a large froxel skips the far field's clearing,
//     walks and barriers (at 16-64 lights, nearly every group).
#ifndef STOCHASTIC_GUIDE_FRAGMENT_ALBEDO
#define STOCHASTIC_GUIDE_FRAGMENT_ALBEDO 1
#endif
#ifndef STOCHASTIC_GUIDE_SKIP_EMPTY_FAR
#define STOCHASTIC_GUIDE_SKIP_EMPTY_FAR 1
#endif
// The lights' summed unshadowed diffuse and specular at a surface; with mixture, each light's share measure (above) summed
// into its signature bucket (buckets 0-3 in bucketsLow, 4-7 in bucketsHigh).
void StochasticGuideSum(StochasticSurface surface, StochasticHostGuideContext context, StochasticCandidates range, bool mixture,
    out float3 diffuse, out float3 specular, out float4 bucketsLow, out float4 bucketsHigh, bool fast)
{
    diffuse = 0.0f;
    specular = 0.0f;
    bucketsLow = 0.0f;
    bucketsHigh = 0.0f;
    for (uint i = 0; i < range.count; i++)
    {
        const uint lightIndex = StochasticHostCandidateLight(range.first + i);
        const StochasticHostLight light = StochasticLoadLight(lightIndex);
        float3 contributionDiffuse, contributionSpecular, incident, toLight;
        if (StochasticHostEvaluateLightGuide(surface.host, context, light, fast, contributionDiffuse, contributionSpecular, incident, toLight))
        {
            const float3 d = max(contributionDiffuse, 0.0f);
            const float3 s = max(contributionSpecular, 0.0f);
            diffuse += d;
            specular += s;
            if (mixture)
            {
#if GUIDE_SIGNATURE_MEASURE == 3
                const float share = StochasticDemodulatedLuminance(max(incident, 0.0f));
#elif GUIDE_SIGNATURE_MEASURE == 2
                const float share = StochasticDemodulatedLuminance(max(incident, 0.0f)) * saturate(0.5f + 0.5f * dot(surface.normal, toLight));
#elif GUIDE_SIGNATURE_MEASURE == 1
                const float share = StochasticDemodulatedLuminance(d);
#else
                const float share = StochasticDemodulatedLuminance(d + s);
#endif
                const uint bucket = StochasticSignatureBucket(lightIndex, StochasticHostLightKey(light));
                bucketsLow += select(bucket == uint4(0u, 1u, 2u, 3u), share, 0.0f);
                bucketsHigh += select(bucket == uint4(4u, 5u, 6u, 7u), share, 0.0f);
            }
        }
    }
}

// The exact walk, with the host's fast term where it matches the full one: the choice is made once per pixel, outside the loop,
// so each loop is compiled for one term (inside the loop, both terms' registers at once: slower than the full term alone).
#define GUIDE_SUM(surface, context, range, mixture, d, s, bl, bh) \
    if (StochasticHostGuideFast(surface.host, false)) { StochasticGuideSum(surface, context, range, mixture, d, s, bl, bh, true); } \
    else { StochasticGuideSum(surface, context, range, mixture, d, s, bl, bh, false); }

// ---- The far-field guide (STOCHASTIC_GUIDE_FAR_FIELD).
//
// Per group, for each distinct froxel its pixels read (up to GUIDE_SLOTS; a pixel of a fifth froxel walks its lights alone):
// the box its pixels' surface points span (centre c, half-diagonal R) and their mean shading normal N0. Each light gets a weight
// n in [0, 1] (GuideNearWeight), the larger of two:
//   - near: 1 at d <= STOCHASTIC_GUIDE_NEAR_RATIO * R from c, fading to 0 at STOCHASTIC_GUIDE_FAR_RATIO * R, so a light whose
//     1 / d^2 varies quickly across the box (one skimming the surface) is exact;
//   - share: 1 where its incident radiance at c is at least STOCHASTIC_GUIDE_SHARE of the slot's point and spot lights' total,
//     fading to 0 at half that, so the few lights that carry most of the box's light (all of them at 16 lights in a froxel of 4)
//     are exact wherever they are;
// and directional lights 1. Every pixel evaluates n times each light with n > 0 exactly, as the exact guide does. The group sums
// (1 - n) times the rest, the many lights that each carry little, into one virtual directional light:
//   E(p, N) = sum_i e_i(p) max(0, N . L_i(p))  ~  max(0, N . G(p)),   G = sum_i h_i e_i L_i,
// h_i = smoothstep(-0.1, 0.1, N0 . L_i) (the lights above the box's mean horizon). That is exact while N and N0 see the same
// lights; a normal-mapped pixel differs only through lights near the horizon, which give little light. G is expanded to first
// order in p about c (GuideAddFar: G and its Jacobian), so its error at the box's edge is second order, about 3 (R / d)^2 of a
// light at d (19% at the far ratio, 4; ratios 3 / 6 until 2026-11-17 gave the same accuracy at 256 lights, docs "Speed options
// (2026-11-17)"), and so is the step between two groups' expansions. The virtual light is shaded through
// the full BRDF with the pixel's own normal (GuideFarLight), so the far lights' diffuse follows the normal map as the exact
// guide's does.
//
// Cost: the walk is shared by the group's 64 pixels (a froxel of 200 lights is about 3 lights a thread, twice: the total, then
// the split), and a pixel evaluates its exact lights plus one.
#ifndef STOCHASTIC_GUIDE_NEAR_RATIO
#define STOCHASTIC_GUIDE_NEAR_RATIO 2.0f
#endif
#ifndef STOCHASTIC_GUIDE_FAR_RATIO
#define STOCHASTIC_GUIDE_FAR_RATIO 4.0f
#endif
#ifndef STOCHASTIC_GUIDE_SHARE
#define STOCHASTIC_GUIDE_SHARE 0.125f
#endif
// The share test only runs in slots of at most this many lights: it needs a walk of its own (the total first), 1.2 ms at 1024
// lights, where a froxel holds ~200 lights and hardly any carries 3% of the light.
#ifndef STOCHASTIC_GUIDE_SHARE_MAX_LIGHTS
#define STOCHASTIC_GUIDE_SHARE_MAX_LIGHTS 64u
#endif
// The far light's floor, as a fraction of its radiance (GuideFarLight).
#define GUIDE_FAR_FLOOR 0.05f
// The box's half-diagonal is at least this (metres), so a group of one pixel still has a scale.
#define GUIDE_MIN_RADIUS 1e-3f
// The far lights' specular is smooth: max(0, N0 . G) / pi in the guide's demodulated domain, with no structure of its own at
// pixel scale. The ratio of sums then blurs their highlights as the unnormalized denoiser does, instead of imprinting a virtual
// light's one highlight where the real lights have many.

// Pixels whose froxel holds at most this many lights evaluate them all exactly, without the group's walk (at 16 lights, nearly
// every froxel): the far field pays only where there are lights to save.
#ifndef STOCHASTIC_GUIDE_SMALL_FROXEL
#define STOCHASTIC_GUIDE_SMALL_FROXEL 32u
#endif
// A slot is a froxel, a depth bin (STOCHASTIC_GUIDE_DEPTH_BINS per doubling of depth, about 15% each) and whether its pixels transmit
// light from behind (StochasticHostSurfaceTransmits: such a slot has no horizon, and shares nothing with opaque pixels), so a group spanning a
// leaf and the ground behind it (one froxel: a slice is about 50% deep) gets a box per layer, not one box metres deep whose
// near radius would hold every light. A pixel whose slot does not fit joins its froxel's first slot (the box grows), or walks
// its lights alone if its froxel has none.
#define GUIDE_SLOTS 8u
#ifndef STOCHASTIC_GUIDE_DEPTH_BINS
#define STOCHASTIC_GUIDE_DEPTH_BINS 5.0f
#endif
#define GUIDE_MASK_WORDS 32u // A slot's exact lights as a bitmask over its run: froxels of up to 1024 lights.
#define GUIDE_MAX_SLOT_LIGHTS (GUIDE_MASK_WORDS * 32u)
#define GUIDE_EMPTY 0xFFFFFFFFu
#define GUIDE_MAX_WAVES 4u // 64 threads in waves of 16 or more. In smaller ones the group walks its lights alone (gs_overflow).
// G (3), its Jacobian (symmetric: xx yy zz, xy xz yz), and the signature's 8 buckets (incident radiance).
#define GUIDE_FAR_TERMS 17u
#define GUIDE_NORMAL_SCALE 32767.0f

groupshared uint gs_slotCell[GUIDE_SLOTS];
groupshared uint2 gs_slotRange[GUIDE_SLOTS]; // First index, count.
groupshared uint gs_slotBounds[GUIDE_SLOTS * 6u]; // Order-preserving uints of the min xyz, then the max xyz.
groupshared int gs_slotNormal[GUIDE_SLOTS * 3u]; // The sum of the pixels' normals, fixed point.
groupshared uint gs_nearMask[GUIDE_SLOTS * GUIDE_MASK_WORDS];
groupshared float gs_far[GUIDE_MAX_WAVES * GUIDE_SLOTS * GUIDE_FAR_TERMS];
groupshared float gs_total[GUIDE_MAX_WAVES * GUIDE_SLOTS];
// Each slot's centre and radius, mean normal and share flag (1) or not (0), once the walk is done (the finalize step after the walk).
groupshared float4 gs_slotCenter[GUIDE_SLOTS];
groupshared float4 gs_slotNormal4[GUIDE_SLOTS];
groupshared uint gs_waveCounter;
groupshared uint gs_overflow; // More distinct slot keys than slots, or more waves than GUIDE_MAX_WAVES: every pixel of the group walks its lights alone.
// The low-resolution signature (STOCHASTIC_SIGNATURE_LOWRES): each 4x4 block's summed shares (two buckets' bytes per word,
// 16 bits each: at most 16 * 255) and its lit pixels.
groupshared uint gs_blockShares[4u * 4u];
groupshared uint gs_blockCount[4u];
#if defined(STOCHASTIC_SURFACE_CLASS)
groupshared uint4 gs_class[16]; // per thread, a bit for its pixel's class (StochasticPixelSurfaceClass)
#endif

struct DirectLightContributionGuide
{
    float3 diffuse;
    float3 specular;
};

uint GuideOrderedUint(float value)
{
    const uint bits = asuint(value);
    return (bits & 0x80000000u) != 0u ? ~bits : (bits | 0x80000000u);
}

float GuideOrderedFloat(uint ordered)
{
    return asfloat((ordered & 0x80000000u) != 0u ? (ordered & 0x7FFFFFFFu) : ~ordered);
}

struct GuideSlot
{
    bool share; // The share test applies (STOCHASTIC_GUIDE_SHARE_MAX_LIGHTS).
    float3 center;
    float radius;
    float3 normal; // The mean shading normal, unit length (or 0: no horizon, as in a slot of transmitting pixels).
    float total; // The point and spot lights' summed incident radiance at the centre.
};

GuideSlot GuideLoadSlot(uint slot)
{
    GuideSlot result;
    const float3 boundsMin = float3(GuideOrderedFloat(gs_slotBounds[slot * 6u]), GuideOrderedFloat(gs_slotBounds[slot * 6u + 1u]),
        GuideOrderedFloat(gs_slotBounds[slot * 6u + 2u]));
    const float3 boundsMax = float3(GuideOrderedFloat(gs_slotBounds[slot * 6u + 3u]), GuideOrderedFloat(gs_slotBounds[slot * 6u + 4u]),
        GuideOrderedFloat(gs_slotBounds[slot * 6u + 5u]));
    result.share = STOCHASTIC_GUIDE_SHARE > 0.0f && gs_slotRange[slot].y <= STOCHASTIC_GUIDE_SHARE_MAX_LIGHTS;
    result.center = 0.5f * (boundsMin + boundsMax);
    result.radius = max(0.5f * length(boundsMax - boundsMin), GUIDE_MIN_RADIUS);
    const float3 normalSum = float3(gs_slotNormal[slot * 3u], gs_slotNormal[slot * 3u + 1u], gs_slotNormal[slot * 3u + 2u]);
    const float normalLength = length(normalSum);
    result.normal = normalLength > 0.0f ? normalSum / normalLength : 0.0f;
    float total = 0.0f;
    [unroll]
    for (uint wave = 0; wave < GUIDE_MAX_WAVES; ++wave)
    {
        total += gs_total[wave * GUIDE_SLOTS + slot];
    }
    result.total = total;
    return result;
}

// The slot as the pixels read it once the walk is done: the waves' far terms are summed into wave 0's by the finalize step after the walk.
GuideSlot GuideLoadFinalSlot(uint slot)
{
    GuideSlot result;
    const float4 center = gs_slotCenter[slot];
    const float4 normal = gs_slotNormal4[slot];
    result.center = center.xyz;
    result.radius = center.w;
    result.normal = normal.xyz;
    result.share = normal.w > 0.0f;
    result.total = gs_total[slot];
    return result;
}

// A point or spot light's incident radiance at a point (luminance with the guide's weights).
float GuideIncident(StochasticHostLight light, float3 position)
{
    return StochasticDemodulatedLuminance(max(StochasticHostIncidentRadiance(light, position), 0.0f));
}

// How much of a light the pixels evaluate exactly (1) rather than in the far field (0).
float GuideNearWeight(StochasticHostLight light, GuideSlot slot)
{
    const StochasticLightShape shape = StochasticHostLightShape(light);
    if (shape.kind == STOCHASTIC_LIGHT_DIRECTIONAL)
    {
        return 1.0f;
    }
    const float ratio = length(shape.position - slot.center) / slot.radius;
    const float near = saturate((STOCHASTIC_GUIDE_FAR_RATIO - ratio) / (STOCHASTIC_GUIDE_FAR_RATIO - STOCHASTIC_GUIDE_NEAR_RATIO));
    if (!slot.share)
    {
        return near;
    }
    const float share = slot.total > 0.0f
        ? saturate(2.0f * GuideIncident(light, slot.center) / (STOCHASTIC_GUIDE_SHARE * slot.total) - 1.0f) : 0.0f;
    return max(near, share);
}

// Adds weight times a point or spot light's far-field terms at the slot's centre: G (its incident radiance e there, luminance
// with the guide's weights, along its direction L, times the horizon weight) and G's Jacobian (the host's falloff and its
// derivative, StochasticHostLightFalloff; the horizon weight and a spot's cone are taken at the centre only). Also its signature
// bucket's share, measured as e.
void GuideAddFar(StochasticHostLight light, uint lightIndex, GuideSlot slot, float weight, inout float3 g, inout float3 jacobianDiagonal,
    inout float3 jacobianOff, inout float4 bucketsLow, inout float4 bucketsHigh)
{
    const float3 toLight = StochasticHostLightShape(light).position - slot.center;
    const float s = max(dot(toLight, toLight), 1e-12f);
    const float d = sqrt(s);
    const float3 l = toLight / d;
    float3 intensityColor;
    float falloff, falloffDerivative;
    StochasticHostLightFalloff(light, l, s, intensityColor, falloff, falloffDerivative);
    const float intensity = StochasticDemodulatedLuminance(max(intensityColor, 0.0f));
    const float e = intensity * falloff;
    // de/ds; the gradient of e is de/ds * (-2 toLight): along L, magnitude gradient = -2 d de/ds >= 0.
    const float gradient = -2.0f * d * intensity * falloffDerivative;
    const float horizon = all(slot.normal == 0.0f) ? 1.0f : smoothstep(-0.1f, 0.1f, dot(slot.normal, l));
    const float w = weight * horizon;
    g += w * e * l;
    // d(e L) / dp = (gradient + e / d) L L^T - (e / d) I.
    const float radial = w * (gradient + e / d);
    const float isotropic = w * e / d;
    jacobianDiagonal += radial * l * l - isotropic;
    jacobianOff += radial * float3(l.x * l.y, l.x * l.z, l.y * l.z);
    const uint bucket = StochasticSignatureBucket(lightIndex, StochasticHostLightKey(light));
    bucketsLow += select(bucket == uint4(0u, 1u, 2u, 3u), weight * e, 0.0f);
    bucketsHigh += select(bucket == uint4(4u, 5u, 6u, 7u), weight * e, 0.0f);
}

// The far field at a surface point, offset from the slot's centre: G expanded there, as a white directional light of radiance
// |G| from G / |G|, shaded. Adds radiance to diffuse; returns the smooth specular (demodulated).
float GuideFarLight(StochasticSurface surface, StochasticHostGuideContext context, GuideSlot slot, float3 offset, float3 g, float3 jacobianDiagonal,
    float3 jacobianOff, float3 diffuseAlbedo, inout float3 diffuse)
{
    const float3 here = g + float3(
        jacobianDiagonal.x * offset.x + jacobianOff.x * offset.y + jacobianOff.y * offset.z,
        jacobianOff.x * offset.x + jacobianDiagonal.y * offset.y + jacobianOff.z * offset.z,
        jacobianOff.y * offset.x + jacobianOff.z * offset.y + jacobianDiagonal.z * offset.z);
    const float radiance = length(here);
    if (!(radiance > 0.0f))
    {
        return 0.0f;
    }
    DirectLightContributionGuide c;
    StochasticHostEvaluateDirectionalGuide(surface.host, context, here / radiance, radiance, StochasticHostGuideFast(surface.host, true),
        c.diffuse, c.specular);
    // A floor independent of the normal: where the pixel's normal faces away from G but not from every far light, the guide
    // must not be 0 (a lobe whose guide is 0 is written as 0 and loses its light; 0.1% of pixels at 64 lights without it).
    diffuse += max(c.diffuse, 0.0f) + (GUIDE_FAR_FLOOR / STOCHASTIC_PI) * radiance * diffuseAlbedo;
    const float3 normal = all(slot.normal == 0.0f) ? surface.normal : slot.normal;
    return max(dot(normal, here), GUIDE_FAR_FLOOR * radiance) * (1.0f / STOCHASTIC_PI);
}

[numthreads(8, 8, 1)]
void StochasticGuideCS(uint3 id : SV_DispatchThreadID, uint3 threadId : SV_GroupThreadID, uint groupIndex : SV_GroupIndex)
{
    const uint2 pixel = id.xy;
    const uint2 screen = StochasticScreen();
    const bool inside = all(pixel < screen);
    const bool mixture = (STOCHASTIC_FLAGS & STOCHASTIC_FLAG_MIXTURE) != 0u;
    // Every thread reaches every barrier below; `active` marks those with a surface.
    if (groupIndex < GUIDE_SLOTS)
    {
        gs_slotCell[groupIndex] = GUIDE_EMPTY;
        gs_slotRange[groupIndex] = 0u;
        [unroll]
        for (uint axis = 0; axis < 3u; ++axis)
        {
            gs_slotBounds[groupIndex * 6u + axis] = 0xFFFFFFFFu;
            gs_slotBounds[groupIndex * 6u + 3u + axis] = 0u;
            gs_slotNormal[groupIndex * 3u + axis] = 0;
        }
    }
#if !STOCHASTIC_GUIDE_SKIP_EMPTY_FAR
    for (uint word = groupIndex; word < GUIDE_SLOTS * GUIDE_MASK_WORDS; word += 64u)
    {
        gs_nearMask[word] = 0u;
    }
    for (uint term = groupIndex; term < GUIDE_MAX_WAVES * GUIDE_SLOTS * GUIDE_FAR_TERMS; term += 64u)
    {
        gs_far[term] = 0.0f;
    }
    if (groupIndex < GUIDE_MAX_WAVES * GUIDE_SLOTS)
    {
        gs_total[groupIndex] = 0.0f;
    }
#endif
    if (groupIndex < 16u)
    {
        gs_blockShares[groupIndex] = 0u;
    }
    if (groupIndex < 4u)
    {
        gs_blockCount[groupIndex] = 0u;
    }
    if (groupIndex == 0u)
    {
        gs_waveCounter = 0u;
        gs_overflow = 0u;
    }
#if defined(STOCHASTIC_SURFACE_CLASS)
#if defined(STOCHASTIC_SIMPLE_SURFACE_GUIDES)
    // The simple class guides every pixel (Options::simpleSurfaceGuides), unless the paired ratio needs the exact guide.
    const bool classes = (STOCHASTIC_FLAGS & STOCHASTIC_FLAG_PAIRED) != 0u;
#else
    const bool classes = true;
#endif
    gs_class[groupIndex >> 2u][groupIndex & 3u] = 1u << (classes ? StochasticPixelSurfaceClass(inside, pixel, STOCHASTIC_FLAGS) : 1u);
#endif
    GroupMemoryBarrierWithGroupSync();
#if defined(STOCHASTIC_SURFACE_CLASS)
    // A group is the permutation's of its widest pixel: each group runs once, with the pixels it has without classes. Uniform over the group, so no thread is left at a barrier.
    {
        uint4 any = 0u;
        [unroll]
        for (uint k = 0; k < 16u; ++k)
        {
            any |= gs_class[k];
        }
        if (firstbithigh(any.x | any.y | any.z | any.w) != STOCHASTIC_SURFACE_CLASS)
        {
            return;
        }
    }
#endif

    StochasticSurface surface = (StochasticSurface)0;
    const bool active = inside && StochasticLoadSurface(pixel, surface);
    StochasticCandidates lightRange = (StochasticCandidates)0;
    uint slot = GUIDE_EMPTY;
    bool transmits = false;
    if (active)
    {
        lightRange = StochasticLoadCandidates(pixel, surface);
#if STOCHASTIC_GUIDE_FAR_FIELD
        // The paired ratio (STOCHASTIC_FLAG_PAIRED) needs the exact guide, G = E[X] (docs/stochastic_lighting.md): no pixel takes a slot, so every group takes the exact walk.
        if (lightRange.count > STOCHASTIC_GUIDE_SMALL_FROXEL && lightRange.count <= GUIDE_MAX_SLOT_LIGHTS
            && (STOCHASTIC_FLAGS & STOCHASTIC_FLAG_PAIRED) == 0u)
        {
            // This pixel's slot among the group's (a lock-free set of up to GUIDE_SLOTS keys: froxel, transmits, depth bin).
            const uint cell = lightRange.key;
            const uint bin = uint(int(floor(log2(max(-surface.viewZ, 1e-4f)) * STOCHASTIC_GUIDE_DEPTH_BINS))) & 63u;
            transmits = StochasticHostSurfaceTransmits(surface.host);
            const uint key = (cell << 7u) | (transmits ? 64u : 0u) | bin;
            [unroll]
            for (uint k = 0; k < GUIDE_SLOTS; ++k)
            {
                if (slot == GUIDE_EMPTY)
                {
                    uint previous;
                    InterlockedCompareExchange(gs_slotCell[k], GUIDE_EMPTY, key, previous);
                    if (previous == GUIDE_EMPTY || previous == key)
                    {
                        slot = k;
                        if (previous == GUIDE_EMPTY)
                        {
                            gs_slotRange[k] = uint2(lightRange.first, lightRange.count);
                        }
                    }
                }
            }
            if (slot == GUIDE_EMPTY)
            {
                // No slot left. Which keys won one is a race, so rather than join one (a result that would depend on the
                // race), the whole group takes the exact path (rare: nine depth layers or slices in 8x8 pixels).
                InterlockedOr(gs_overflow, 1u);
            }
        }
#endif
    }
#if STOCHASTIC_GUIDE_FAR_FIELD
    // Each slot's box and normal sum, reduced per wave first (one atomic per wave and slot instead of one per pixel).
    {
        bool pending = slot != GUIDE_EMPTY;
        const int3 normal = transmits ? 0 : int3(round(surface.normal * GUIDE_NORMAL_SCALE));
        [loop]
        while (WaveActiveAnyTrue(pending))
        {
            if (pending)
            {
                const uint first = WaveReadLaneFirst(slot);
                if (slot == first)
                {
                    const float3 low = WaveActiveMin(surface.position);
                    const float3 high = WaveActiveMax(surface.position);
                    const int3 normalSum = WaveActiveSum(normal);
                    if (WaveIsFirstLane())
                    {
                        [unroll]
                        for (uint axis = 0; axis < 3u; ++axis)
                        {
                            InterlockedMin(gs_slotBounds[slot * 6u + axis], GuideOrderedUint(low[axis]));
                            InterlockedMax(gs_slotBounds[slot * 6u + 3u + axis], GuideOrderedUint(high[axis]));
                            InterlockedAdd(gs_slotNormal[slot * 3u + axis], normalSum[axis]);
                        }
                    }
                    pending = false;
                }
            }
        }
    }
#endif
    uint waveSlot = 0u;
    if (WaveIsFirstLane())
    {
        InterlockedAdd(gs_waveCounter, 1u, waveSlot);
        if (waveSlot >= GUIDE_MAX_WAVES)
        {
            InterlockedOr(gs_overflow, 1u);
        }
    }
    waveSlot = min(WaveReadLaneFirst(waveSlot), GUIDE_MAX_WAVES - 1u);
    GroupMemoryBarrierWithGroupSync();
    const bool overflow = gs_overflow != 0u;
    slot = overflow ? GUIDE_EMPTY : slot;

#if STOCHASTIC_GUIDE_FAR_FIELD
    // Slots are taken in order, so slot 0 is empty exactly when no pixel of the group is in a large froxel. Uniform over the
    // group (groupshared, after the barrier), so the barriers inside are reached by every thread or none.
#if STOCHASTIC_GUIDE_SKIP_EMPTY_FAR
    const bool groupFar = !overflow && gs_slotCell[0] != GUIDE_EMPTY;
#else
    const bool groupFar = true;
#endif
    [branch]
    if (groupFar)
    {
#if STOCHASTIC_GUIDE_SKIP_EMPTY_FAR
    for (uint word = groupIndex; word < GUIDE_SLOTS * GUIDE_MASK_WORDS; word += 64u)
    {
        gs_nearMask[word] = 0u;
    }
    for (uint term = groupIndex; term < GUIDE_MAX_WAVES * GUIDE_SLOTS * GUIDE_FAR_TERMS; term += 64u)
    {
        gs_far[term] = 0.0f;
    }
    if (groupIndex < GUIDE_MAX_WAVES * GUIDE_SLOTS)
    {
        gs_total[groupIndex] = 0.0f;
    }
    GroupMemoryBarrierWithGroupSync();
#endif
    // ---- The group's walk, 64 lights at a time: each slot's point and spot lights' total incident radiance at its centre,
    // then the split into exact lights (the bitmask) and far ones (summed).
    [loop]
    for (uint k = 0; k < GUIDE_SLOTS && STOCHASTIC_GUIDE_SHARE > 0.0f && !overflow; ++k)
    {
        const uint2 slotRange = gs_slotRange[k];
        if (gs_slotCell[k] == GUIDE_EMPTY)
        {
            break;
        }
        if (slotRange.y > STOCHASTIC_GUIDE_SHARE_MAX_LIGHTS)
        {
            continue; // No share test (and no total) there.
        }
        const GuideSlot slotData = GuideLoadSlot(k);
        StochasticCandidates range;
        range.first = slotRange.x;
        range.count = slotRange.y;
        range.key = 0u;
        float total = 0.0f;
        for (uint j = groupIndex; j < range.count; j += 64u)
        {
            const StochasticHostLight light = StochasticLoadLight(StochasticHostCandidateLight(range.first + j));
            total += StochasticHostLightIsDirectional(light) ? 0.0f : GuideIncident(light, slotData.center);
        }
        total = WaveActiveSum(total);
        if (WaveIsFirstLane())
        {
            gs_total[waveSlot * GUIDE_SLOTS + k] = total;
        }
    }
    GroupMemoryBarrierWithGroupSync();
    [loop]
    for (uint k = 0; k < GUIDE_SLOTS && !overflow; ++k)
    {
        const uint2 slotRange = gs_slotRange[k];
        if (gs_slotCell[k] == GUIDE_EMPTY)
        {
            break;
        }
        if (slotRange.y > GUIDE_MAX_SLOT_LIGHTS)
        {
            continue;
        }
        const GuideSlot slotData = GuideLoadSlot(k);
        StochasticCandidates range;
        range.first = slotRange.x;
        range.count = slotRange.y;
        range.key = 0u;
        float3 g = 0.0f, jacobianDiagonal = 0.0f, jacobianOff = 0.0f;
        float4 farLow = 0.0f, farHigh = 0.0f;
        for (uint j = groupIndex; j < range.count; j += 64u)
        {
            const uint lightIndex = StochasticHostCandidateLight(range.first + j);
            const StochasticHostLight light = StochasticLoadLight(lightIndex);
            const float near = GuideNearWeight(light, slotData);
            if (near > 0.0f)
            {
                InterlockedOr(gs_nearMask[k * GUIDE_MASK_WORDS + (j >> 5u)], 1u << (j & 31u));
            }
            if (near < 1.0f)
            {
                GuideAddFar(light, lightIndex, slotData, 1.0f - near, g, jacobianDiagonal, jacobianOff, farLow, farHigh);
            }
        }
        const float terms[GUIDE_FAR_TERMS] = { g.x, g.y, g.z, jacobianDiagonal.x, jacobianDiagonal.y, jacobianDiagonal.z,
            jacobianOff.x, jacobianOff.y, jacobianOff.z, farLow.x, farLow.y, farLow.z, farLow.w, farHigh.x, farHigh.y, farHigh.z, farHigh.w };
        [unroll]
        for (uint t = 0; t < GUIDE_FAR_TERMS; ++t)
        {
            if (t >= 9u && !mixture)
            {
                break; // The signature's buckets.
            }
            const float sum = WaveActiveSum(terms[t]);
            if (WaveIsFirstLane())
            {
                gs_far[(waveSlot * GUIDE_SLOTS + k) * GUIDE_FAR_TERMS + t] = sum;
            }
        }
    }
    GroupMemoryBarrierWithGroupSync();
    // ---- Finalize: the waves' far terms summed into wave 0's, and each slot's data computed once, so a pixel reads a few values
    // instead of every wave's partial sums.
    {
        const uint waves = min(gs_waveCounter, GUIDE_MAX_WAVES);
        for (uint index = groupIndex; index < GUIDE_SLOTS * GUIDE_FAR_TERMS; index += 64u)
        {
            float sum = gs_far[index];
            for (uint wave = 1; wave < waves; ++wave)
            {
                sum += gs_far[wave * GUIDE_SLOTS * GUIDE_FAR_TERMS + index];
            }
            gs_far[index] = sum;
        }
        if (groupIndex < GUIDE_SLOTS)
        {
            const GuideSlot slotData = GuideLoadSlot(groupIndex);
            gs_slotCenter[groupIndex] = float4(slotData.center, slotData.radius);
            gs_slotNormal4[groupIndex] = float4(slotData.normal, slotData.share ? 1.0f : 0.0f);
        }
        GroupMemoryBarrierWithGroupSync();
        if (groupIndex < GUIDE_SLOTS)
        {
            float total = 0.0f;
            for (uint wave = 0; wave < waves; ++wave)
            {
                total += gs_total[wave * GUIDE_SLOTS + groupIndex];
            }
            gs_total[groupIndex] = total; // Read by GuideLoadFinalSlot only (wave 0's entries, after this barrier).
        }
        GroupMemoryBarrierWithGroupSync();
    }
    } // groupFar
#endif

    // ---- Per pixel.
    float3 diffuse = 0.0f, specular = 0.0f;
    float smoothSpecular = 0.0f; // Demodulated.
    float4 bucketsLow = 0.0f, bucketsHigh = 0.0f;
    // Demodulated as the denoiser demodulates (DenoiseLoadSurface), by the same textures at the same pixel.
    float3 diffuseAlbedo = 1.0f, specularAlbedo = 1.0f;
    if (active)
    {
#if STOCHASTIC_GUIDE_FRAGMENT_ALBEDO
        // The host's albedos equal the DiffuseAlbedo and SpecularAlbedo inputs at this pixel (stochastic.surface).
        StochasticHostSurfaceAlbedo(surface.host, diffuseAlbedo, specularAlbedo);
        diffuseAlbedo = max(diffuseAlbedo, STOCHASTIC_DEMODULATION_FLOOR);
        specularAlbedo = max(specularAlbedo, STOCHASTIC_DEMODULATION_FLOOR);
#else
        diffuseAlbedo = max(StochasticLoadDiffuseAlbedo(pixel), STOCHASTIC_DEMODULATION_FLOOR);
        specularAlbedo = max(StochasticLoadSpecularAlbedo(pixel), STOCHASTIC_DEMODULATION_FLOOR);
#endif
    }
    if (active)
    {
        // Built here, after the group's barriers, so its terms are not held through them.
        const StochasticHostGuideContext context = StochasticHostMakeGuideContext(surface.host);
#if STOCHASTIC_GUIDE_FAR_FIELD
        if (slot != GUIDE_EMPTY)
        {
            const GuideSlot slotData = GuideLoadFinalSlot(slot);
            // Exact lights, in the run's order (deterministic sums), each times its weight.
            const uint words = (lightRange.count + 31u) >> 5u;
            for (uint w = 0; w < words; ++w)
            {
                uint bits = gs_nearMask[slot * GUIDE_MASK_WORDS + w];
                while (bits != 0u)
                {
                    const uint bit = firstbitlow(bits);
                    bits &= bits - 1u;
                    const uint lightIndex = StochasticHostCandidateLight(lightRange.first + w * 32u + bit);
                    const StochasticHostLight light = StochasticLoadLight(lightIndex);
                    const float near = GuideNearWeight(light, slotData);
                    float3 contributionDiffuse, contributionSpecular, incident, toLight;
                    if (StochasticHostEvaluateLightGuide(surface.host, context, light, StochasticHostGuideFast(surface.host, true),
                        contributionDiffuse, contributionSpecular, incident, toLight))
                    {
                        diffuse += near * max(contributionDiffuse, 0.0f);
                        specular += near * max(contributionSpecular, 0.0f);
                        if (mixture)
                        {
                            const float share = near * StochasticDemodulatedLuminance(max(incident, 0.0f));
                            const uint bucket = StochasticSignatureBucket(lightIndex, StochasticHostLightKey(light));
                            bucketsLow += select(bucket == uint4(0u, 1u, 2u, 3u), share, 0.0f);
                            bucketsHigh += select(bucket == uint4(4u, 5u, 6u, 7u), share, 0.0f);
                        }
                    }
                }
            }
            // The far field: the waves' sums, expanded about the centre.
            const uint farBase = slot * GUIDE_FAR_TERMS;
            smoothSpecular = GuideFarLight(surface, context, slotData, surface.position - slotData.center,
                float3(gs_far[farBase], gs_far[farBase + 1u], gs_far[farBase + 2u]),
                float3(gs_far[farBase + 3u], gs_far[farBase + 4u], gs_far[farBase + 5u]),
                float3(gs_far[farBase + 6u], gs_far[farBase + 7u], gs_far[farBase + 8u]), diffuseAlbedo, diffuse);
            if (mixture)
            {
                bucketsLow += float4(gs_far[farBase + 9u], gs_far[farBase + 10u], gs_far[farBase + 11u], gs_far[farBase + 12u]);
                bucketsHigh += float4(gs_far[farBase + 13u], gs_far[farBase + 14u], gs_far[farBase + 15u], gs_far[farBase + 16u]);
            }
        }
        else
        {
            GUIDE_SUM(surface, context, lightRange, mixture, diffuse, specular, bucketsLow, bucketsHigh);
        }
#elif STOCHASTIC_GUIDE_NORMAL
        float3 shadingDiffuse = 0.0f, shadingSpecular = 0.0f;
        if (STOCHASTIC_GUIDE_SHADING_FLOOR > 0.0f)
        {
            float4 unusedLow, unusedHigh;
            StochasticGuideSum(surface, context, lightRange, false, shadingDiffuse, shadingSpecular, unusedLow, unusedHigh, false);
        }
        {
            StochasticSurface geometric = surface;
            const float3 n = StochasticGuideGeometricNormal(pixel, surface.normal);
            geometric.host = StochasticHostSurfaceWithNormal(surface.host, n);
            geometric.normal = n;
            StochasticGuideSum(geometric, StochasticHostMakeGuideContext(geometric.host), lightRange, mixture, diffuse, specular, bucketsLow, bucketsHigh, false);
        }
#else
        GUIDE_SUM(surface, context, lightRange, mixture, diffuse, specular, bucketsLow, bucketsHigh);
#endif
    }

    // ---- The signature: shares of the total, rounded to the nearest 1/255 (the same lights on the same surface give the same
    // signature); per pixel, or averaged over the pixel's 4x4 block (STOCHASTIC_SIGNATURE_LOWRES).
    float4 sharesLow = 0.0f, sharesHigh = 0.0f;
    bool lit = false;
    if (mixture && active)
    {
        const float total = dot(bucketsLow + bucketsHigh, 1.0f);
        lit = total > 0.0f && total < 3.0e38f;
        const float scale = lit ? 1.0f / total : 0.0f;
        sharesLow = bucketsLow * scale;
        sharesHigh = bucketsHigh * scale;
    }
#if STOCHASTIC_SIGNATURE_LOWRES
    if (mixture)
    {
        const uint block = (threadId.y >> 2u) * 2u + (threadId.x >> 2u);
        if (lit)
        {
            const uint4 qLow = uint4(min(floor(saturate(sharesLow) * 255.0f + 0.5f), 255.0f));
            const uint4 qHigh = uint4(min(floor(saturate(sharesHigh) * 255.0f + 0.5f), 255.0f));
            InterlockedAdd(gs_blockShares[block * 4u + 0u], qLow.x | (qLow.y << 16u));
            InterlockedAdd(gs_blockShares[block * 4u + 1u], qLow.z | (qLow.w << 16u));
            InterlockedAdd(gs_blockShares[block * 4u + 2u], qHigh.x | (qHigh.y << 16u));
            InterlockedAdd(gs_blockShares[block * 4u + 3u], qHigh.z | (qHigh.w << 16u));
            InterlockedAdd(gs_blockCount[block], 1u);
        }
        GroupMemoryBarrierWithGroupSync();
        if (all((threadId.xy & 3u) == 0u) && inside)
        {
            const uint count = gs_blockCount[block];
            const uint4 packed = uint4(gs_blockShares[block * 4u], gs_blockShares[block * 4u + 1u], gs_blockShares[block * 4u + 2u],
                gs_blockShares[block * 4u + 3u]);
            const float scale = count > 0u ? 1.0f / (255.0f * float(count)) : 0.0f;
            const float4 low = float4(packed.x & 0xFFFFu, packed.x >> 16u, packed.y & 0xFFFFu, packed.y >> 16u) * scale;
            const float4 high = float4(packed.z & 0xFFFFu, packed.z >> 16u, packed.w & 0xFFFFu, packed.w >> 16u) * scale;
            RWTexture2D<uint2> signature = ResourceDescriptorHeap[STOCHASTIC_GUIDE_SIGNATURE_UAV];
            signature[pixel / STOCHASTIC_SIGNATURE_BLOCK] = count > 0u ? StochasticPackSignature(low, high, 0.5f, 0.5f) : 0u;
        }
    }
#else
    if (mixture && inside)
    {
        RWTexture2D<uint2> signature = ResourceDescriptorHeap[STOCHASTIC_GUIDE_SIGNATURE_UAV];
        signature[pixel] = lit ? StochasticPackSignature(sharesLow, sharesHigh, 0.5f, 0.5f) : 0u;
    }
#endif

    if (!inside)
    {
        return;
    }
    RWTexture2D<float2> guide = ResourceDescriptorHeap[STOCHASTIC_GUIDE_UAV];
    if (!active)
    {
        guide[pixel] = 0.0f;
        return;
    }
    const float2 value = float2(StochasticDemodulatedLuminance(diffuse / diffuseAlbedo),
        StochasticDemodulatedLuminance(specular / specularAlbedo) + smoothSpecular);
    // Finite and non-negative whatever a light record holds.
    guide[pixel] = select(and(value > 0.0f, value < 3.0e38f), value, 0.0f);
}
