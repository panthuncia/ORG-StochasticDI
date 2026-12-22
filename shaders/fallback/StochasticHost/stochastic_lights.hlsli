#ifndef STOCHASTIC_FALLBACK_LIGHTS_HLSLI
#define STOCHASTIC_FALLBACK_LIGHTS_HLSLI

// The module's own stochastic.lights, for a host with nothing better (README.md, "Host functions"): one directional sun, light
// index 0, and no local lights. It reads no resource. The sun is compiled in: the three defines below set it. Included from
// StochasticShaders/include/stochasticCommon.hlsli, after the module's own definitions.

// Unit, from the scene toward the sun.
#ifndef STOCHASTIC_FALLBACK_SUN_DIRECTION
#define STOCHASTIC_FALLBACK_SUN_DIRECTION float3(0.48f, 0.80f, 0.36f)
#endif
// The irradiance the sun brings to a surface that faces it, in the units the host's lighting is in.
#ifndef STOCHASTIC_FALLBACK_SUN_IRRADIANCE
#define STOCHASTIC_FALLBACK_SUN_IRRADIANCE float3(3.0f, 2.9f, 2.7f)
#endif
// The angular radius of the sun's disc, in radians: about the real sun's.
#ifndef STOCHASTIC_FALLBACK_SUN_HALF_ANGLE
#define STOCHASTIC_FALLBACK_SUN_HALF_ANGLE 0.0047f
#endif

struct StochasticHostLight
{
    float3 toLight;    // unit, toward the light
    float3 irradiance; // on a surface that faces it
    float halfAngle;   // radians
};

StochasticHostLight StochasticHostLoadLight(uint lightIndex)
{
    StochasticHostLight light;
    light.toLight = normalize(STOCHASTIC_FALLBACK_SUN_DIRECTION);
    light.irradiance = STOCHASTIC_FALLBACK_SUN_IRRADIANCE;
    light.halfAngle = STOCHASTIC_FALLBACK_SUN_HALF_ANGLE;
    return light;
}

// Index 0 never goes to another light.
uint StochasticHostLightKey(StochasticHostLight light)
{
    return 0u;
}

bool StochasticHostLightIsDirectional(StochasticHostLight light)
{
    return true;
}

// True, so the module still draws and traces rays: with the fallback visibility every one of them reaches the sun.
bool StochasticHostLightCastsShadow(StochasticHostLight light)
{
    return true;
}

StochasticLightShape StochasticHostLightShape(StochasticHostLight light)
{
    StochasticLightShape shape = (StochasticLightShape)0;
    shape.kind = STOCHASTIC_LIGHT_DIRECTIONAL;
    shape.direction = light.toLight;
    shape.halfAngle = light.halfAngle;
    return shape;
}

float3 StochasticHostIncidentRadiance(StochasticHostLight light, float3 position)
{
    return light.irradiance;
}

// Only point and spot lights are asked for this, and there are none: the sun does not weaken with distance.
void StochasticHostLightFalloff(StochasticHostLight light, float3 unitToLight, float distanceSquared, out float3 intensity, out float falloff,
    out float falloffDerivative)
{
    intensity = light.irradiance;
    falloff = 1.0f;
    falloffDerivative = 0.0f;
}

// Every pixel has the same candidates, the sun alone, so every pixel has the same key.
StochasticCandidates StochasticHostCandidates(uint2 pixel, float viewZ)
{
    StochasticCandidates candidates;
    candidates.first = 0u;
    candidates.count = 1u;
    candidates.key = 0u;
    return candidates;
}

uint StochasticHostCandidateLight(uint position)
{
    return 0u;
}

uint StochasticHostDirectionalScanCount()
{
    return 1u;
}

bool StochasticHostDirectionalScan(uint i, out uint lightIndex)
{
    lightIndex = 0u;
    return true;
}

#endif // STOCHASTIC_FALLBACK_LIGHTS_HLSLI
