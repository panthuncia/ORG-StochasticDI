# ORGStochasticLighting

Stochastic (MegaLights-style) direct lighting for OpenRenderGraph hosts. Per pixel it draws a few lights by importance from the
host's candidate lights, guided by last frame's visible lights. It traces one shadow ray per drawn light and shades through the
host's own BRDF. A guide (the unshadowed light) and a temporal and spatial denoiser accumulate the noisy light over the guide.
A brute-force reference takes every candidate and averages over frames, to check the estimator against.

The module owns the estimator, the denoiser and their resources. The host owns what a light is, what a surface is, how light
reflects, which lights may reach a point, and how to trace a visibility ray.

- `ORGStochasticLighting::StochasticLighting` (`include/ORGStochasticDI/StochasticLighting.h`):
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
before `include/stochasticCommon.hlsli`. [Host functions](#host-functions) lists everything the files must define, and
`shaders/fallback/StochasticHost/` implements all of it trivially. BasicRenderer's implementations, in
`BasicRenderer/shaders/host/stochastic/stochastic_*.hlsli` (its canonical surface and OpenPBR light loop, its `LightInfo` table and light grid,
CLod's ray tracing scene), are a worked example.

With `Options::surfaceClasses` (2 to 6), the guide and selection compile once per class, with `STOCHASTIC_SURFACE_CLASS` 1 up,
and dispatch each. The surface interface then also implements `uint StochasticHostSurfaceClass(uint2 pixel)`, which gives each
pixel's class; the guide splits by 8x8 group (a group is its highest class's), selection by pixel. So the host can compile a cheap
surface for most pixels and larger ones for the rest, with the results of one dispatch. `Options::activeSurfaceClasses` says, per
frame, how many of them run: put the classes that are rarely needed last, and pixels of a class that does not run are the last
running one's. Selection's surface is the estimate's, so a class's surface must hold every pixel given it. The guide only guides:
with `STOCHASTIC_SURFACE_GUIDES` defined, the host may compile a smaller one.

With `Options::simpleSurfaceGuides`, class 1's guide takes every pixel, and the host's class 1 surface must load something
sensible for a complex pixel too. Its guide must still be positive wherever the pixel's light is (light transmitted from behind
included): a lobe whose guide is 0 is written as 0. The guide's value then changes only the noise. The paired ratio (`Frame::paired`) needs the
exact guide, so while it is on the guide runs per class.

The shading convention is Unreal's MegaLights. A light's contribution is its unshadowed contribution times the visibility of one
ray toward a point drawn uniformly from the solid angle its sphere subtends, or from a directional light's disc. So a lit,
unoccluded surface matches the host's unshadowed light exactly.

## Host functions

What the host's three files must define: 3 types, 25 functions and 1 macro, all of them called by name from the module's kernels.
Each file is included after the module's own definitions, so it can use `StochasticLightShape`, `StochasticCandidates`,
`StochasticLuminance`, the `StochasticLoad*` input readers and `STOCHASTIC_PI`.

**Conventions**
- Positions, directions and normals are in world space unless named otherwise. View space is right-handed and looks along -Z.
- The unit is the metre, by the module's constants: a light's least radius is 0.01, a shadow ray starts `max(0.05, 0.002 x distance
  to the camera)` off the surface and ends at least 0.01 short of its light, and a directional light's ray is 100000 long. A host with
  another unit gets leaks or detached shadows.
- Radiance and irradiance are in the host's own units: the outputs are what the host's functions return, scaled. "Incident" below
  is the light arriving at a point from one light, distance falloff and spot cone included, before the BRDF and the cosine.
- A light index has 20 bits (at most 1048576 lights).
- A function that returns `bool` must still write its `out` parameters: zero when it returns false.

The "Called by" columns name the kernels: G guide, S selection, T trace (with the visibility gradients), H shading, R reference.
"Needed by" the compiler is wider: HLSL checks every function a kernel includes, called or not, so a host defines all that is not marked
optional.

### `stochastic_lights.hlsli`

`struct StochasticHostLight` (or a macro naming the host's own type): one light's record. It is copied by value, so keep it small.

| Function | What it returns | Called by |
|---|---|---|
| `StochasticHostLight StochasticHostLoadLight(uint lightIndex)` | The light's record. The index can be last frame's (the visible lists and the gradients keep some), so any index handed out must stay readable after its light is gone. | G S T H R |
| `uint StochasticHostLightKey(StochasticHostLight light)` | A value that changes when the index is given to another light, such as a generation counter. The low 8 bits are compared. A host that never reuses an index returns 0. | G S T H |
| `bool StochasticHostLightIsDirectional(StochasticHostLight light)` | Whether the light is directional. It must agree with the shape's `kind`. | G S |
| `bool StochasticHostLightCastsShadow(StochasticHostLight light)` | Whether to trace rays to it. Without, it counts as visible. | S T R |
| `StochasticLightShape StochasticHostLightShape(StochasticHostLight light)` | What the shadow rays aim at. Point and spot lights: `kind` `STOCHASTIC_LIGHT_POINT`, `position` and `sourceRadius` (world units). Directional: `kind` `STOCHASTIC_LIGHT_DIRECTIONAL`, `direction` (unit, toward the light) and `halfAngle` (the disc's angular radius, radians). Zero the rest. | G S T R |
| `float3 StochasticHostIncidentRadiance(StochasticHostLight light, float3 position)` | The incident light at `position`, 0 out of range. | G, for point and spot lights, at a pixel group's centre |
| `void StochasticHostLightFalloff(StochasticHostLight light, float3 unitToLight, float distanceSquared, out float3 intensity, out float falloff, out float falloffDerivative)` | The incident light split in two: `intensity * falloff` equals `StochasticHostIncidentRadiance`. `intensity` holds the colour and the spot cone toward `-unitToLight`; `falloff` depends on the distance alone, range window included; `falloffDerivative` is its derivative in `distanceSquared` (not in the distance), so 0 or less. | G, for point and spot lights far from their pixel group |
| `StochasticCandidates StochasticHostCandidates(uint2 pixel, float viewZ)` | The lights that may reach the surface at this pixel, whose view-space z is `viewZ` (negative in front of the camera): entries `first` to `first + count - 1` of the host's list. Every light that can contribute must be there, once, the directional ones included; one that is missing is lost. Pixels with the same `key` must have the same `first` and `count`. Keep keys below 2^26 - 1. A light grid returns its cell's run and index. | G S R |
| `uint StochasticHostCandidateLight(uint position)` | The light index at an entry of that list, `position` counted from the list's start (not the run's). | G S R |
| `uint StochasticHostDirectionalScanCount()` | How many entries the directional scan has; 0 without directional lights. | S, where a run has more than 24 lights and only some are drawn |
| `bool StochasticHostDirectionalScan(uint i, out uint lightIndex)` | Entry `i` of the scan: true with a directional light's index, or false for an entry to skip. So a host with a list of its directional lights returns them, and one without can walk all of its lights. Each directional light comes up once. | S, as above |

### `stochastic_surface.hlsli`

`struct StochasticHostSurface`: what the host needs to light a pixel. Only numeric members (the module zeroes it with a cast), and as
few as possible: it is live through selection's and the guide's loops.

`struct StochasticHostGuideContext`: what the guide's term needs once per pixel. A host with nothing to keep gives it one unused
member.

| Function | What it returns | Called by |
|---|---|---|
| `bool StochasticHostLoadSurface(uint2 pixel, float3 positionVS, float3 positionWS, float3 viewDirWS, out StochasticHostSurface surface)` | The primary surface. The module gives its position, rebuilt from linear depth, in view and world space, and the unit direction from the surface toward the camera. False where the host has no surface for this lighting: the pixel is then background. It is not called where linear depth is `FLT_MAX`. | G S R |
| `float3 StochasticHostSurfaceNormal(StochasticHostSurface surface)` | The shading normal, unit. Shadow rays start along it. | G S R |
| `void StochasticHostSurfaceAlbedo(StochasticHostSurface surface, out float3 diffuse, out float3 specular)` | What the denoiser demodulates by, linear. It must equal the inputs at the pixel: `StochasticIn::DiffuseAlbedo`, and the square of `StochasticIn::SpecularAlbedo`. Otherwise the denoised light is off by their ratio. | G |
| `bool StochasticHostEvaluateLight(StochasticHostSurface surface, StochasticHostLight light, out float3 diffuse, out float3 specular)` | The light's unshadowed contribution: BRDF times cosine times incident light, in two lobes. False where the light does not reach. This is the estimate's value. | S R |
| `bool StochasticHostLightImportance(StochasticHostSurface surface, StochasticHostLight light, out float value)` | A cheap stand-in for the luminance of that contribution, in the same units. False (or 0) where it cannot contribute. It decides only how often a light is drawn, so a poor one costs noise, but it must be positive wherever the contribution is: a light at 0 is never drawn and its light is lost. | S, for every candidate |
| `StochasticHostGuideContext StochasticHostMakeGuideContext(StochasticHostSurface surface)` | The pixel's context for the two functions below. | G, once a pixel |
| `bool StochasticHostGuideFast(StochasticHostSurface surface, bool farField)` | Whether this surface may take a cheaper guide term, passed on as `fast`. `farField`: asked for a pixel whose distant lights are summed into one, rather than one that walks every light. Without a cheaper term, return false. | G |
| `bool StochasticHostSurfaceTransmits(StochasticHostSurface surface)` | Whether light from behind the surface can reach the viewer. The far field then keeps the lights below the surface's horizon. Without transmission, return false. | G, in froxels of many lights |
| `bool StochasticHostEvaluateLightGuide(StochasticHostSurface surface, StochasticHostGuideContext context, StochasticHostLight light, bool fast, out float3 diffuse, out float3 specular, out float3 incident, out float3 toLight)` | As `StochasticHostEvaluateLight`, for the guide, and the light's `incident` light at the surface and unit direction `toLight`. An approximation is fine if it is deterministic, positive where the contribution is, and has its pixel-scale detail. `Frame::paired` needs the exact contribution. | G |
| `void StochasticHostEvaluateDirectionalGuide(StochasticHostSurface surface, StochasticHostGuideContext context, float3 toLight, float radiance, bool fast, out float3 diffuse, out float3 specular)` | The same term for a white directional light of incident light `radiance` in each channel, from the unit direction `toLight`: many distant lights as one. | G |
| `uint StochasticHostSurfaceClass(uint2 pixel)` | **Optional**: only with `Options::surfaceClasses`. The pixel's class, from 1. The pixel may be background. | G S |
| `StochasticHostSurface StochasticHostSurfaceWithNormal(StochasticHostSurface surface, float3 normal)` | **Optional**: only where a host compiles the guide with `STOCHASTIC_GUIDE_NORMAL` 1 and `STOCHASTIC_GUIDE_FAR_FIELD` 0. The surface with another unit normal. | G |

The file sees `STOCHASTIC_SURFACE_CLASS` (undefined without surface classes) and may compile a smaller surface by it.

### `stochastic_visibility.hlsli`

| Function | What it returns | Called by |
|---|---|---|
| `bool StochasticHostTraceVisibility(RayDesc ray, float coneSpread)` | True where the ray reaches `TMax` unoccluded. The module has offset the origin, `TMin` is 0, `Direction` is unit, and `TMax` ends short of the light. `coneSpread` is a pixel's angular size (radians; the ray's footprint is `coneSpread` times the distance), for choosing alpha-test mips. A partly transparent occluder can return true with the probability of its transmittance. | T R |

The file may read four root constants, `STOCHASTIC_HOST_ROOT0` to `3`, which `Options::visibilityRootValues` fills, and sees the defines
of `Options::visibilityDefines`.

### The camera

`Frame::camera` is ORGModuleServices' whole `scene::Camera`. The kernels read `viewInverse`, `projection`, `projectionInverse`, `prevView` and
`viewProjection`; accumulation and the reference restart when `view` or `unjitteredProjection` changes. The projection must be a
symmetric perspective.

### The fallback

`shaders/fallback/StochasticHost/` is the module's own implementation of the three files, for a host that has nothing better yet and as a
template: a Lambert surface under one directional sun, with nothing occluded. It reads no host resource, only the module's inputs.
The sun is compiled in (`STOCHASTIC_FALLBACK_SUN_DIRECTION`, `_IRRADIANCE` and `_HALF_ANGLE`). To run on it, point the host prefix at the
staged folder and declare what its surface reads:

```cpp
org::modules::RegisterModuleShaderRoot(pipelines, org::stochasticdi::kHostShaderPrefix, stagedShaders / "fallback" / "StochasticHost");
options.declareSurface = [](org::PassBuilder& builder) {
    namespace in = org::stochasticdi::in;
    builder.ShaderResource(in::NormalRoughness, in::DiffuseAlbedo, in::SpecularAlbedo);
};
```

Then replace one file at a time: visibility first gives real shadows, lights next, and the surface last. `StochasticFallbackCompileTest`
(ctest, no GPU) compiles every pipeline of the module against the fallback alone, so a host function that is missing from it fails there.
It needs a dxc that knows shader model 6.10.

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
- `<dir>/fallback/StochasticHost/`: the fallback host files.

Every kernel is `cs_6_10` except the denoiser's. Waves of any size give a correct image, and 16 lanes or more are what the
kernels are made for: with fewer the guide evaluates every light of a froxel per pixel, without its far field, and with 4 the
visible lists miss some lights, which adds noise. Pipeline state names are `Stochastic.<Kernel>.PSO`, so a host can override
defines per kernel. With surface classes, class N's pipelines, from 2, are `Stochastic.Guide.ClassN.PSO` and
`Stochastic.Select.ClassN.PSO`.

`StochasticModuleBoundaryAudit` (ctest) fails if any file here includes a header other than the module's own, the module ABI
(`ORGModuleServices/`) and the three host interfaces, or names a host resource.

## Building

As a subdirectory of a host that already has `OpenRenderGraph::OpenRenderGraph` and `ORGModuleServices::ORGModuleServices`, or
on its own:

```powershell
cmake -S . -B build -DORG_MODULE_SERVICES_DIR=<ORGModuleServices> -DCMAKE_TOOLCHAIN_FILE=<vcpkg>/scripts/buildsystems/vcpkg.cmake
```

OpenRenderGraph, BasicRHI, BasicTelemetry and tree-sitter-hlsl are looked for beside ORGModuleServices. When they are elsewhere, name them with
`ORG_OPENRENDERGRAPH_DIR`, `ORG_BASICRHI_DIR`, `ORG_BASIC_TELEMETRY_DIR` and `ORG_MODULE_SERVICES_TREE_SITTER_HLSL_DIR`. These variables are the same
for every ORG module, and work in a host's build too. All of them are at `https://github.com/panthuncia/<name>`. Their packages, as vcpkg names them: spdlog,
flecs, boost-container-hash, directxmath, directx-headers, vulkan-headers (also with the Vulkan backend off), tracy, tbb and tree-sitter.

`ORGSTOCHASTIC_BUILD_TESTS` builds the tests: on by default on its own, off in a host.

The algorithm itself (selection, guiding, the denoiser, visibility gradients, the light-mixture signature, tuning knobs and
measurements) is documented in BasicRenderer's `docs/stochastic_lighting.md`.
