#pragma once

#include <array>
#include <cstdint>
#include <memory>

#include "Resources/Buffers/Buffer.h"
#include "Resources/PixelBuffer.h"

#include <ORGStochasticDI/RootConstants/stochasticLightingRootConstants.h>

namespace org::stochasticdi::detail {

// What the passes share across frames (docs/stochastic_lighting.md). Pairs are ping-ponged by the frame number's parity: frame
// n writes [n & 1] and reads [(n & 1) ^ 1]. Made at graph build, at render resolution.
struct Resources {
    uint32_t width = 0u;
    uint32_t height = 0u;
    // 1, or 2 for one sampled pixel per 2x2 block (docs/stochastic_lighting.md "Reduced resolution"). The estimator's thread
    // groups and visible lists then cover 16x16 pixels, and the noisy inputs hold one texel per block.
    uint32_t downsample = 1u;
    // The frame constants (StochasticFrameConstants), uploaded by the first pass each frame.
    std::shared_ptr<org::Buffer> frame;
    // Per thread group's tile (8x8 sampled pixels), a count and room for STOCHASTIC_VISIBLE_LIST_MAX_CAPACITY entries (guiding).
    std::array<std::shared_ptr<org::Buffer>, 2> visibleLists{};
    // Per pixel, R32G32_UInt: linear depth bits and an octahedral normal. Written by the estimator, read by guiding and the
    // denoiser to validate reprojection.
    std::array<std::shared_ptr<org::PixelBuffer>, 2> surfaceHistory{};
    // The denoiser's. Null without it. Noisy: the estimator's raw diffuse and specular radiance. History: demodulated
    // radiance (rgb) and, in each one's alpha, its history length; moments: diffuse and specular luminance first and second
    // moments. Change: the slow and fast averages of the 5x5 neighbourhood's compressed luminance mean, diffuse then specular,
    // for change-aware rectification. Variance: RG16F, this frame's diffuse and specular luminance variance for the spatial filter.
    std::shared_ptr<org::PixelBuffer> noisyDiffuse, noisySpecular, variance;
    std::array<std::shared_ptr<org::PixelBuffer>, 2> historyDiffuse{}, historySpecular{}, historyMoments{}, historyChange{};
    // With the denoiser: the guide (docs/stochastic_lighting.md "Guide-normalized accumulation"), R32G32_Float, the unshadowed
    // diffuse and specular luminance in the denoiser's demodulated domain (res::Guide).
    std::shared_ptr<org::PixelBuffer> guide;
    // With the denoiser: light-mixture confidence, R32G32_UInt, 8 byte shares each. The signature: this frame's mixture of
    // lights in the unshadowed light, written by the guide; the mixture history: the mixture the denoiser's history was made
    // under, by parity. With STOCHASTIC_SIGNATURE_LOWRES (the default) one texel per 4x4 block.
    std::shared_ptr<org::PixelBuffer> signature;
    std::array<std::shared_ptr<org::PixelBuffer>, 2> mixtureHistory{};
    // The estimator's (null for the reference). Per sampled pixel: slotCapacity sample slots (uint3) and a pixel word; the
    // compacted ray list (uint3, one per slot at most); the ray counter (appended, then the count the trace reads) and the
    // trace's indirect arguments. All but the counter live within a frame, so the graph may alias them.
    uint32_t slotCapacity = 0u;
    uint32_t rayCapacity = 0u;
    std::shared_ptr<org::Buffer> slots, pixelWords, rays, rayCounter, rayArgs;
    // The estimator's with the denoiser: visibility gradients (docs/stochastic_lighting.md "Visibility gradients"). Kept
    // across frames, so not aliased.
    std::shared_ptr<org::Buffer> gradient;

    bool Denoised() const { return noisyDiffuse != nullptr; }

    static std::shared_ptr<org::PixelBuffer> MakeTexture(rhi::ContentLifetime lifetime, uint32_t width, uint32_t height, rhi::Format format, uint32_t channels, const char* name);
    // slotCapacity: 0 without the split estimator, else the most samples a sampled pixel takes (4 with reduced resolution).
    static std::shared_ptr<Resources> Create(uint32_t width, uint32_t height, bool denoise, uint32_t downsample, uint32_t slotCapacity);
};

} // namespace org::stochasticdi::detail
