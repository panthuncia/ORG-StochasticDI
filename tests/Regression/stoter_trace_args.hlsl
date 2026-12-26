// Review 2026-12-26 (stoter-F2): StochasticShaders/stochasticTrace.hlsl for stoter_StochasticGpu.cpp, which renames
// StochasticTraceArgsCS to CSMain on the command line. That entry names no resource slot; the others' names compile to slot 0.
#define ResourceDescriptorIndex(name) 0u
#define OptionalResourceDescriptorIndex(name) 0u
#include "StochasticShaders/stochasticTrace.hlsl"
