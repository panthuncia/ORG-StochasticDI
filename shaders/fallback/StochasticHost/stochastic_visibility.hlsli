#ifndef STOCHASTIC_FALLBACK_VISIBILITY_HLSLI
#define STOCHASTIC_FALLBACK_VISIBILITY_HLSLI

// The module's own stochastic.visibility, for a host with nothing better (README.md, "Host functions"): nothing occludes, so the
// lighting is unshadowed. It reads no resource and no root value. A host with one acceleration structure would trace the ray with
// an inline RayQuery that accepts the first hit. Included from StochasticShaders/include/stochasticCommon.hlsli.

bool StochasticHostTraceVisibility(RayDesc ray, float coneSpread)
{
    return true;
}

#endif // STOCHASTIC_FALLBACK_VISIBILITY_HLSLI
