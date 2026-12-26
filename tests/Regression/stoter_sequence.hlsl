// Review 2026-12-26 (stoter-F3): StochasticTemporalSequence (StochasticShaders/include/stochasticCommon.hlsli) for
// stoter_StochasticGpu.cpp: one value per pixel of a 64x64 square, at the frame in UintRootConstant1, into the buffer at
// heap index UintRootConstant0.
#define ResourceDescriptorIndex(name) 0u
#define OptionalResourceDescriptorIndex(name) 0u
#include "StochasticShaders/include/stochasticCommon.hlsli"

[numthreads(8, 8, 1)]
void CSMain(uint3 id : SV_DispatchThreadID)
{
    RWStructuredBuffer<float> values = ResourceDescriptorHeap[UintRootConstant0];
    values[id.y * 64u + id.x] = StochasticTemporalSequence(id.xy, UintRootConstant1, 0u);
}
