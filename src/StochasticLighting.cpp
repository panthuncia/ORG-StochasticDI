#include <ORGStochasticDI/StochasticLighting.h>

#include <algorithm>
#include <array>
#include <cstring>
#include <mutex>
#include <optional>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

#include <spdlog/spdlog.h>

#include <ORGModuleServices/Modules/ModuleHost.h>
#include <ORGModuleServices/Modules/ModulePipelineService.h>
#include <ORGModuleServices/Modules/PassRevision.h>
#include <ORGModuleServices/Modules/RecordHelpers.h>

#include "Render/PassBuilders.h"
#include "Render/RenderGraph/RenderGraph.h"
#include "Render/Runtime/UploadTypes.h"
#include "RenderPasses/Base/TypedRenderGraphPass.h"

#include "StochasticFrameCheck.h"
#include "StochasticResources.h"

namespace org::stochasticdi {

namespace {

using detail::Resources;
using MiscConstants = org::modules::record::MiscConstants;

// What every pass of one extension shares.
// A kernel's pipelines per surface class (Options::surfaceClasses): class N's is the N-1st.
using SurfacePipelines = std::array<org::modules::ModulePipeline, STOCHASTIC_MAX_SURFACE_CLASSES>;

// The classes a kernel's flags run (STOCHASTIC_FLAG_CLASSES_SHIFT): 1 without surface classes.
uint32_t ActiveClasses(uint32_t flags) {
    return std::max((flags >> STOCHASTIC_FLAG_CLASSES_SHIFT) & STOCHASTIC_FLAG_CLASSES_MASK, 1u);
}

// One dispatch over the whole grid per class that runs; each shades its own pixels.
template <typename Constants>
void DispatchSurfaceClasses(org::PassRecordContext& recording, const SurfacePipelines& pipelines, uint32_t classes, const Constants& constants,
    uint32_t groupsX, uint32_t groupsY) {
    for (uint32_t i = 0; i < classes; ++i) org::modules::record::DispatchCompute(recording, pipelines[i], constants, groupsX, groupsY);
}

struct Shared {
    Options options;
    org::modules::IModulePipelineService* pipelines = nullptr;
    std::shared_ptr<Resources> resources;
    detail::FrameSizeCheck frameSize;
    bool accumulate = false; // the estimator's running average, or the reference
    bool reference = false;

    // The frame, or null when the host posts none or it is of another size than the resources: the passes skip it.
    std::shared_ptr<const Frame> ReadFrame(const org::IHostExecutionData* hostData) const {
        auto frame = org::stochasticdi::ReadFrame(hostData);
        return frame && frameSize.Accepts(*frame) ? frame : nullptr;
    }

    // The module's kernels are named under its shader root. Shader model 6.10 for the kernels that include the host's
    // interfaces (a visibility implementation may trace inline rays with 6.10 features), 6.6 for the denoiser.
    org::modules::ModulePipeline Declare(const wchar_t* file, const wchar_t* entry, std::string name,
        std::vector<org::modules::PipelineShaderDefine> defines = {}, bool hostKernel = true) const {
        auto desc = org::modules::ComputePipeline(std::wstring(L"StochasticShaders/") + file, entry, std::move(name), std::move(defines));
        if (hostKernel) desc.shader.target = L"cs_6_10";
        return pipelines->DeclarePipeline(desc);
    }

    // A kernel that reads the host's surface: one pipeline, or with Options::surfaceClasses one per class: class 1's is named
    // `name`, class N's has ".ClassN" before ".PSO".
    SurfacePipelines DeclareSurfaceKernel(const wchar_t* file, const wchar_t* entry, const std::string& name,
        const std::vector<org::modules::PipelineShaderDefine>& extra = {}) const {
        SurfacePipelines pipelines{};
        const uint32_t classes = SurfaceClasses();
        if (classes < 2u) {
            pipelines[0] = Declare(file, entry, name);
            return pipelines;
        }
        const std::string stem = name.substr(0, name.size() - 4);
        for (uint32_t i = 1u; i <= classes; ++i) {
            auto defines = extra;
            defines.push_back({ L"STOCHASTIC_SURFACE_CLASS", std::to_wstring(i) });
            pipelines[i - 1u] = Declare(file, entry, i == 1u ? name : stem + ".Class" + std::to_string(i) + ".PSO", std::move(defines));
        }
        return pipelines;
    }

    uint32_t SurfaceClasses() const { return std::min(options.surfaceClasses, STOCHASTIC_MAX_SURFACE_CLASSES); }

    // The classes that run this frame, as the kernels' flags hold them (STOCHASTIC_FLAG_CLASSES_SHIFT).
    uint32_t SurfaceClassFlags() const {
        const uint32_t classes = SurfaceClasses();
        if (classes < 2u) return 0u;
        const uint32_t active = options.activeSurfaceClasses ? std::clamp(options.activeSurfaceClasses(), 1u, classes) : classes;
        return active << STOCHASTIC_FLAG_CLASSES_SHIFT;
    }

    // Options::visibilityDefines, for the kernels that include the visibility implementation.
    std::vector<org::modules::PipelineShaderDefine> VisibilityDefines() const {
        return options.visibilityDefines ? options.visibilityDefines() : std::vector<org::modules::PipelineShaderDefine>{};
    }

    // The host's interface declarations (Options::declare*), on the passes whose kernels call them.
    void DeclareHost(org::PassBuilder& builder, bool surface, bool lights, bool visibility) const {
        if (surface && options.declareSurface) options.declareSurface(builder);
        if ((lights || surface || visibility) && options.declareLights) options.declareLights(builder);
        if (visibility && options.declareVisibility) options.declareVisibility(builder);
    }

    void HostRootValues(std::array<uint32_t, kHostRootValues>& values) const {
        values.fill(0u);
        if (options.visibilityRootValues) options.visibilityRootValues(std::span<uint32_t, kHostRootValues>(values));
    }
};

// The frame constants, uploaded by the first pass of the frame.
StochasticFrameConstants MakeFrameConstants(const Frame& frame) {
    StochasticFrameConstants constants{};
    constants.camera = frame.camera;
    constants.screenWidth = frame.width;
    constants.screenHeight = frame.height;
    constants.frameNumber = static_cast<uint32_t>(frame.frameNumber);
    return constants;
}

uint64_t HashBytes(uint64_t hash, const void* data, size_t size) {
    const auto* bytes = static_cast<const unsigned char*>(data);
    for (size_t index = 0; index < size; ++index) hash = (hash ^ bytes[index]) * 1099511628211ull;
    return hash;
}

// The camera a running average depends on: unjittered, since the upscaler's jitter moves every frame and spreads the samples
// over the pixel anyway.
uint64_t HashCamera(const org::modules::scene::Camera& camera) {
    uint64_t hash = 14695981039346656037ull;
    hash = HashBytes(hash, &camera.view, sizeof(camera.view));
    return HashBytes(hash, &camera.unjitteredProjection, sizeof(camera.unjitteredProjection));
}

// ---- The guide (stochasticGuide.hlsl).

struct GuideFrame {
    uint32_t width = 0u;
    uint32_t height = 0u;
    uint32_t flags = 0u;
    bool operator==(const GuideFrame&) const = default;
};

struct GuideBindings {
    SurfacePipelines pipelines;       // per surface class; without classes, the first
    bool simpleSurfaceGuides = false; // Options::simpleSurfaceGuides
    org::DeclaredViewToken frame, guide, signature;
};

// Per pixel, the unshadowed diffuse and specular luminance of every candidate light, in the denoiser's demodulated domain.
// Runs with the denoiser, before shading, and dispatches only while Frame::normalize is on (the texture is bound either way,
// so the setting needs no graph rebuild).
class GuidePass final : public org::TypedRenderGraphPass<GuidePass, GuideFrame, GuideBindings> {
public:
    GuidePass(std::shared_ptr<const Shared> shared, bool uploadsFrame) : m_shared(std::move(shared)), m_uploadsFrame(uploadsFrame) {}

    GuideBindings Declare(org::PassBuilder& builder) {
        GuideBindings bindings{};
        bindings.pipelines = m_shared->DeclareSurfaceKernel(L"stochasticGuide.hlsl", L"StochasticGuideCS", "Stochastic.Guide.PSO",
            m_shared->options.simpleSurfaceGuides ? std::vector<org::modules::PipelineShaderDefine>{ { L"STOCHASTIC_SIMPLE_SURFACE_GUIDES", L"1" } }
                                                  : std::vector<org::modules::PipelineShaderDefine>{});
        bindings.simpleSurfaceGuides = m_shared->options.simpleSurfaceGuides;
        bindings.frame = builder.ConstantBuffer(m_shared->resources->frame).View();
        m_shared->DeclareHost(builder, true, true, false);
        builder.ShaderResource(org::Subresources(org::ResourceIdentifier{ in::LinearDepth }, org::Mip{ 0, 1 }));
        builder.ShaderResource(in::DiffuseAlbedo, in::SpecularAlbedo);
        bindings.guide = builder.UnorderedAccess(m_shared->resources->guide).View();
        // The light-mixture signature, written while Frame::mixtureConfidence is on; bound either way.
        bindings.signature = builder.UnorderedAccess(m_shared->resources->signature).View();
        builder.PreferQueue(org::QueueKind::Compute);
        m_pipelines = bindings.pipelines;
        return bindings;
    }

    void Update(const org::UpdateExecutionContext& execution) override {
        const auto frame = m_shared->ReadFrame(execution.hostData);
        if (m_uploadsFrame && frame) {
            // The first pass of the frame uploads the frame constants every pass reads.
            const StochasticFrameConstants constants = MakeFrameConstants(*frame);
            UploadBufferData(&constants, sizeof(constants), org::runtime::UploadTarget::FromShared(m_shared->resources->frame), 0);
        }
    }
    // Kept recordings: the frame's values are taken here each run, and the revision names them all.
    void TakeFrameValues(const org::UpdateExecutionContext& execution) override {
        GuideFrame values{};
        if (const auto frame = m_shared->ReadFrame(execution.hostData)) {
            values.width = frame->width;
            values.height = frame->height;
            if (frame->normalize) {
                values.flags |= STOCHASTIC_FLAG_NORMALIZE | STOCHASTIC_FLAG_DENOISED;
                if (frame->mixtureConfidence) values.flags |= STOCHASTIC_FLAG_MIXTURE;
                // The paired ratio divides by its own unshadowed estimate X and multiplies by the guide, so it needs G = E[X]:
                // the exact guide, which the shader then walks in every froxel.
                if (frame->paired) values.flags |= STOCHASTIC_FLAG_PAIRED;
                values.flags |= m_shared->SurfaceClassFlags();
            }
        }
        m_frame = values;
    }
    void Revision(std::vector<uint64_t>& out) const {
        for (const auto& pipeline : m_pipelines) {
            if (pipeline) org::modules::AppendPipelineRevision(out, pipeline);
        }
        out.push_back((uint64_t(m_frame.width) << 32u) | m_frame.height);
        out.push_back(m_frame.flags);
    }

    GuideFrame Prepare(const GuideBindings&, const org::PassPrepareContext&) const { return m_frame; }

    static void Record(const GuideBindings& bindings, const GuideFrame& frame, org::PassRecordContext& recording) {
        if (frame.width == 0u || frame.height == 0u || (frame.flags & STOCHASTIC_FLAG_NORMALIZE) == 0u) return;
        MiscConstants constants{};
        constants[STOCHASTIC_ROOT_FRAME] = recording.Index(bindings.frame);
        constants[STOCHASTIC_ROOT_FLAGS] = frame.flags;
        constants[STOCHASTIC_ROOT_GUIDE_UAV] = recording.Index(bindings.guide);
        constants[STOCHASTIC_ROOT_SIGNATURE_UAV] = recording.Index(bindings.signature);
        const uint32_t groupsX = (frame.width + STOCHASTIC_TILE_SIZE - 1u) / STOCHASTIC_TILE_SIZE;
        const uint32_t groupsY = (frame.height + STOCHASTIC_TILE_SIZE - 1u) / STOCHASTIC_TILE_SIZE;
        // With surface classes, each group is one dispatch's: they write disjoint pixels. With Options::simpleSurfaceGuides every
        // group is the first's, except for the paired ratio's exact guide.
        const bool firstOnly = bindings.simpleSurfaceGuides && (frame.flags & STOCHASTIC_FLAG_PAIRED) == 0u;
        DispatchSurfaceClasses(recording, bindings.pipelines, firstOnly ? 1u : ActiveClasses(frame.flags), constants, groupsX, groupsY);
    }

private:
    std::shared_ptr<const Shared> m_shared;
    bool m_uploadsFrame = false;
    SurfacePipelines m_pipelines;
    GuideFrame m_frame{};
};

// ---- Sampling: the reference (stochasticReference.hlsl), or the estimator's three kernels (select, trace, shade).

// One run's flags and sizes. The frame number and parity come from the frame constants, so a kept recording holds none.
struct SampleRun {
    uint32_t width = 0u;
    uint32_t height = 0u;
    uint32_t flags = 0u;
    uint32_t sampleCount = 1u;
    uint32_t downsample = 1u;
    bool operator==(const SampleRun&) const = default;
};

struct SampleFrame {
    SampleRun run{};
    std::array<uint32_t, kHostRootValues> hostRoot{};
    bool operator==(const SampleFrame&) const = default;
};

// Whether passes that last ran at frame number `last` (UINT64_MAX: never, which frame 0 must not take for the frame before it)
// ran the frame before `frame`.
bool RanFrameBefore(uint64_t last, const Frame& frame) {
    return !frame.historyLost && last != UINT64_MAX && last + 1u == frame.frameNumber;
}

// What a running average depends on, and how many frames it holds. The estimator's three passes share one, so they agree on
// each frame's flags.
struct SampleState {
    std::mutex mutex;
    std::array<uint64_t, 2> scene{}; // the camera, the host's scene revision
    bool sceneKnown = false;
    uint64_t accumulatedFrames = 0u;
    uint64_t restarts = 0u;
    uint32_t restartCauses = 0u; // bit 0 the camera, bit 1 the scene, since the last log line
    uint64_t framesSinceLog = 0u;
    // The frame number these passes last ran with guiding (and with visibility gradients): last frame's surface history and
    // visible lists are theirs only if they ran the frame before.
    uint64_t lastGuidedFrame = UINT64_MAX;
    uint64_t lastGradientFrame = UINT64_MAX;
    // The frame the passes sharing this state last prepared (in Update), and what they prepared for it.
    uint64_t preparedFrame = UINT64_MAX;
    SampleRun prepared{};
};

enum class SampleKernel : uint8_t { Reference, Select, Trace, Shade };

struct SampleBindings {
    org::modules::ModulePipeline pipeline, argumentsPipeline, gradientPipeline;
    SurfacePipelines surfacePipelines; // selection's, per surface class; `pipeline` is the first
    org::modules::ModuleCommandSignature signature;
    org::DeclaredViewToken frame, diffuse, specular, accumulationDiffuse, accumulationSpecular, guide;
    std::array<org::DeclaredViewToken, 2> visibleLists{}, surfaceHistory{};
    org::DeclaredViewToken slots, pixelWords, rays, rayCounter, rayArguments, gradient;
    uint32_t rayCapacity = 0u;
    SampleKernel kernel = SampleKernel::Reference;
};

class SamplePass final : public org::TypedRenderGraphPass<SamplePass, SampleFrame, SampleBindings> {
public:
    SamplePass(std::shared_ptr<const Shared> shared, SampleKernel kernel, std::shared_ptr<SampleState> state, bool uploadsFrame)
        : m_shared(std::move(shared)), m_state(std::move(state)), m_kernel(kernel), m_uploadsFrame(uploadsFrame) {
        const auto& resources = *m_shared->resources;
        if (m_shared->accumulate && (kernel == SampleKernel::Reference || kernel == SampleKernel::Shade)) {
            m_accumulationDiffuse = Resources::MakeTexture(rhi::ContentLifetime::History, resources.width, resources.height, rhi::Format::R32G32B32A32_Float, 4,
                "Stochastic diffuse accumulation");
            m_accumulationSpecular = Resources::MakeTexture(rhi::ContentLifetime::History, resources.width, resources.height, rhi::Format::R32G32B32A32_Float, 4,
                "Stochastic specular accumulation");
        }
    }

    SampleBindings Declare(org::PassBuilder& builder) {
        const auto& resources = *m_shared->resources;
        const bool estimator = m_kernel != SampleKernel::Reference;
        // Denoised, the estimator's raw output goes to the denoiser; otherwise straight to the host.
        const bool denoised = estimator && !m_shared->accumulate && resources.Denoised();
        SampleBindings bindings{};
        bindings.kernel = m_kernel;
        m_pipelines.Clear();
        switch (m_kernel) {
        case SampleKernel::Reference:
            bindings.pipeline = m_shared->Declare(L"stochasticReference.hlsl", L"StochasticReferenceCS", "Stochastic.Reference.PSO",
                m_shared->VisibilityDefines());
            break;
        case SampleKernel::Select: {
            bindings.surfacePipelines = m_shared->DeclareSurfaceKernel(L"stochasticSelect.hlsl", L"StochasticSelectCS", "Stochastic.Select.PSO");
            bindings.pipeline = bindings.surfacePipelines[0];
            break;
        }
        case SampleKernel::Trace:
            bindings.argumentsPipeline = m_shared->Declare(L"stochasticTrace.hlsl", L"StochasticTraceArgsCS", "Stochastic.TraceArgs.PSO",
                m_shared->VisibilityDefines());
            bindings.pipeline = m_shared->Declare(L"stochasticTrace.hlsl", L"StochasticTraceCS", "Stochastic.Trace.PSO", m_shared->VisibilityDefines());
            bindings.gradientPipeline = m_shared->Declare(L"stochasticTrace.hlsl", L"StochasticTraceGradientCS", "Stochastic.TraceGradient.PSO",
                m_shared->VisibilityDefines());
            bindings.signature = m_shared->pipelines->DeclareCommandSignature(org::modules::RawDispatchCommandSignature());
            break;
        case SampleKernel::Shade: {
            // With the denoiser, shading writes the paired ratio's unshadowed estimate, which reads the albedos:
            // STOCHASTIC_SHADE_PAIRED 1 and the albedo inputs declared below go together (a pipeline whose shader names a
            // resource needs its pass to declare it in every graph the pipeline runs in).
            std::vector<org::modules::PipelineShaderDefine> defines;
            if (denoised) defines.push_back({ L"STOCHASTIC_SHADE_PAIRED", L"1" });
            bindings.pipeline = m_shared->Declare(L"stochasticShade.hlsl", L"StochasticShadeCS", "Stochastic.Shade.PSO", std::move(defines));
            break;
        }
        }
        m_pipelines.Add(bindings.pipeline);
        if (bindings.argumentsPipeline) m_pipelines.Add(bindings.argumentsPipeline);
        if (bindings.gradientPipeline) m_pipelines.Add(bindings.gradientPipeline);
        for (size_t i = 1; i < bindings.surfacePipelines.size(); ++i) {
            if (bindings.surfacePipelines[i]) m_pipelines.Add(bindings.surfacePipelines[i]);
        }

        bindings.frame = builder.ConstantBuffer(resources.frame).View();
        const bool traces = m_kernel == SampleKernel::Reference || m_kernel == SampleKernel::Trace;
        const bool selects = m_kernel == SampleKernel::Reference || m_kernel == SampleKernel::Select;
        const bool shades = m_kernel == SampleKernel::Reference || m_kernel == SampleKernel::Shade;
        m_shared->DeclareHost(builder, selects, true, traces);
        if (selects) {
            builder.ShaderResource(org::Subresources(org::ResourceIdentifier{ in::LinearDepth }, org::Mip{ 0, 1 }));
            if (estimator) builder.ShaderResource(in::Motion);
        }
        if (denoised) {
            bindings.diffuse = builder.UnorderedAccess(resources.noisyDiffuse).View();
            bindings.specular = builder.UnorderedAccess(resources.noisySpecular).View();
            // Bound whether or not Frame::normalize is on, so switching it needs no graph rebuild.
            if (shades) bindings.guide = builder.ShaderResource(resources.guide).View();
            if (m_kernel == SampleKernel::Shade) builder.ShaderResource(in::DiffuseAlbedo, in::SpecularAlbedo);
            // Visibility gradients: the buffer exists only with the denoiser, and is declared (and indexed in Record) only where
            // it exists; the shaders reach it only under STOCHASTIC_FLAG_GRADIENT, which only the denoised graph sets.
            if (resources.gradient) bindings.gradient = builder.UnorderedAccess(resources.gradient).View();
        }
        else {
            bindings.diffuse = builder.UnorderedAccess(in::Diffuse).View();
            bindings.specular = builder.UnorderedAccess(in::Specular).View();
        }
        // Record indexes both outputs unconditionally: fail here, naming the cause, rather than at the first record.
        if (!bindings.diffuse.layout || !bindings.specular.layout) {
            throw std::logic_error("stochastic: a sampling pass declared no output");
        }
        if (m_shared->accumulate && shades) {
            bindings.accumulationDiffuse = builder.UnorderedAccess(m_accumulationDiffuse).View();
            bindings.accumulationSpecular = builder.UnorderedAccess(m_accumulationSpecular).View();
        }
        if (estimator) {
            for (uint32_t index = 0; index < 2u; ++index) {
                if (selects || shades) bindings.visibleLists[index] = builder.UnorderedAccess(resources.visibleLists[index]).View();
                if (selects || traces) bindings.surfaceHistory[index] = builder.UnorderedAccess(resources.surfaceHistory[index]).View();
            }
            bindings.rayCapacity = resources.rayCapacity;
            bindings.pixelWords = builder.UnorderedAccess(resources.pixelWords).View();
            if (selects || shades) bindings.slots = builder.UnorderedAccess(resources.slots).View();
            if (selects || traces) {
                bindings.rays = builder.UnorderedAccess(resources.rays).View();
                bindings.rayCounter = builder.UnorderedAccess(resources.rayCounter).View();
            }
            if (traces) {
                bindings.rayArguments = builder.UnorderedAccess(resources.rayArgs).View();
                builder.InternalTransition(resources.rayArgs, org::ResourceState{ rhi::ResourceAccessType::IndirectArgument,
                    rhi::ResourceLayout::GenericRead, rhi::ResourceSyncState::ExecuteIndirect });
            }
        }
        builder.PreferQueue(org::QueueKind::Compute);
        return bindings;
    }

    void Update(const org::UpdateExecutionContext& execution) override {
        const auto frame = m_shared->ReadFrame(execution.hostData);
        if (m_uploadsFrame && frame) {
            // The first pass of the frame uploads the frame constants every pass reads.
            const StochasticFrameConstants constants = MakeFrameConstants(*frame);
            UploadBufferData(&constants, sizeof(constants), org::runtime::UploadTarget::FromShared(m_shared->resources->frame), 0);
        }
        if (m_kernel == SampleKernel::Select && m_shared->resources->rayCounter) {
            // Selection appends from zero.
            const uint32_t zero[2] = {};
            UploadBufferData(zero, sizeof(zero), org::runtime::UploadTarget::FromShared(m_shared->resources->rayCounter), 0);
        }
        std::scoped_lock lock(m_state->mutex);
        if (!frame) {
            m_state->prepared = {};
            m_state->preparedFrame = UINT64_MAX;
            return;
        }
        // The split passes of one frame share one run, so they agree on the flags (and the average restarts once).
        if (m_state->preparedFrame != frame->frameNumber) {
            m_state->prepared = PrepareLocked(*frame, execution.hostData, false);
            m_state->preparedFrame = frame->frameNumber;
        }
    }
    // A staged recording (Frame::stagedRun): the run as Update will make it for the new graph's run stagedRun, without touching
    // the shared state (Update does not run when staged). In a frame it takes nothing.
    void TakeFrameValues(const org::UpdateExecutionContext& execution) override {
        m_staged.reset();
        const auto frame = m_shared->ReadFrame(execution.hostData);
        if (!frame || frame->stagedRun == UINT32_MAX) return;
        std::scoped_lock lock(m_state->mutex);
        m_staged = PrepareLocked(*frame, execution.hostData, true);
    }
    // The run as Update made it (Revision is asked after Update), and the host's root values.
    void Revision(std::vector<uint64_t>& out) const {
        m_pipelines.Append(out);
        const SampleFrame frame = MakeFrame();
        org::modules::AppendRevisionRows(out, &frame.run, 1u);
        for (const uint32_t value : frame.hostRoot) out.push_back(value);
    }

    SampleFrame Prepare(const SampleBindings&, const org::PassPrepareContext&) const { return MakeFrame(); }

    static void Record(const SampleBindings& bindings, const SampleFrame& data, org::PassRecordContext& recording) {
        const SampleRun& frame = data.run;
        if (frame.width == 0u || frame.height == 0u) return;
        MiscConstants constants{};
        for (uint32_t index = 0; index < kHostRootValues; ++index) constants[STOCHASTIC_ROOT_HOST_FIRST + index] = data.hostRoot[index];
        constants[STOCHASTIC_ROOT_FRAME] = recording.Index(bindings.frame);
        constants[STOCHASTIC_ROOT_OUTPUT_DIFFUSE] = recording.Index(bindings.diffuse);
        constants[STOCHASTIC_ROOT_OUTPUT_SPECULAR] = recording.Index(bindings.specular);
        const auto kernel = bindings.kernel;
        if ((frame.flags & STOCHASTIC_FLAG_ACCUMULATE) && (kernel == SampleKernel::Reference || kernel == SampleKernel::Shade)) {
            constants[STOCHASTIC_ROOT_ACCUMULATION_DIFFUSE] = recording.Index(bindings.accumulationDiffuse);
            constants[STOCHASTIC_ROOT_ACCUMULATION_SPECULAR] = recording.Index(bindings.accumulationSpecular);
        }
        if (bindings.guide.layout) constants[STOCHASTIC_ROOT_GUIDE_SRV] = recording.Index(bindings.guide);
        if (bindings.gradient.layout) constants[STOCHASTIC_ROOT_GRADIENT] = recording.Index(bindings.gradient);
        constants[STOCHASTIC_ROOT_FLAGS] = frame.flags;
        constants[STOCHASTIC_ROOT_SAMPLE_COUNT] = frame.sampleCount;
        constants[STOCHASTIC_ROOT_DOWNSAMPLE] = frame.downsample;
        if (kernel != SampleKernel::Reference) {
            const auto index = [&](const org::DeclaredViewToken& token) { return token.layout ? recording.Index(token) : 0u; };
            // [0] in each pair's first slot and [1] in its second: the shaders swap them on odd frames.
            constants[STOCHASTIC_ROOT_VISIBLE_LISTS] = index(bindings.visibleLists[0]);
            constants[STOCHASTIC_ROOT_VISIBLE_LISTS + 1] = index(bindings.visibleLists[1]);
            constants[STOCHASTIC_ROOT_SURFACE_HISTORY] = index(bindings.surfaceHistory[0]);
            constants[STOCHASTIC_ROOT_SURFACE_HISTORY + 1] = index(bindings.surfaceHistory[1]);
            constants[STOCHASTIC_ROOT_SLOTS] = index(bindings.slots);
            constants[STOCHASTIC_ROOT_PIXEL_WORDS] = index(bindings.pixelWords);
            constants[STOCHASTIC_ROOT_RAYS] = index(bindings.rays);
            constants[STOCHASTIC_ROOT_RAY_COUNTER] = index(bindings.rayCounter);
            constants[STOCHASTIC_ROOT_RAY_ARGS] = index(bindings.rayArguments);
            constants[STOCHASTIC_ROOT_RAY_CAPACITY] = bindings.rayCapacity;
        }
        const uint32_t sampledWidth = (frame.width + frame.downsample - 1u) / frame.downsample;
        const uint32_t sampledHeight = (frame.height + frame.downsample - 1u) / frame.downsample;
        if (kernel == SampleKernel::Trace) {
            // The arguments from the rays selection appended, then one thread per ray.
            org::modules::record::DispatchCompute(recording, bindings.argumentsPipeline, constants, 1u);
            recording.BufferBarriers({ bindings.rayCounter.Resource() },
                rhi::ResourceAccessType::UnorderedAccess, rhi::ResourceAccessType::UnorderedAccess);
            recording.BufferBarriers({ bindings.rayArguments.Resource() },
                rhi::ResourceAccessType::UnorderedAccess, rhi::ResourceAccessType::IndirectArgument,
                rhi::ResourceSyncState::ComputeShading, rhi::ResourceSyncState::ExecuteIndirect);
            org::modules::record::DispatchComputeIndirect(recording, bindings.pipeline, constants, bindings.signature,
                bindings.rayArguments.Resource());
            // Visibility gradients: last frame's records re-traced, one thread per cell (the buffer's capacity, at the
            // smallest cell; the shader skips the rest). It touches only the gradient buffer.
            if ((frame.flags & STOCHASTIC_FLAG_GRADIENT_VALID) && bindings.gradient.layout) {
                const uint32_t cells = ((sampledWidth + STOCHASTIC_GRADIENT_MIN_CELL - 1u) / STOCHASTIC_GRADIENT_MIN_CELL)
                    * ((sampledHeight + STOCHASTIC_GRADIENT_MIN_CELL - 1u) / STOCHASTIC_GRADIENT_MIN_CELL);
                org::modules::record::DispatchCompute(recording, bindings.gradientPipeline, constants,
                    (cells + STOCHASTIC_TRACE_GROUP_SIZE - 1u) / STOCHASTIC_TRACE_GROUP_SIZE);
            }
            return;
        }
        // One thread per sampled pixel: per pixel, or downsampled per 2x2 block. With surface classes, a dispatch per running class
        // over all pixels; each pixel is one dispatch's (rays append in another order, which the trace does not depend on).
        const uint32_t groupsX = (sampledWidth + STOCHASTIC_TILE_SIZE - 1u) / STOCHASTIC_TILE_SIZE;
        const uint32_t groupsY = (sampledHeight + STOCHASTIC_TILE_SIZE - 1u) / STOCHASTIC_TILE_SIZE;
        if (bindings.kernel == SampleKernel::Select) {
            DispatchSurfaceClasses(recording, bindings.surfacePipelines, ActiveClasses(frame.flags), constants, groupsX, groupsY);
        } else {
            org::modules::record::DispatchCompute(recording, bindings.pipeline, constants, groupsX, groupsY);
        }
    }

private:
    SampleFrame MakeFrame() const {
        SampleFrame frame{};
        if (m_staged) {
            frame.run = *m_staged;
        }
        else {
            std::scoped_lock lock(m_state->mutex);
            frame.run = m_state->prepared;
        }
        if (m_kernel == SampleKernel::Reference || m_kernel == SampleKernel::Trace) m_shared->HostRootValues(frame.hostRoot);
        return frame;
    }

    // One frame's flags, with the frame-to-frame bookkeeping (guiding history, the running average's restarts). Called once per
    // frame, under the state's mutex. Staged: the flags of the new graph's run frame.stagedRun, whose history is valid from its
    // second run on, and no bookkeeping.
    SampleRun PrepareLocked(const Frame& frame, const org::IHostExecutionData* hostData, bool staged) const {
        const auto& resources = *m_shared->resources;
        const bool ranBefore = staged && frame.stagedRun > 0u;
        SampleRun run{};
        run.width = frame.width;
        run.height = frame.height;
        run.sampleCount = std::clamp(frame.samplesPerPixel, 1u, kMaxSamplesPerPixel);
        if (m_kernel != SampleKernel::Reference) {
            // Reduced resolution: a quarter of the pixels, each with twice the samples, so the samples per pixel are half the
            // setting's. The buffers hold slotCapacity samples per sampled pixel.
            run.downsample = resources.downsample;
            if (run.downsample > 1u) run.sampleCount = std::min(run.sampleCount * 2u, kMaxSamplesPerPixel);
            run.sampleCount = std::min(run.sampleCount, resources.slotCapacity);
            if (!m_shared->accumulate && resources.Denoised()) {
                run.flags |= STOCHASTIC_FLAG_DENOISED;
                // Guide-normalized accumulation: shading divides by the guide.
                if (frame.normalize) {
                    run.flags |= STOCHASTIC_FLAG_NORMALIZE;
                    if (frame.paired) run.flags |= STOCHASTIC_FLAG_PAIRED;
                    // Visibility gradients: last frame's records are these passes' only if they kept them the frame before.
                    if (resources.gradient && frame.visibilityGradient) {
                        run.flags |= STOCHASTIC_FLAG_GRADIENT;
                        if (staged ? ranBefore : RanFrameBefore(m_state->lastGradientFrame, frame)) run.flags |= STOCHASTIC_FLAG_GRADIENT_VALID;
                        if (!staged) m_state->lastGradientFrame = frame.frameNumber;
                    }
                }
            }
            run.flags |= m_shared->SurfaceClassFlags();
            if (frame.guiding) {
                run.flags |= STOCHASTIC_FLAG_GUIDING;
                if (staged ? ranBefore : RanFrameBefore(m_state->lastGuidedFrame, frame)) run.flags |= STOCHASTIC_FLAG_HISTORY_VALID;
                if (!staged) m_state->lastGuidedFrame = frame.frameNumber;
            }
        }
        if (!m_shared->accumulate) return run;
        run.flags |= STOCHASTIC_FLAG_ACCUMULATE;
        // Staged: the new graph's average restarts at its first run (its state holds no scene yet), and holds after it.
        if (staged) {
            if (!ranBefore) run.flags |= STOCHASTIC_FLAG_RESTART_ACCUMULATION;
            return run;
        }
        // Any change restarts the average: the camera, or the host's scene (Options::sceneRevision).
        const std::array<uint64_t, 2> scene = { HashCamera(frame.camera),
            m_shared->options.sceneRevision ? m_shared->options.sceneRevision(hostData) : 0u };
        if (!m_state->sceneKnown || scene != m_state->scene) {
            for (size_t word = 0; word < scene.size(); ++word) {
                if (scene[word] != m_state->scene[word]) m_state->restartCauses |= 1u << word;
            }
            m_state->scene = scene;
            m_state->sceneKnown = true;
            m_state->accumulatedFrames = 0u;
            ++m_state->restarts;
            run.flags |= STOCHASTIC_FLAG_RESTART_ACCUMULATION;
        }
        ++m_state->accumulatedFrames;
        if (++m_state->framesSinceLog >= 300u) {
            spdlog::info("Stochastic lighting accumulation: {} frames held, {} restarts (causes 0x{:x}: 1 camera, 2 scene)",
                m_state->accumulatedFrames, m_state->restarts, m_state->restartCauses);
            m_state->framesSinceLog = 0u;
            m_state->restartCauses = 0u;
        }
        return run;
    }

    std::shared_ptr<const Shared> m_shared;
    std::shared_ptr<SampleState> m_state;
    SampleKernel m_kernel = SampleKernel::Reference;
    bool m_uploadsFrame = false;
    std::optional<SampleRun> m_staged;
    org::modules::PipelineRevisionSet m_pipelines;
    std::shared_ptr<org::PixelBuffer> m_accumulationDiffuse, m_accumulationSpecular;
};

// ---- The denoiser (stochasticDenoise.hlsl).

enum class DenoiseStage : uint8_t { Temporal, Spatial };

struct DenoiseRun {
    uint32_t width = 0u;
    uint32_t height = 0u;
    uint32_t flags = 0u;
    uint32_t downsample = 1u; // the noisy inputs'
    bool operator==(const DenoiseRun&) const = default;
};

struct DenoiseState {
    std::mutex mutex;
    uint64_t lastFrame = UINT64_MAX;
    bool lastNormalize = false, lastPaired = false, lastMixture = false, lastGradient = false;
    DenoiseRun run{};
};

struct DenoiseBindings {
    org::modules::ModulePipeline pipeline;
    DenoiseStage stage = DenoiseStage::Temporal;
    org::DeclaredViewToken frame, noisyDiffuse, noisySpecular, variance, outputDiffuse, outputSpecular, guide, signature, gradient;
    std::array<org::DeclaredViewToken, 2> historyDiffuse{}, historySpecular{}, historyMoments{}, historyChange{}, surfaceHistory{}, mixtureHistory{};
};

class DenoisePass final : public org::TypedRenderGraphPass<DenoisePass, DenoiseRun, DenoiseBindings> {
public:
    DenoisePass(std::shared_ptr<const Shared> shared, DenoiseStage stage) : m_shared(std::move(shared)), m_stage(stage) {}

    DenoiseBindings Declare(org::PassBuilder& builder) {
        const auto& resources = *m_shared->resources;
        DenoiseBindings bindings{};
        bindings.stage = m_stage;
        const bool temporal = m_stage == DenoiseStage::Temporal;
        // The temporal pass compiled for this graph's resolution, its groupshared region sized for it. The downsample is fixed
        // per extension.
        std::vector<org::modules::PipelineShaderDefine> defines;
        if (temporal) defines.push_back({ L"DENOISE_DOWNSAMPLED", resources.downsample > 1u ? L"1" : L"0" });
        bindings.pipeline = m_shared->Declare(L"stochasticDenoise.hlsl", temporal ? L"StochasticDenoiseTemporalCS" : L"StochasticDenoiseSpatialCS",
            temporal ? "Stochastic.DenoiseTemporal.PSO" : "Stochastic.DenoiseSpatial.PSO", std::move(defines), false);
        bindings.frame = builder.ConstantBuffer(resources.frame).View();
        builder.ShaderResource(in::DiffuseAlbedo, in::NormalRoughness, in::SpecularAlbedo);
        builder.ShaderResource(org::Subresources(org::ResourceIdentifier{ in::LinearDepth }, org::Mip{ 0, 1 }));
        // History pairs are read and written by parity, so both of each are declared for unordered access.
        for (uint32_t index = 0; index < 2u; ++index) {
            bindings.historyDiffuse[index] = builder.UnorderedAccess(resources.historyDiffuse[index]).View();
            bindings.historySpecular[index] = builder.UnorderedAccess(resources.historySpecular[index]).View();
            bindings.historyChange[index] = builder.UnorderedAccess(resources.historyChange[index]).View();
            bindings.surfaceHistory[index] = builder.UnorderedAccess(resources.surfaceHistory[index]).View();
        }
        bindings.variance = builder.UnorderedAccess(resources.variance).View();
        bindings.noisyDiffuse = builder.ShaderResource(resources.noisyDiffuse).View();
        bindings.noisySpecular = builder.ShaderResource(resources.noisySpecular).View();
        // Bound whether or not Frame::normalize is on, so switching it is per frame.
        bindings.guide = builder.ShaderResource(resources.guide).View();
        if (temporal) {
            builder.ShaderResource(in::Motion);
            for (uint32_t index = 0; index < 2u; ++index) {
                bindings.historyMoments[index] = builder.UnorderedAccess(resources.historyMoments[index]).View();
                bindings.mixtureHistory[index] = builder.UnorderedAccess(resources.mixtureHistory[index]).View();
            }
            bindings.signature = builder.ShaderResource(resources.signature).View();
            if (resources.gradient) bindings.gradient = builder.UnorderedAccess(resources.gradient).View();
        }
        else {
            bindings.outputDiffuse = builder.UnorderedAccess(in::Diffuse).View();
            bindings.outputSpecular = builder.UnorderedAccess(in::Specular).View();
        }
        builder.PreferQueue(org::QueueKind::Compute);
        m_pipeline = bindings.pipeline;
        return bindings;
    }

    void Update(const org::UpdateExecutionContext& execution) override {
        const auto frame = m_shared->ReadFrame(execution.hostData);
        DenoiseRun run{};
        if (frame) run = MakeRun(*frame, false);
        std::scoped_lock lock(m_state.mutex);
        m_state.run = run;
    }
    void TakeFrameValues(const org::UpdateExecutionContext& execution) override {
        m_staged.reset();
        const auto frame = m_shared->ReadFrame(execution.hostData);
        if (frame && frame->stagedRun != UINT32_MAX) m_staged = MakeRun(*frame, true);
    }
    void Revision(std::vector<uint64_t>& out) const {
        org::modules::AppendPipelineRevision(out, m_pipeline);
        const DenoiseRun run = MakeFrame();
        org::modules::AppendRevisionRows(out, &run, 1u);
    }

    DenoiseRun Prepare(const DenoiseBindings&, const org::PassPrepareContext&) const { return MakeFrame(); }

    static void Record(const DenoiseBindings& bindings, const DenoiseRun& frame, org::PassRecordContext& recording) {
        if (frame.width == 0u || frame.height == 0u) return;
        // Each pair's [0] in its first slot and [1] in its second (the shaders swap them on odd frames).
        const auto pair = [&](MiscConstants& constants, uint32_t first, const std::array<org::DeclaredViewToken, 2>& views) {
            constants[first] = recording.Index(views[0]);
            constants[first + 1u] = recording.Index(views[1]);
        };
        MiscConstants constants{};
        constants[STOCHASTIC_ROOT_FRAME] = recording.Index(bindings.frame);
        constants[STOCHASTIC_ROOT_FLAGS] = frame.flags;
        constants[STOCHASTIC_ROOT_DOWNSAMPLE] = frame.downsample;
        constants[STOCHASTIC_ROOT_VARIANCE] = recording.Index(bindings.variance);
        constants[STOCHASTIC_ROOT_NOISY_DIFFUSE] = recording.Index(bindings.noisyDiffuse);
        constants[STOCHASTIC_ROOT_NOISY_SPECULAR] = recording.Index(bindings.noisySpecular);
        constants[STOCHASTIC_ROOT_GUIDE_SRV] = recording.Index(bindings.guide);
        pair(constants, STOCHASTIC_ROOT_HISTORY_DIFFUSE, bindings.historyDiffuse);
        pair(constants, STOCHASTIC_ROOT_HISTORY_SPECULAR, bindings.historySpecular);
        pair(constants, STOCHASTIC_ROOT_HISTORY_CHANGE, bindings.historyChange);
        pair(constants, STOCHASTIC_ROOT_SURFACE_HISTORY, bindings.surfaceHistory);
        if (bindings.stage == DenoiseStage::Temporal) {
            pair(constants, STOCHASTIC_ROOT_HISTORY_MOMENTS, bindings.historyMoments);
            pair(constants, STOCHASTIC_ROOT_MIXTURE, bindings.mixtureHistory);
            constants[STOCHASTIC_ROOT_SIGNATURE_SRV] = recording.Index(bindings.signature);
            if (bindings.gradient.layout) constants[STOCHASTIC_ROOT_GRADIENT] = recording.Index(bindings.gradient);
        }
        else {
            constants[STOCHASTIC_ROOT_OUTPUT_DIFFUSE] = recording.Index(bindings.outputDiffuse);
            constants[STOCHASTIC_ROOT_OUTPUT_SPECULAR] = recording.Index(bindings.outputSpecular);
        }
        org::modules::record::DispatchCompute(recording, bindings.pipeline, constants,
            (frame.width + STOCHASTIC_TILE_SIZE - 1u) / STOCHASTIC_TILE_SIZE, (frame.height + STOCHASTIC_TILE_SIZE - 1u) / STOCHASTIC_TILE_SIZE);
    }

private:
    DenoiseRun MakeFrame() const {
        if (m_staged) return *m_staged;
        std::scoped_lock lock(m_state.mutex);
        return m_state.run;
    }

    // Staged: the run frame.stagedRun of a new graph, whose history is valid from its second run on, and no bookkeeping.
    DenoiseRun MakeRun(const Frame& frame, bool staged) const {
        DenoiseRun run{};
        run.width = frame.width;
        run.height = frame.height;
        run.downsample = m_shared->resources->downsample;
        const bool normalize = frame.normalize;
        const bool paired = normalize && frame.paired;
        const bool mixture = normalize && frame.mixtureConfidence;
        const bool gradient = normalize && m_shared->resources->gradient && frame.visibilityGradient;
        if (normalize) run.flags |= STOCHASTIC_FLAG_NORMALIZE;
        if (paired) run.flags |= STOCHASTIC_FLAG_PAIRED;
        if (mixture) run.flags |= STOCHASTIC_FLAG_MIXTURE;
        if (gradient) run.flags |= STOCHASTIC_FLAG_GRADIENT;
        // Last frame's history is this pass's only if it ran the frame before, in the same domain (a history of radiance is no
        // history of ratios to the guide; without the paired ratio the change history holds no unshadowed estimate; without
        // light-mixture confidence no mixture history was kept).
        if (staged) {
            if (frame.stagedRun > 0u) run.flags |= STOCHASTIC_FLAG_HISTORY_VALID;
            return run;
        }
        std::scoped_lock lock(m_state.mutex);
        if (RanFrameBefore(m_state.lastFrame, frame) && m_state.lastNormalize == normalize && m_state.lastPaired == paired
            && m_state.lastMixture == mixture && m_state.lastGradient == gradient) {
            run.flags |= STOCHASTIC_FLAG_HISTORY_VALID;
        }
        m_state.lastFrame = frame.frameNumber;
        m_state.lastNormalize = normalize;
        m_state.lastPaired = paired;
        m_state.lastMixture = mixture;
        m_state.lastGradient = gradient;
        return run;
    }

    std::shared_ptr<const Shared> m_shared;
    DenoiseStage m_stage = DenoiseStage::Temporal;
    mutable DenoiseState m_state;
    std::optional<DenoiseRun> m_staged;
    org::modules::ModulePipeline m_pipeline;
};

// ---- The extension.

class Extension final : public org::IRenderGraphExtension {
public:
    explicit Extension(Options options) : m_options(std::move(options)) {
        if (!m_options.host) throw std::invalid_argument("stochastic::MakeExtension: no module host");
        m_pipelines = m_options.host->GetService<org::modules::IModulePipelineService>();
        if (!m_pipelines) throw std::invalid_argument("stochastic::MakeExtension: the host offers no pipeline service");
        org::modules::RegisterModuleShaderRoot(*m_pipelines, kShaderPrefix, m_options.shaderDirectory, { "stochastic::", "StochasticIn::" });
        if (!m_options.renderSize) throw std::invalid_argument("stochastic::MakeExtension: no render size");
    }

    void GatherStructuralPasses(org::RenderGraph& graph, std::vector<org::ExternalPassDesc>& passes) override {
        auto shared = std::make_shared<Shared>();
        shared->options = m_options;
        shared->pipelines = m_pipelines;
        shared->reference = m_options.reference;
        shared->accumulate = m_options.accumulate || m_options.reference;
        // The reference and the estimator's running average are compared without the denoiser.
        const bool denoise = m_options.denoise && !m_options.reference && !m_options.accumulate;
        const auto [width, height] = m_options.renderSize();
        shared->frameSize.SetSize(width, height);
        // The reference is the full-resolution ground truth. The estimator's running average keeps the sampling resolution:
        // each pixel averages the frames that sampled it, so it is compared with the reference pixel by pixel.
        const uint32_t downsample = m_options.reference ? 1u : std::clamp(m_options.downsample, 1u, 2u);
        // The estimator's slots: the most samples a sampled pixel takes. Reduced resolution takes twice the setting, at most
        // kMaxSamplesPerPixel; full resolution Options::samplesPerPixel.
        const uint32_t samples = std::clamp(m_options.samplesPerPixel, 1u, kMaxSamplesPerPixel);
        const uint32_t slotCapacity = m_options.reference ? 0u : downsample > 1u ? kMaxSamplesPerPixel : samples;
        shared->resources = Resources::Create(width, height, denoise, downsample, slotCapacity);
        std::shared_ptr<const Shared> constShared = shared;

        const auto add = [&](const char* name, std::shared_ptr<org::RenderPass> pass) {
            passes.push_back(org::ExternalPassDesc::Compute(name, std::move(pass)).At(m_options.insertPoint).Technique(m_options.techniquePath));
        };
        bool first = true;
        if (denoise) {
            // Named in the graph for hosts' captures (res::Guide).
            graph.RegisterResource(org::ResourceIdentifier{ res::Guide }, shared->resources->guide);
            add("StochasticGuidePass", std::make_shared<GuidePass>(constShared, std::exchange(first, false)));
        }
        if (!m_options.reference) {
            // Selection, the trace and shading. One state for the three, so they agree on each frame's flags.
            auto state = std::make_shared<SampleState>();
            add("StochasticSelectPass", std::make_shared<SamplePass>(constShared, SampleKernel::Select, state, std::exchange(first, false)));
            add("StochasticTracePass", std::make_shared<SamplePass>(constShared, SampleKernel::Trace, state, false));
            add("StochasticShadePass", std::make_shared<SamplePass>(constShared, SampleKernel::Shade, state, false));
        }
        else {
            add("StochasticReferencePass", std::make_shared<SamplePass>(constShared, SampleKernel::Reference,
                std::make_shared<SampleState>(), std::exchange(first, false)));
        }
        if (denoise) {
            add("StochasticDenoiseTemporalPass", std::make_shared<DenoisePass>(constShared, DenoiseStage::Temporal));
            add("StochasticDenoiseSpatialPass", std::make_shared<DenoisePass>(constShared, DenoiseStage::Spatial));
        }
    }

private:
    Options m_options;
    org::modules::IModulePipelineService* m_pipelines = nullptr;
};

} // namespace

std::unique_ptr<org::IRenderGraphExtension> MakeExtension(Options options) {
    return std::make_unique<Extension>(std::move(options));
}

} // namespace org::stochasticdi
