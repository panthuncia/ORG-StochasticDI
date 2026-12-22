#include "StochasticResources.h"

namespace org::stochasticdi::detail {

namespace {

std::shared_ptr<org::Buffer> MakeIndexedBuffer(rhi::ContentLifetime lifetime, uint64_t elements, uint32_t stride, const char* name) {
    auto buffer = org::Buffer::CreateUnmaterializedStructuredBuffer(lifetime, static_cast<uint32_t>(elements), stride, true, false, false,
        rhi::HeapType::DeviceLocal);
    buffer->Materialize();
    buffer->SetName(name);
    return buffer;
}

std::shared_ptr<org::Buffer> MakeTransientBuffer(uint32_t elements, uint32_t stride, const char* name) {
    auto buffer = org::Buffer::CreateUnmaterializedStructuredBuffer(rhi::ContentLifetime::Transient, elements, stride, true, false, false, rhi::HeapType::DeviceLocal);
    buffer->SetAllowAlias(true);
    buffer->SetName(name);
    return buffer;
}

} // namespace

std::shared_ptr<org::PixelBuffer> Resources::MakeTexture(rhi::ContentLifetime lifetime, uint32_t width, uint32_t height, rhi::Format format, uint32_t channels, const char* name) {
    org::TextureDescription description;
    description.contentLifetime = lifetime;
    description.channels = channels;
    description.format = format;
    description.hasSRV = description.hasUAV = true;
    description.imageDimensions.emplace_back(width, height, 0, 0);
    auto texture = org::PixelBuffer::CreateSharedUnmaterialized(description);
    texture->SetName(name);
    return texture;
}

std::shared_ptr<Resources> Resources::Create(uint32_t width, uint32_t height, bool denoise, uint32_t downsample, uint32_t slotCapacity) {
    auto resources = std::make_shared<Resources>();
    resources->width = width;
    resources->height = height;
    resources->downsample = downsample;

    constexpr uint32_t frameSize = (sizeof(StochasticFrameConstants) + 255u) & ~255u;
    resources->frame = org::Buffer::CreateShared(rhi::ContentLifetime::Persistent, rhi::HeapType::DeviceLocal, frameSize, false);
    org::BufferBase::DescriptorRequirements frameViews{};
    frameViews.createCBV = true;
    frameViews.cbvDesc = { .byteOffset = 0, .byteSize = frameSize };
    resources->frame->SetDescriptorRequirements(frameViews);
    resources->frame->RefreshDescriptorContents();
    resources->frame->SetName("Stochastic frame");

    const uint32_t tilePixels = STOCHASTIC_TILE_SIZE * downsample;
    const uint64_t tiles = uint64_t((width + tilePixels - 1u) / tilePixels) * ((height + tilePixels - 1u) / tilePixels);
    const uint32_t sampledWidth = (width + downsample - 1u) / downsample;
    const uint32_t sampledHeight = (height + downsample - 1u) / downsample;
#if STOCHASTIC_SIGNATURE_LOWRES
    const uint32_t mixtureWidth = (width + STOCHASTIC_SIGNATURE_BLOCK - 1u) / STOCHASTIC_SIGNATURE_BLOCK;
    const uint32_t mixtureHeight = (height + STOCHASTIC_SIGNATURE_BLOCK - 1u) / STOCHASTIC_SIGNATURE_BLOCK;
#else
    const uint32_t mixtureWidth = width;
    const uint32_t mixtureHeight = height;
#endif
    for (uint32_t index = 0; index < 2u; ++index) {
        const bool a = index == 0u;
        resources->visibleLists[index] = MakeIndexedBuffer(rhi::ContentLifetime::History, tiles * STOCHASTIC_VISIBLE_LIST_STRIDE, sizeof(uint32_t),
            a ? "Stochastic visible lists A" : "Stochastic visible lists B");
        resources->surfaceHistory[index] = MakeTexture(rhi::ContentLifetime::History, width, height, rhi::Format::R32G32_UInt, 2,
            a ? "Stochastic surface history A" : "Stochastic surface history B");
        if (denoise) {
            resources->historyDiffuse[index] = MakeTexture(rhi::ContentLifetime::History, width, height, rhi::Format::R16G16B16A16_Float, 4,
                a ? "Stochastic diffuse history A" : "Stochastic diffuse history B");
            resources->historySpecular[index] = MakeTexture(rhi::ContentLifetime::History, width, height, rhi::Format::R16G16B16A16_Float, 4,
                a ? "Stochastic specular history A" : "Stochastic specular history B");
            resources->historyMoments[index] = MakeTexture(rhi::ContentLifetime::History, width, height, rhi::Format::R16G16B16A16_Float, 4,
                a ? "Stochastic moments history A" : "Stochastic moments history B");
            resources->historyChange[index] = MakeTexture(rhi::ContentLifetime::History, width, height, rhi::Format::R16G16B16A16_Float, 4,
                a ? "Stochastic change history A" : "Stochastic change history B");
            resources->mixtureHistory[index] = MakeTexture(rhi::ContentLifetime::History, mixtureWidth, mixtureHeight, rhi::Format::R32G32_UInt, 2,
                a ? "Stochastic mixture history A" : "Stochastic mixture history B");
        }
    }
    if (denoise) {
        resources->noisyDiffuse = MakeTexture(rhi::ContentLifetime::Transient, sampledWidth, sampledHeight, rhi::Format::R16G16B16A16_Float, 4, "Stochastic noisy diffuse");
        resources->noisySpecular = MakeTexture(rhi::ContentLifetime::Transient, sampledWidth, sampledHeight, rhi::Format::R16G16B16A16_Float, 4, "Stochastic noisy specular");
        resources->variance = MakeTexture(rhi::ContentLifetime::Transient, width, height, rhi::Format::R16G16_Float, 2, "Stochastic variance");
        resources->guide = MakeTexture(rhi::ContentLifetime::Transient, width, height, rhi::Format::R32G32_Float, 2, "Stochastic guide");
        resources->signature = MakeTexture(rhi::ContentLifetime::Transient, mixtureWidth, mixtureHeight, rhi::Format::R32G32_UInt, 2, "Stochastic mixture signature");
    }
    if (slotCapacity > 0u) {
        const uint32_t sampled = sampledWidth * sampledHeight;
        resources->slotCapacity = slotCapacity;
        resources->rayCapacity = sampled * slotCapacity;
        resources->slots = MakeTransientBuffer(sampled * slotCapacity, 3u * sizeof(uint32_t), "Stochastic sample slots");
        resources->pixelWords = MakeTransientBuffer(sampled, sizeof(uint32_t), "Stochastic pixel words");
        resources->rays = MakeTransientBuffer(sampled * slotCapacity, 3u * sizeof(uint32_t), "Stochastic shadow rays");
        // Cleared by an upload every frame before selection, so it is a resource of its own.
        resources->rayCounter = MakeIndexedBuffer(rhi::ContentLifetime::Transient, 2u, sizeof(uint32_t), "Stochastic ray counter");
        resources->rayArgs = MakeTransientBuffer(3u, sizeof(uint32_t), "Stochastic trace arguments");
        if (denoise) {
            const uint64_t cells = uint64_t((sampledWidth + STOCHASTIC_GRADIENT_MIN_CELL - 1u) / STOCHASTIC_GRADIENT_MIN_CELL)
                * ((sampledHeight + STOCHASTIC_GRADIENT_MIN_CELL - 1u) / STOCHASTIC_GRADIENT_MIN_CELL);
            resources->gradient = MakeIndexedBuffer(rhi::ContentLifetime::History, cells * STOCHASTIC_GRADIENT_WORDS_PER_CELL, sizeof(uint32_t), "Stochastic visibility gradients");
        }
    }
    return resources;
}

} // namespace org::stochasticdi::detail
