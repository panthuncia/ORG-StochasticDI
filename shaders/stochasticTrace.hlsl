// Stochastic lighting's estimator, kernel 2 of 3: the shadow rays (docs/stochastic_lighting.md "Kernel split"). Selection
// (stochasticSelect.hlsl) appended every ray that needs tracing to a compacted list; one thread here traces one of them and,
// when it reaches its light, sets its slot's bit in the sampled pixel's word for shading (stochasticShade.hlsl). The ray's
// origin is rebuilt from the surface history (linear depth and normal), as selection built it from the same surface.
#define STOCHASTIC_USES_VISIBILITY 1
#include "StochasticShaders/include/stochasticCommon.hlsli"
#include "StochasticShaders/include/stochasticSplit.hlsli"
#include "ORGModuleServices/Modules/orgDispatch.hlsli"

// The trace's indirect arguments from the rays selection appended, and the count the trace reads. The counter itself is
// cleared by an upload before selection runs.
[numthreads(1, 1, 1)]
void StochasticTraceArgsCS()
{
    RWStructuredBuffer<uint> rayCounter = ResourceDescriptorHeap[STOCHASTIC_RAY_COUNTER_UAV];
    RWStructuredBuffer<uint> arguments = ResourceDescriptorHeap[STOCHASTIC_RAY_ARGS_UAV];
    const uint count = min(rayCounter[0], STOCHASTIC_RAY_CAPACITY);
    rayCounter[1] = count;
    const uint3 groups = OrgDispatchGroups((count + STOCHASTIC_TRACE_GROUP_SIZE - 1u) / STOCHASTIC_TRACE_GROUP_SIZE);
    arguments[0] = groups.x;
    arguments[1] = groups.y;
    arguments[2] = groups.z;
}

// Visibility gradients (STOCHASTIC_FLAG_GRADIENT; stochasticLightingRootConstants.h, docs/stochastic_lighting.md "Visibility
// gradients"): one thread per cell re-traces the sample selection recorded there last frame, from the same origin and the same
// point of the emitter's [0,1)^2 domain, toward the light where it is now (the light alive: its key unchanged). A change of
// visibility, weighted by the light's share of that pixel's unshadowed light, goes to the cell the origin projects to this
// frame (the largest wins). Dispatched after the estimator's rays, only with STOCHASTIC_FLAG_GRADIENT_VALID; it writes nothing
// the estimate reads.
[numthreads(STOCHASTIC_TRACE_GROUP_SIZE, 1, 1)]
void StochasticTraceGradientCS(uint3 id : SV_DispatchThreadID)
{
    const StochasticFrameConstants frame = StochasticFrame();
    const uint downsample = STOCHASTIC_DOWNSAMPLE_FACTOR > 1u ? 2u : 1u;
    const uint2 screen = uint2(frame.screenWidth, frame.screenHeight);
    const uint2 blocks = (screen + downsample - 1u) / downsample;
    const uint2 cells = StochasticGradientCells(blocks);
    if (id.x >= cells.x * cells.y)
    {
        return;
    }
    RWStructuredBuffer<uint> gradientBuffer = ResourceDescriptorHeap[STOCHASTIC_GRADIENT_UAV];
    const uint capacity = StochasticGradientCapacity(blocks);
    const uint base = StochasticGradientRecordBase(capacity, (STOCHASTIC_FRAME & 1u) ^ 1u, id.x);
    const float share = asfloat(gradientBuffer[base + 6u]);
    const uint meta = gradientBuffer[base + 0u];
    if (!(share > 0.0f) || (meta & STOCHASTIC_GRADIENT_COMPLETE) == 0u)
    {
        return;
    }
    const uint lightIndex = meta & STOCHASTIC_ENTRY_INDEX_MASK;
    const StochasticHostLight light = StochasticLoadLight(lightIndex);
    if (((meta >> 20u) & 0xFFu) != (StochasticHostLightKey(light) & 0xFFu) || !StochasticHostLightCastsShadow(light))
    {
        return; // Gone, or no longer shadowed: nothing to compare.
    }
    const float3 origin = float3(asfloat(gradientBuffer[base + 3u]), asfloat(gradientBuffer[base + 4u]), asfloat(gradientBuffer[base + 5u]));
    const float2 u = float2(asfloat(gradientBuffer[base + 1u]), asfloat(gradientBuffer[base + 2u]));
    RayDesc ray;
    if (!StochasticLightShadowRayFrom(StochasticHostLightShape(light), origin, u, ray))
    {
        return; // Inside or against the emitter now.
    }
    const float visibleNow = StochasticTraceShadowRay(ray);
    const float visibleThen = (meta & STOCHASTIC_GRADIENT_VISIBLE) != 0u ? 1.0f : 0.0f;
    const float change = (visibleNow - visibleThen) * share;
    // Where the origin is this frame (the camera may have moved): its cell takes the gradient, and counts the record whether
    // or not it changed (the signed mean's denominator).
    const float4 clip = mul(float4(origin, 1.0f), frame.camera.viewProjection);
    if (!(clip.w > 0.0f))
    {
        return;
    }
    const float2 ndc = clip.xy / clip.w;
    const float2 position = float2(ndc.x * 0.5f + 0.5f, 0.5f - ndc.y * 0.5f) * float2(screen);
    if (any(position < 0.0f) || any(position >= float2(screen)))
    {
        return;
    }
    const uint2 cell = min(uint2(position) / downsample / STOCHASTIC_GRADIENT_CELL, cells - 1u);
    const uint raw = StochasticGradientRawIndex(capacity, cell.y * cells.x + cell.x);
    if (change != 0.0f)
    {
        // Non-negative floats order as their bits.
        InterlockedMax(gradientBuffer[raw], asuint(abs(change)));
        InterlockedAdd(gradientBuffer[raw + 1u], uint(int(round(change * STOCHASTIC_GRADIENT_FIXED))));
    }
    InterlockedAdd(gradientBuffer[raw + 2u], 1u);
}

[numthreads(STOCHASTIC_TRACE_GROUP_SIZE, 1, 1)]
void StochasticTraceCS(uint3 id : SV_DispatchThreadID)
{
    RWStructuredBuffer<uint> rayCounter = ResourceDescriptorHeap[STOCHASTIC_RAY_COUNTER_UAV];
    const uint rayIndex = OrgDispatchLinearThread(id.xy, STOCHASTIC_TRACE_GROUP_SIZE);
    if (rayIndex >= rayCounter[1])
    {
        return;
    }
    RWStructuredBuffer<uint3> rays = ResourceDescriptorHeap[STOCHASTIC_RAYS_UAV];
    const uint3 entry = rays[rayIndex];
    const uint2 pixel = StochasticRayPixel(entry.x);
    const uint slot = StochasticRaySlot(entry.x);

    const StochasticFrameConstants frame = StochasticFrame();
    const float2 resolution = float2(frame.screenWidth, frame.screenHeight);
    RWTexture2D<uint2> history = ResourceDescriptorHeap[STOCHASTIC_SURFACE_HISTORY_UAV];
    const uint2 surface = history[pixel];
    // The surface's position as StochasticLoadSurface rebuilds it, and the origin StochasticLightShadowRay offsets from it.
    const float3 positionVS = StochasticViewPosition(float2(pixel), asfloat(surface.x), resolution, frame.camera);
    const float3 positionWS = mul(float4(positionVS, 1.0f), frame.camera.viewInverse).xyz;
    const float3 normal = StochasticUnpackNormal(surface.y);

    RayDesc ray;
    ray.Direction = StochasticUnpackNormal(entry.y);
    // A light behind the surface (one that transmits it, which alone gives it importance) is traced from the far side.
    ray.Origin = StochasticShadowRayOrigin(positionWS, dot(normal, ray.Direction) < 0.0f ? -normal : normal, length(positionVS));
    ray.TMin = 0.0f;
    ray.TMax = asfloat(entry.z);
    if (StochasticTraceShadowRay(ray) > 0.0f)
    {
        const uint downsample = STOCHASTIC_DOWNSAMPLE_FACTOR > 1u ? 2u : 1u;
        const uint blocksX = (frame.screenWidth + downsample - 1u) / downsample;
        const uint2 block = pixel / downsample;
        RWStructuredBuffer<uint> pixelWords = ResourceDescriptorHeap[STOCHASTIC_PIXEL_WORDS_UAV];
        InterlockedOr(pixelWords[block.y * blocksX + block.x], 1u << slot);
    }
}
