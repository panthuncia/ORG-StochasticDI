#pragma once

// Stochastic direct lighting for OpenRenderGraph hosts (MegaLights-style): per pixel, a few lights drawn by importance from the
// host's candidate lights (guided by last frame's visible lights), one shadow ray each, shaded through the host's own BRDF; a
// guide (the unshadowed light) and a temporal and spatial denoiser that accumulates the noisy light over the guide. A brute-force
// reference (every candidate, averaged over frames) checks the estimator.
//
// The module owns the estimator and the denoiser. The host owns what a light is, what a surface is, how light reflects, which
// lights may reach a point and how to trace a visibility ray. It gives those through three HLSL interfaces, resolved at compile
// time from its shader include path (README.md):
//   StochasticHost/stochastic_surface.hlsli     stochastic.surface     the surface at a pixel, a light's unshadowed contribution
//   StochasticHost/stochastic_lights.hlsli      stochastic.lights      light records and shapes, candidate lights, directional lights
//   StochasticHost/stochastic_visibility.hlsli  stochastic.visibility  one shadow ray
// and through the C++ below: the passes' declarations of what those implementations read, root values for the visibility
// implementation, a posted Frame, and the named inputs (in::) the host binds to its own resources (org::ModuleBindings).

#include <array>
#include <cstdint>
#include <filesystem>
#include <functional>
#include <memory>
#include <span>
#include <string_view>
#include <vector>

#include <ORGModuleServices/Modules/HostFrame.h>
#include <ORGModuleServices/Modules/ModulePipelineService.h>
#include <ORGModuleServices/Modules/SceneContracts.h>

#include "Render/RenderGraph/RenderGraphExtension.h"

namespace org { class RenderPassBuilder; using PassBuilder = RenderPassBuilder; }
namespace org::modules { class IModuleHost; }

namespace org::stochasticdi {

// The prefix the module's shaders are named and included under: its shader root.
inline constexpr std::string_view kShaderPrefix = "StochasticShaders/";
// The prefix of the host's implementations of the module's HLSL interfaces (stochastic_lights.hlsli, stochastic_surface.hlsli,
// stochastic_visibility.hlsli): the module's shaders include them under it, and the host registers it for the folder its
// implementations are in. README.md ("Host functions") lists what they define; the module's own trivial ones are staged under
// fallback/StochasticHost/.
inline constexpr std::string_view kHostShaderPrefix = "StochasticHost/";

// What the passes read of the host each frame: the host makes one per frame, when it makes the frame's host data, and carries it there
// (ORGModuleServices/Modules/HostFrame.h: its IHostExecutionData answers Get<std::shared_ptr<const org::stochasticdi::Frame>>()).
struct Frame {
    uint32_t width = 0, height = 0;        // the render resolution: every input and output is this size
    uint64_t frameNumber = 0;              // increments by one per frame: random sequences and history parity follow it
    org::modules::scene::Camera camera{};  // the primary camera (positions are rebuilt from linear depth through it)
    // The host's staged-recording run (a recording made ahead for a new graph's run stagedRun, whose history is valid from its
    // second run on); UINT32_MAX in a frame.
    uint32_t stagedRun = UINT32_MAX;
    // The camera cut to another place: last frame's history is not used.
    bool historyLost = false;

    // Per frame. Off by default where the host has no opinion.
    bool guiding = true;              // guide selection by last frame's per-tile visible lights
    bool normalize = true;            // with the denoiser: accumulate the noisy light over the guide (guide-normalized)
    bool paired = false;              // with normalize: the paired shadowed / unshadowed ratio (needs the exact guide)
    bool mixtureConfidence = true;    // with normalize: shorten the history where the light mixture changed
    bool visibilityGradient = true;   // with normalize: shorten the history where a light's visibility changed
    uint32_t samplesPerPixel = 2;     // lights drawn per sampled pixel (1 to kMaxSamplesPerPixel; doubled at downsample 2)
};

// The frame an update, preparation or execution context's host data carries; null when there is none. Any thread.
inline std::shared_ptr<const Frame> ReadFrame(const org::IHostExecutionData* hostData) {
    return org::modules::ReadHostFrame<Frame>(hostData);
}

inline constexpr uint32_t kMaxSamplesPerPixel = 4;
// Root constants the module reserves for the visibility implementation (stochastic.visibility reads them as
// STOCHASTIC_HOST_ROOT0..3): BasicRenderer puts its ray tracing scene's descriptors there.
inline constexpr uint32_t kHostRootValues = 4;

struct Options {
    // Required. The host's module services: the passes declare their pipelines through its IModulePipelineService.
    org::modules::IModuleHost* host = nullptr;
    // The folder the host staged the module's shaders in (stochastic_stage_module_shaders), which the module registers as its shader root (kShaderPrefix)
    // with the host's pipeline service. Empty: the host registered the root itself.
    std::filesystem::path shaderDirectory;
    // Required. The render resolution {width, height} the resources are made at, read at each graph build (a change of it
    // must rebuild the graph). Every Frame's width and height must equal it: the passes skip a frame of another size, leaving
    // the outputs as they were, and log an error the first time.
    std::function<std::array<uint32_t, 2>()> renderSize;
    // Where the passes go, in order (BasicRenderer: before its deferred shading pass, which adds the output).
    org::ExternalInsertPoint insertPoint;
    std::string techniquePath = "Lighting::Stochastic";

    // Fixed per extension (a change makes a new one).
    bool reference = false;      // the brute-force reference in place of the estimator (full resolution, averaged over frames)
    bool accumulate = false;     // the estimator keeps a running average while nothing changes, to compare with the reference
    bool denoise = true;         // the guide and the denoiser (not with the reference or accumulation)
    uint32_t downsample = 2;     // 2: one sampled pixel per 2x2 block a frame; 1: every pixel. The reference is always 1.
    uint32_t samplesPerPixel = 2;  // at downsample 1, the most samples Frame::samplesPerPixel may ask for (it sizes buffers)
    // The guide and selection run once per surface class: permutations with STOCHASTIC_SURFACE_CLASS 1 to surfaceClasses (at most
    // STOCHASTIC_MAX_SURFACE_CLASSES), each for the pixels whose class the host's StochasticHostSurfaceClass gives (README.md), so
    // the host can compile a cheap surface for most pixels and larger ones for the rest. The guide splits by 8x8 group (a group
    // is its highest class's), selection by pixel. Selection's surface is the estimate's, so a class's must hold every pixel
    // given it; the guide's only guides. Below 2: one dispatch, no classes.
    uint32_t surfaceClasses = 0;
    // Render thread, per frame: how many of the classes run, at least 1. The pixels of the others are the last running class's,
    // whose surface then stands in for theirs. Unset: all.
    std::function<uint32_t()> activeSurfaceClasses;
    // With surfaceClasses: the simple permutation guides every pixel, of whatever class, from what the host's simple
    // class loads there (a one-lobe stand-in, say). It changes the noise and not the mean, provided the stand-in's guide is
    // positive wherever the pixel's light is (a lobe whose guide is 0 is written as 0). While
    // Frame::paired is on, which needs the exact guide, the guide runs per class as selection does.
    bool simpleSurfaceGuides = false;

    // What the host's interface implementations read, declared on every pass that calls them. The host's HLSL and these change
    // together, which keeps "every name a shader reads is declared". declareSurface: stochastic.surface, on the guide,
    // selection and the reference. declareLights: stochastic.lights, on the guide, selection, the trace, shading and the
    // reference. declareVisibility: stochastic.visibility (with what its hits read: alpha-tested materials, say), on the
    // trace and the reference.
    std::function<void(org::PassBuilder&)> declareSurface, declareLights, declareVisibility;
    // Root values for the visibility implementation, written into STOCHASTIC_HOST_ROOT0..3 of the trace and the reference. Read
    // at preparation; a change of them records the passes again.
    std::function<void(std::span<uint32_t, kHostRootValues>)> visibilityRootValues;
    // Defines the trace's and the reference's kernels compile with for the visibility implementation (its hit test's variant,
    // say). Read each time they are declared, so a change takes effect at the next graph build. Unset: none.
    std::function<std::vector<org::modules::PipelineShaderDefine>()> visibilityDefines;
    // Whether the scene changed in a way that restarts a running average (accumulate, reference): any value change restarts it.
    // The camera is the module's own concern. Called once per frame, only while averaging.
    std::function<uint64_t(const org::IHostExecutionData*)> sceneRevision;
};

std::unique_ptr<org::IRenderGraphExtension> MakeExtension(Options options);

// The host resources the module imports, by logical name: the host binds each to its own resource, and the module's shaders
// read them by the same name (ResourceDescriptorIndex(StochasticIn::LinearDepth)).
namespace in {
    // R32 float: the view-space depth of the primary surface (distance along -Z), 0x7F7FFFFF (FLT_MAX) where there is none. Mip 0.
    inline constexpr std::string_view LinearDepth = "StochasticIn::LinearDepth";
    // RG float: screen motion in NDC, current minus previous.
    inline constexpr std::string_view Motion = "StochasticIn::Motion";
    // RGBA: the shading normal (world space, xyz, need not be unit) and perceptual roughness (w).
    inline constexpr std::string_view NormalRoughness = "StochasticIn::NormalRoughness";
    // RGB: what the denoiser divides diffuse and specular light by and multiplies back (the host's diffuse albedo and specular
    // reflectance at normal incidence; must agree with stochastic.surface's StochasticHostSurfaceAlbedo).
    inline constexpr std::string_view DiffuseAlbedo = "StochasticIn::DiffuseAlbedo";
    // SpecularAlbedo is stored square-root encoded (the module squares it), so an 8-bit target keeps small F0 values.
    inline constexpr std::string_view SpecularAlbedo = "StochasticIn::SpecularAlbedo";
    // RGBA16F, written: the shadowed direct light, diffuse and specular, at render resolution. The host adds them.
    inline constexpr std::string_view Diffuse = "StochasticIn::Diffuse";
    inline constexpr std::string_view Specular = "StochasticIn::Specular";
} // namespace in

// The module's own resources a host may look up in a built graph (captures, diagnostics).
namespace res {
    // With the denoiser: the guide, R32G32 float, the demodulated unshadowed diffuse (r) and specular (g) luminance.
    inline constexpr std::string_view Guide = "Stochastic::Guide";
} // namespace res

} // namespace org::stochasticdi
