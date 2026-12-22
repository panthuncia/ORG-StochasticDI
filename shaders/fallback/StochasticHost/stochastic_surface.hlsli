#ifndef STOCHASTIC_FALLBACK_SURFACE_HLSLI
#define STOCHASTIC_FALLBACK_SURFACE_HLSLI

// The module's own stochastic.surface, for a host with nothing better (README.md, "Host functions"): a Lambert surface with no
// specular reflection. It reads only the module's own inputs (StochasticIn::NormalRoughness, DiffuseAlbedo and SpecularAlbedo),
// which the host declares on the surface's passes with Options::declareSurface. Included from
// StochasticShaders/include/stochasticCommon.hlsli, after StochasticHost/stochastic_lights.hlsli.

// The guide divides by it (stochasticGuide.hlsl).
#ifndef PI
#define PI STOCHASTIC_PI
#endif

struct StochasticHostSurface
{
    float3 position;       // world space
    float3 normal;         // world space, unit
    float3 diffuseAlbedo;
    float3 specularAlbedo; // only what the denoiser demodulates by: nothing reflects specularly here
};

bool StochasticHostLoadSurface(uint2 pixel, float3 positionVS, float3 positionWS, float3 viewDirWS, out StochasticHostSurface surface)
{
    const float3 normal = StochasticLoadNormalRoughness(pixel).xyz;
    const float lengthSquared = dot(normal, normal);
    surface.position = positionWS;
    // A pixel whose normal was never written faces the camera.
    surface.normal = lengthSquared > 1e-8f ? normal / sqrt(lengthSquared) : viewDirWS;
    surface.diffuseAlbedo = StochasticLoadDiffuseAlbedo(pixel);
    surface.specularAlbedo = StochasticLoadSpecularAlbedo(pixel);
    return true;
}

// There is one kind of surface, so with Options::surfaceClasses every pixel is the simple class's.
bool StochasticHostSurfaceComplex(uint2 pixel)
{
    return false;
}

bool StochasticHostSurfaceWide(uint2 pixel)
{
    return false;
}

float3 StochasticHostSurfaceNormal(StochasticHostSurface surface)
{
    return surface.normal;
}

void StochasticHostSurfaceAlbedo(StochasticHostSurface surface, out float3 diffuse, out float3 specular)
{
    diffuse = surface.diffuseAlbedo;
    specular = surface.specularAlbedo;
}

StochasticHostSurface StochasticHostSurfaceWithNormal(StochasticHostSurface surface, float3 normal)
{
    StochasticHostSurface result = surface;
    result.normal = normal;
    return result;
}

// Lambert: albedo / pi times the irradiance the light brings at the surface's angle to it.
float3 StochasticFallbackLambert(StochasticHostSurface surface, float3 toLight, float3 irradiance)
{
    return surface.diffuseAlbedo * (1.0f / STOCHASTIC_PI) * irradiance * saturate(dot(surface.normal, toLight));
}

bool StochasticHostEvaluateLight(StochasticHostSurface surface, StochasticHostLight light, out float3 diffuse, out float3 specular)
{
    diffuse = StochasticFallbackLambert(surface, light.toLight, light.irradiance);
    specular = 0.0f;
    return true;
}

// The contribution is cheap enough to be its own importance.
bool StochasticHostLightImportance(StochasticHostSurface surface, StochasticHostLight light, out float value)
{
    value = StochasticLuminance(StochasticFallbackLambert(surface, light.toLight, light.irradiance));
    return value > 0.0f;
}

// The guide's term is the contribution itself, so it needs nothing built per pixel and has no faster form.
struct StochasticHostGuideContext
{
    uint unused;
};

StochasticHostGuideContext StochasticHostMakeGuideContext(StochasticHostSurface surface)
{
    return (StochasticHostGuideContext)0;
}

bool StochasticHostGuideFast(StochasticHostSurface surface, bool farField)
{
    return false;
}

bool StochasticHostEvaluateLightGuide(StochasticHostSurface surface, StochasticHostGuideContext context, StochasticHostLight light, bool fast,
    out float3 diffuse, out float3 specular, out float3 incident, out float3 toLight)
{
    incident = light.irradiance;
    toLight = light.toLight;
    return StochasticHostEvaluateLight(surface, light, diffuse, specular);
}

void StochasticHostEvaluateDirectionalGuide(StochasticHostSurface surface, StochasticHostGuideContext context, float3 toLight, float radiance,
    bool fast, out float3 diffuse, out float3 specular)
{
    diffuse = StochasticFallbackLambert(surface, toLight, radiance.xxx);
    specular = 0.0f;
}

#endif // STOCHASTIC_FALLBACK_SURFACE_HLSLI
