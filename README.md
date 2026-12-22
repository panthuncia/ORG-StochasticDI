# ORGStochasticLighting

Stochastic (MegaLights-style) direct lighting for OpenRenderGraph hosts. Per pixel it draws a few lights by importance from the
host's candidate lights, guided by last frame's visible lights. It traces one shadow ray per drawn light and shades through the
host's own BRDF. A guide (the unshadowed light) and a temporal and spatial denoiser accumulate the noisy light over the guide.
A brute-force reference takes every candidate and averages over frames, to check the estimator against.

The module owns the estimator, the denoiser and their resources. The host owns what a light is, what a surface is, how light
reflects, which lights may reach a point, and how to trace a visibility ray.

- `ORGStochasticLighting::StochasticLighting` (`include/StochasticLighting/StochasticLighting.h`):
  - `stochastic::MakeExtension(Options)` builds a graph extension. Its passes, in order at `Options::insertPoint`, are the guide
    (with the denoiser), the estimator's selection, trace and shading (or the reference), and the denoiser's temporal and spatial
    passes.
  - `stochastic::in::*` are the host resources the module imports by logical name. The host binds each one to its own resource
    through `org::ModuleBindings`. They are linear depth, motion, normal and roughness, diffuse and specular albedo (what the
    denoiser demodulates by), and the two outputs, `Diffuse` and `Specular`, which the host adds into its lighting.
  - `stochastic::res::Guide` names the guide texture in a built graph, for captures and diagnostics.

## What the host gives

**Each frame's `stochastic::Frame`**, carried in the frame's host data (`ORGModuleServices/Modules/HostFrame.h`: the host
makes it once, when it makes the host data). It holds the render size, frame number, primary camera and per-frame toggles
(guiding, guide normalization, mixture and visibility-gradient confidence, samples per pixel).

Through `stochastic::Options`:

- `host`: a module host. The passes declare their pipelines through its `IModulePipelineService`.
- `renderSize`: the resolution the resources are made at. It is read at each graph build. A frame of another size is skipped,
  with one error in the log: rebuild the graph when the render size changes.
- `insertPoint`: where the passes go. BasicRenderer places them before its deferred shading pass, which adds the output.
- `reference`, `accumulate`, `denoise`, `downsample`, `samplesPerPixel`: fixed per extension. Changing one means making a new
  extension.
- `declareSurface`, `declareLights`, `declareVisibility`: what the host's HLSL implementations read, declared on every pass that
  calls them. The host's HLSL and these declarations change together.
- `visibilityRootValues`: four root values for the visibility implementation (`STOCHASTIC_HOST_ROOT0..3`), such as a TLAS
  descriptor.
- `sceneRevision`: any change to its value restarts a running average (accumulation and the reference). The module tracks the
  camera itself.

Through three HLSL interfaces, resolved at compile time from the host's shader include path:

| File | Interface | What it provides |
|---|---|---|
| `StochasticHost/stochastic_lights.hlsli` | `stochastic.lights` | The light record type, its load, key, shape and incident radiance; a point or spot light's falloff and its derivative (the guide's far field); the candidate lights for a pixel and view depth (a run and its key, typically a light-grid froxel); a scan of directional lights. |
| `StochasticHost/stochastic_surface.hlsli` | `stochastic.surface` | The primary surface at a pixel (from the module's reconstructed position); its normal and albedo; a light's unshadowed diffuse and specular contribution; selection's cheap importance; the guide's terms. |
| `StochasticHost/stochastic_visibility.hlsli` | `stochastic.visibility` | `StochasticHostTraceVisibility(RayDesc, coneSpread)`: true where the ray is unoccluded. |

A kernel includes only the interfaces it uses: `STOCHASTIC_USES_LIGHTS`, `STOCHASTIC_USES_SURFACE` or `STOCHASTIC_USES_VISIBILITY`
before `include/stochasticCommon.hlsli`. That header documents each function's contract. BasicRenderer's implementations, in
`BasicRenderer/shaders/host/stochastic/stochastic_*.hlsli` (its canonical surface and OpenPBR light loop, its `LightInfo` table and light grid,
CLod's ray tracing scene), are a worked example.

With `Options::surfaceClasses`, the guide and selection compile twice, with `STOCHASTIC_SURFACE_CLASS` 1 and 2, and dispatch
both. The surface interface then also implements `bool StochasticHostSurfaceComplex(uint2 pixel)`. Class 1 takes the pixels for
which it is false, class 2 the rest; the guide splits by 8x8 group (a group with a complex pixel is class 2's), selection by
pixel. The host may compile a cheaper surface for class 1. The results are those of one dispatch.

With `Options::wideSurfaceClass` as well, selection compiles a third time, with `STOCHASTIC_SURFACE_CLASS` 3, and the surface
interface implements `bool StochasticHostSurfaceWide(uint2 pixel)`. While `Options::wideSurfaceActive` returns true, a third
dispatch takes the complex pixels for which it is true, and class 2 leaves them (`STOCHASTIC_FLAG_WIDE_SURFACES`). This lets the
host give class 2 a smaller surface than its widest pixels need. Selection's surface is the estimate's, so the wide pixels need
the full surface there. The guide keeps two classes, since it only guides.

The shading convention is Unreal's MegaLights. A light's contribution is its unshadowed contribution times the visibility of one
ray toward a point drawn uniformly from the solid angle its sphere subtends, or from a directional light's disc. So a lit,
unoccluded surface matches the host's unshadowed light exactly.

## Shaders

The host compiles the shaders at run time. `stochastic_stage_module_shaders(<target> <dir>)` stages them into `<dir>`, which the
module registers as its shader root, the `StochasticShaders/` include prefix (`stochastic::kShaderPrefix`), when the host passes
`<dir>` as `Options::shaderDirectory`. The host registers `StochasticHost/` (`stochastic::kHostShaderPrefix`) for its
implementations of the three interfaces. The staged layout:

- `<dir>/`: the kernels (`stochasticSelect.hlsl`, `stochasticTrace.hlsl`, `stochasticShade.hlsl`, `stochasticReference.hlsl`,
  `stochasticGuide.hlsl`, `stochasticDenoise.hlsl`).
- `<dir>/include/`: `stochasticCommon.hlsli` (the frame, inputs, random numbers, light shapes, shadow rays) and
  `stochasticSplit.hlsli` (what the estimator's kernels pass between them).
- `<dir>/RootConstants/`: `stochasticLightingRootConstants.h`, shared with the C++.

Every kernel is `cs_6_10` except the denoiser's. Pipeline state names are `Stochastic.<Kernel>.PSO`, so a host can override
defines per kernel. With surface classes, the class 2 pipelines are `Stochastic.Guide.Complex.PSO` and
`Stochastic.Select.Complex.PSO`.

`StochasticModuleBoundaryAudit` (ctest) fails if any file here includes a header other than the module's own, the module ABI
(`ORGModuleServices/`) and the three host interfaces, or names a host resource.

## Building

As a subdirectory of a host that already has `OpenRenderGraph::OpenRenderGraph` and `ORGModuleServices::ORGModuleServices`, or
on its own:

```powershell
cmake -S . -B build -DORGSTOCHASTIC_OPENRENDERGRAPH_DIR=<OpenRenderGraph> -DORGSTOCHASTIC_MODULE_SERVICES_DIR=<ORGModuleServices>
```

The defaults are `external/OpenRenderGraph` and `external/ORGModuleServices`.

The algorithm itself (selection, guiding, the denoiser, visibility gradients, the light-mixture signature, tuning knobs and
measurements) is documented in BasicRenderer's `docs/stochastic_lighting.md`.
