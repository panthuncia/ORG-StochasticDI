#ifndef STOCHASTIC_COMMON_HLSLI
#define STOCHASTIC_COMMON_HLSLI

// What stochastic lighting's kernels share (README.md, BasicRenderer docs/stochastic_lighting.md): the frame, the named
// inputs, random numbers, the primary surface at a pixel (the module rebuilds its position from linear depth; the host
// interprets it), lights' shapes and the shadow ray toward a point on a light's sphere (or a direction in a directional
// light's disc).
//
// The shading convention (Unreal's MegaLights): a light's contribution is its unshadowed contribution
// (StochasticHostEvaluateLight) times the visibility of one ray toward a point drawn uniformly from the solid angle its sphere
// subtends, or from a directional light's disc. Its expected value is that contribution times the visible fraction of the
// emitter, so a lit, unoccluded surface matches the host's unshadowed light exactly.
//
// A kernel defines what it needs of the host before including this:
//   STOCHASTIC_USES_LIGHTS      stochastic.lights      (StochasticHost/stochastic_lights.hlsli)
//   STOCHASTIC_USES_SURFACE     stochastic.surface     (StochasticHost/stochastic_surface.hlsli; implies lights)
//   STOCHASTIC_USES_VISIBILITY  stochastic.visibility  (StochasticHost/stochastic_visibility.hlsli; implies lights)
// With Options::surfaceClasses the guide and selection compile once per class, STOCHASTIC_SURFACE_CLASS 1 up; the host's
// StochasticHostSurfaceClass gives each pixel's, and its surface sees the define and may compile one just large enough. The guide defines STOCHASTIC_SURFACE_GUIDES before including this: its surface only
// guides, so the host may give it a smaller one than selection's.

#include "ORGModuleServices/Modules/orgModuleAbi.hlsli"
#include "StochasticShaders/RootConstants/stochasticLightingRootConstants.h"

#define STOCHASTIC_PI 3.1415926538
// A light with no source radius is still a sphere this size (1 cm).
#define STOCHASTIC_MIN_SOURCE_RADIUS 0.01f
// How far a directional light's shadow ray looks.
#define STOCHASTIC_DIRECTIONAL_RAY_LENGTH 100000.0f
// Linear depth where there is no surface.
#define STOCHASTIC_NO_DEPTH 0x7F7FFFFFu

float StochasticLuminance(float3 value)
{
    return dot(value, float3(0.2126f, 0.7152f, 0.0722f));
}

uint StochasticHash(uint value)
{
    const uint state = value * 747796405u + 2891336453u;
    const uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

struct StochasticRng
{
    uint state;
};

// A stream of uniform numbers, different for every pixel, frame and stream.
StochasticRng StochasticRngCreate(uint2 pixel, uint frame, uint stream)
{
    StochasticRng rng;
    rng.state = StochasticHash(pixel.x ^ StochasticHash(pixel.y ^ StochasticHash(frame * 0x9E3779B9u + stream)));
    return rng;
}

float StochasticRngNext(inout StochasticRng rng)
{
    rng.state = rng.state * 747796405u + 2891336453u;
    uint word = ((rng.state >> ((rng.state >> 28u) + 4u)) ^ rng.state) * 277803737u;
    word = (word >> 22u) ^ word;
    return float(word >> 8u) * (1.0f / 16777216.0f);
}

float2 StochasticRngNext2(inout StochasticRng rng)
{
    const float x = StochasticRngNext(rng);
    return float2(x, StochasticRngNext(rng));
}

// One number per pixel, frame and dimension (0 to 3): a hashed per-pixel offset advanced each frame by the dimension's own irrational
// step (a Weyl sequence). Every pixel's sequence is equidistributed over time, and so is any pair of its dimensions: with one step
// for all, two dimensions would keep a fixed distance, and a choice made with one would limit what the other can pick. So an
// estimator driven by it stays unbiased per pixel, and it is low-discrepancy in time, which the temporal accumulation likes; in
// space it is white. It stands in for
// spatiotemporal blue noise (STBN) textures. (Interleaved gradient noise with a per-frame shift was tried first: its 64-frame
// cycle is not equidistributed at a fixed pixel, and each pixel converged to a biased value.) The sum is a 32-bit fixed-point
// fraction, which wraps exactly: in floats it would lose the offset's bits as the frame number grows.
// The steps, as 32-bit fractions: (sqrt(5) - 1) / 2, (sqrt(13) - 3) / 2, sqrt(10) / 2 - 1, (sqrt(21) - 3) / 2. Quadratic irrationals
// (no long gaps in any one), and with 1 linearly independent over the rationals (no fixed relation between any two).
static const uint STOCHASTIC_SEQUENCE_STEPS[4] = { 0x9E3779B9u, 0x4D82B447u, 0x94C583ADu, 0xCA91D723u };
float StochasticTemporalSequence(uint2 pixel, uint frame, uint dimension)
{
    const uint offset = StochasticHash(pixel.x ^ StochasticHash(pixel.y ^ StochasticHash(dimension * 0x632BE5ABu)));
    return float((offset + frame * STOCHASTIC_SEQUENCE_STEPS[dimension & 3u]) >> 8u) * (1.0f / 16777216.0f);
}

// ---- The named inputs (stochastic::in, StochasticLighting.h).

float StochasticLoadLinearDepth(uint2 pixel)
{
    Texture2D<float> depth = ResourceDescriptorHeap[ResourceDescriptorIndex(StochasticIn::LinearDepth)];
    return depth[pixel];
}

float2 StochasticLoadMotion(uint2 pixel)
{
    Texture2D<float2> motion = ResourceDescriptorHeap[ResourceDescriptorIndex(StochasticIn::Motion)];
    return motion[pixel];
}

float4 StochasticLoadNormalRoughness(uint2 pixel)
{
    Texture2D<float4> normalRoughness = ResourceDescriptorHeap[ResourceDescriptorIndex(StochasticIn::NormalRoughness)];
    return normalRoughness[pixel];
}

float3 StochasticLoadDiffuseAlbedo(uint2 pixel)
{
    Texture2D<float4> albedo = ResourceDescriptorHeap[ResourceDescriptorIndex(StochasticIn::DiffuseAlbedo)];
    return albedo[pixel].rgb;
}

float3 StochasticLoadSpecularAlbedo(uint2 pixel)
{
    Texture2D<float4> albedo = ResourceDescriptorHeap[ResourceDescriptorIndex(StochasticIn::SpecularAlbedo)];
    const float3 encoded = albedo[pixel].rgb; // square-root encoded (StochasticLighting.h, in::SpecularAlbedo)
    return encoded * encoded;
}

// ---- The frame's camera.

// The view-space position at a pixel and linear depth (the pixel's centre, unjittered: the jitter moves it by a fraction of a
// pixel).
float3 StochasticViewPosition(float2 pixel, float linearZ, float2 resolution, OrgCamera camera)
{
    float2 uv = (pixel + 0.5f) / resolution;
    uv.y = 1.0f - uv.y;
    const float2 ndc = uv * 2.0f - 1.0f;
    return float3(ndc.x * camera.projectionInverse[0][0], ndc.y * camera.projectionInverse[1][1], -1.0f) * linearZ;
}

// The angular size of one pixel, from the focal length of the projection: the visibility ray's cone spread.
float StochasticPixelConeSpread(OrgCamera camera, float screenHeight)
{
    return 2.0f / max(abs(camera.projection[1][1]) * screenHeight, 1e-3f);
}

// ---- Lights' shapes (stochastic.lights's StochasticHostLightShape) and the shadow rays toward them.

#define STOCHASTIC_LIGHT_POINT 0u        // a sphere of sourceRadius at position (a spot light too: its cone is in its contribution)
#define STOCHASTIC_LIGHT_DIRECTIONAL 1u  // a disc of halfAngle radians around direction, seen from everywhere

struct StochasticLightShape
{
    uint kind;
    float3 position;
    float3 direction;  // unit, toward the light (directional)
    float sourceRadius;
    float halfAngle;   // radians (directional)
};

// A light's candidates at a pixel: positions first .. first + count - 1 of the host's candidate list (StochasticHostCandidateLight).
// Pixels whose key is the same read the same list (the guide groups them).
struct StochasticCandidates
{
    uint first;
    uint count;
    uint key;
};

void StochasticBuildOrthonormalBasis(float3 direction, out float3 tangent, out float3 bitangent)
{
    // Duff et al., "Building an Orthonormal Basis, Revisited".
    const float signZ = direction.z >= 0.0f ? 1.0f : -1.0f;
    const float a = -1.0f / (signZ + direction.z);
    const float b = direction.x * direction.y * a;
    tangent = float3(1.0f + signZ * direction.x * direction.x * a, signZ * b, -signZ * direction.x);
    bitangent = float3(b, signZ + direction.y * direction.y * a, -direction.y);
}

// A direction drawn uniformly from the cone around axis whose half angle has 1 - cos = coneOneMinusCos, from two uniform
// numbers in [0, 1).
float3 StochasticSampleConeCap(float3 axis, float coneOneMinusCos, float2 u)
{
    const float oneMinusCos = u.x * coneOneMinusCos;
    const float sinTheta = sqrt(oneMinusCos * (2.0f - oneMinusCos));
    const float phi = 2.0f * STOCHASTIC_PI * u.y;
    float3 tangent;
    float3 bitangent;
    StochasticBuildOrthonormalBasis(axis, tangent, bitangent);
    return normalize(axis * (1.0f - oneMinusCos) + (tangent * cos(phi) + bitangent * sin(phi)) * sinTheta);
}

// The same from the half angle.
float3 StochasticSampleConeDirection(float3 axis, float halfAngleRadians, float2 u)
{
    // 1 - cos(theta) through the half-angle identity. Directly, a sun-sized cone would lose most of its precision to the
    // distance between 1 and cos(theta).
    const float sinHalf = sin(0.5f * halfAngleRadians);
    return StochasticSampleConeCap(axis, 2.0f * sinHalf * sinHalf, u);
}

float StochasticLightSphereRadius(StochasticLightShape shape)
{
    return max(shape.sourceRadius, STOCHASTIC_MIN_SOURCE_RADIUS);
}

// The shadow ray from an origin already offset off its surface toward the point on the light's sphere that u picks (uniform
// over the solid angle the sphere subtends), or out of the scene in the direction u picks in a directional light's disc. False
// when no ray is needed because the point is visible by construction (the origin is inside the emitter, or right against it).
// Visibility gradients re-trace last frame's sample this way (docs/stochastic_lighting.md "Visibility gradients").
bool StochasticLightShadowRayFrom(StochasticLightShape shape, float3 origin, float2 u, out RayDesc ray)
{
    ray.Origin = origin;
    ray.TMin = 0.0f;
    if (shape.kind == STOCHASTIC_LIGHT_DIRECTIONAL)
    {
        // A direction in the light's disc, the same u domain as a sphere's, so quadrant masks apply. The disc is the same at
        // every pixel, which makes a tile's mask a good guide to its penumbrae.
        ray.Direction = StochasticSampleConeDirection(shape.direction, shape.halfAngle, u);
        ray.TMax = STOCHASTIC_DIRECTIONAL_RAY_LENGTH;
        return true;
    }
    const float3 toCenter = shape.position - ray.Origin;
    const float distanceSquared = dot(toCenter, toCenter);
    const float radius = StochasticLightSphereRadius(shape);
    ray.Direction = float3(0.0f, 0.0f, 1.0f);
    ray.TMax = 0.0f;
    if (distanceSquared <= radius * radius)
    {
        return false; // Inside the emitter.
    }
    const float distance = sqrt(distanceSquared);
    const float3 axis = toCenter / distance;
    // 1 - cos of the cone from its sine. asin is only accurate to an absolute error, which widens the cone of a small or
    // distant light by several percent.
    const float sinCone = saturate(radius / distance);
    const float coneOneMinusCos = sinCone * sinCone / (1.0f + sqrt(1.0f - sinCone * sinCone));
    ray.Direction = StochasticSampleConeCap(axis, coneOneMinusCos, u);
    // Where the ray meets the sphere's near side. A grazing direction can just miss it by rounding; it ends at the closest
    // approach instead.
    const float along = dot(ray.Direction, toCenter);
    const float hitDistance = along - sqrt(max(along * along - (distanceSquared - radius * radius), 0.0f));
    // Short of the emitter, so geometry the light sits on or in (its fixture) does not hide it.
    const float endBias = max(0.01f, hitDistance * 1e-3f);
    ray.TMax = max(hitDistance - endBias, 0.0f);
    return ray.TMax > 0.0f;
}

// A shadow ray's origin: off the surface by about a pixel at its distance, since the host's visibility structure can be
// coarser than the surface the ray starts from.
float3 StochasticShadowRayOrigin(float3 position, float3 normal, float distanceToCamera)
{
    return position + normal * max(0.05f, distanceToCamera * 2e-3f);
}

// ---- Guiding helpers (docs/stochastic_lighting.md "Guiding").

// A visible-list entry: light index (20 bits), the light's key (StochasticHostLightKey: a reused index is not the same light),
// and which quadrants of the emitter's sampling domain a ray reached.
#define STOCHASTIC_ENTRY_INDEX_MASK 0xFFFFFu
uint StochasticPackEntry(uint lightIndex, uint key, uint quadrants)
{
    return (lightIndex & STOCHASTIC_ENTRY_INDEX_MASK) | ((key & 0xFFu) << 20u) | ((quadrants & 0xFu) << 28u);
}

// Picks a quadrant of the emitter's [0,1)^2 sampling domain, favouring those the visible list says rays reached, and remaps u
// into it. Unreached quadrants keep STOCHASTIC_QUADRANT_FLOOR of a reached one's weight, so one that becomes visible is still
// found. Returns the density correction 1 / (4 p(quadrant)) the estimate is scaled by.
#define STOCHASTIC_QUADRANT_FLOOR 0.15f
float StochasticSampleQuadrant(uint quadrants, inout float2 u, out uint quadrant)
{
    float weights[4];
    float total = 0.0f;
    [unroll]
    for (uint q = 0; q < 4u; ++q)
    {
        weights[q] = (quadrants & (1u << q)) != 0u ? 1.0f : STOCHASTIC_QUADRANT_FLOOR;
        total += weights[q];
    }
    // u.x picks the quadrant and is warped back to [0, 1) within it; the quadrant's other axis comes from u.y.
    float target = u.x * total;
    quadrant = 3u;
    [unroll]
    for (uint q = 0; q < 3u; ++q)
    {
        if (target < weights[q])
        {
            quadrant = q;
            break;
        }
        target -= weights[q];
    }
    const float local = saturate(target / weights[quadrant]);
    u = float2((float(quadrant & 1u) + min(local, 0.99999994f)) * 0.5f, (float(quadrant >> 1u) + u.y) * 0.5f);
    const float probability = weights[quadrant] / total;
    return 0.25f / probability;
}

uint StochasticQuadrantOf(float2 u)
{
    return (u.x >= 0.5f ? 1u : 0u) | (u.y >= 0.5f ? 2u : 0u);
}

// ---- The host's interfaces.

#if defined(STOCHASTIC_USES_SURFACE) || defined(STOCHASTIC_USES_VISIBILITY)
#ifndef STOCHASTIC_USES_LIGHTS
#define STOCHASTIC_USES_LIGHTS 1
#endif
#endif

#ifdef STOCHASTIC_USES_LIGHTS
#include "StochasticHost/stochastic_lights.hlsli"

StochasticHostLight StochasticLoadLight(uint lightIndex)
{
    return StochasticHostLoadLight(lightIndex);
}
#endif

#ifdef STOCHASTIC_USES_SURFACE
#include "StochasticHost/stochastic_surface.hlsli"

struct StochasticSurface
{
    StochasticHostSurface host;
    float3 position;      // world space
    float3 normal;        // the shading normal, world space, unit
    float viewZ;          // view-space z (negative in front of the camera)
    float distanceToCamera;
};

// The primary surface at a pixel: the module rebuilds its position from the linear depth, the host what it is. False for
// background pixels.
bool StochasticLoadSurface(uint2 pixel, out StochasticSurface surface)
{
    surface = (StochasticSurface)0;
    const float linearZ = StochasticLoadLinearDepth(pixel);
    if (asuint(linearZ) == STOCHASTIC_NO_DEPTH)
    {
        return false;
    }
    const StochasticFrameConstants frame = StochasticFrame();
    const float3 positionVS = StochasticViewPosition(float2(pixel), linearZ, float2(frame.screenWidth, frame.screenHeight), frame.camera);
    const float3 positionWS = mul(float4(positionVS, 1.0f), frame.camera.viewInverse).xyz;
    const float3 viewDirWS = mul(float4(normalize(-positionVS), 0.0f), frame.camera.viewInverse).xyz;
    if (!StochasticHostLoadSurface(pixel, positionVS, positionWS, viewDirWS, surface.host))
    {
        return false;
    }
    surface.position = positionWS;
    surface.normal = StochasticHostSurfaceNormal(surface.host);
    surface.viewZ = positionVS.z;
    surface.distanceToCamera = length(positionVS);
    return true;
}

#if defined(STOCHASTIC_SURFACE_CLASS)
// The class of a pixel, from 1: the host's, or the last that runs this frame (STOCHASTIC_FLAG_CLASSES_SHIFT) for a higher one.
// Selection splits by pixel, the guide by 8x8 group, which takes its highest pixel's class.
uint StochasticPixelSurfaceClass(bool inBounds, uint2 pixel, uint flags)
{
    if (!inBounds)
    {
        return 1u;
    }
    const uint running = max((flags >> STOCHASTIC_FLAG_CLASSES_SHIFT) & STOCHASTIC_FLAG_CLASSES_MASK, 1u);
    return clamp(StochasticHostSurfaceClass(pixel), 1u, running);
}
#endif

// A light's contribution at the surface without shadowing. False where the light does not reach; the contribution is then zero.
bool StochasticEvaluateLightUnshadowed(StochasticHostLight light, StochasticSurface surface, out float3 diffuse, out float3 specular)
{
    return StochasticHostEvaluateLight(surface.host, light, diffuse, specular);
}

// A light's selection importance: the log-compressed luminance of a stand-in for its contribution (the host's), so one bright
// light does not take every sample after tone mapping. 0 where it cannot contribute. Only the probability of choosing the light
// uses it; the chosen sample is shaded with the full contribution, so the estimate stays unbiased as long as this is positive
// wherever the contribution is.
float StochasticCheapImportance(StochasticHostLight light, StochasticSurface surface)
{
    float value;
    if (!StochasticHostLightImportance(surface.host, light, value))
    {
        return 0.0f;
    }
    return log2(1.0f + max(value, 1e-6f));
}

// The surface's candidate lights.
StochasticCandidates StochasticLoadCandidates(uint2 pixel, StochasticSurface surface)
{
    return StochasticHostCandidates(pixel, surface.viewZ);
}

// The shadow ray toward the point on the light's sphere that u picks, or out of the scene in the direction u picks in a
// directional light's disc. False when no ray is needed (StochasticLightShadowRayFrom).
bool StochasticLightShadowRay(StochasticHostLight light, StochasticSurface surface, float2 u, out RayDesc ray)
{
    const bool needed = StochasticLightShadowRayFrom(StochasticHostLightShape(light),
        StochasticShadowRayOrigin(surface.position, surface.normal, surface.distanceToCamera), u, ray);
    // A light behind the surface (one that transmits it) starts its ray on the far side, as stochasticTrace.hlsl does.
    if (needed && dot(surface.normal, ray.Direction) < 0.0f)
    {
        StochasticLightShadowRayFrom(StochasticHostLightShape(light),
            StochasticShadowRayOrigin(surface.position, -surface.normal, surface.distanceToCamera), u, ray);
    }
    return needed;
}
#endif

#ifdef STOCHASTIC_USES_VISIBILITY
#include "StochasticHost/stochastic_visibility.hlsli"

// Whether one shadow ray reaches the light. 1 visible, 0 occluded.
float StochasticTraceShadowRay(RayDesc ray)
{
    const StochasticFrameConstants frame = StochasticFrame();
    return StochasticHostTraceVisibility(ray, StochasticPixelConeSpread(frame.camera, float(frame.screenHeight))) ? 1.0f : 0.0f;
}
#endif

#if defined(STOCHASTIC_USES_SURFACE) && defined(STOCHASTIC_USES_VISIBILITY)
// Whether one ray from the surface reaches the point on the light's sphere that u picks. 1 visible, 0 occluded.
float StochasticLightVisibility(StochasticHostLight light, StochasticSurface surface, float2 u)
{
    RayDesc ray;
    if (!StochasticLightShadowRay(light, surface, u, ray))
    {
        return 1.0f;
    }
    return StochasticTraceShadowRay(ray);
}
#endif

#endif // STOCHASTIC_COMMON_HLSLI
