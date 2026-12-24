# Compiles every pipeline the module declares against its own fallback host interfaces (shaders/fallback/StochasticHost/) and
# nothing else, so the fallback, and with it README.md's list of host functions, stays complete. Run as:
#   cmake -DDXC=<dxc> -DMODULE_ROOT=<this module's folder> -DMODULE_SERVICES_SHADERS=<ORGModuleServices>/shaders
#         -DWORK_DIR=<scratch folder> -P <this file>
#
# DXC must know shader model 6.10 (1.10 or later): the kernels that include a host interface target it. The shaders are staged
# into WORK_DIR as a host stages them, and that folder is the whole include path. No GPU is needed.

foreach(_required MODULE_ROOT MODULE_SERVICES_SHADERS WORK_DIR)
    if(NOT ${_required})
        message(FATAL_ERROR "StochasticFallbackCompileTest: ${_required} is not set")
    endif()
endforeach()
if(NOT DXC)
    message(FATAL_ERROR "StochasticFallbackCompileTest: DXC is not set. Pass -DDXC=<path of dxc>, version 1.10 or later.")
endif()
if(NOT EXISTS "${DXC}")
    message(FATAL_ERROR "StochasticFallbackCompileTest: there is no dxc at \"${DXC}\". Pass -DDXC=<path of dxc>, version 1.10 or later.")
endif()
if(NOT EXISTS "${MODULE_SERVICES_SHADERS}/Modules/orgModuleAbi.hlsli")
    message(FATAL_ERROR "StochasticFallbackCompileTest: \"${MODULE_SERVICES_SHADERS}\" is not ORGModuleServices' shaders folder")
endif()

# The pipelines, as src/StochasticLighting.cpp declares them: <file>|<entry>|<shader model>[|<define>...].
set(_pipelines
    "stochasticGuide.hlsl|StochasticGuideCS|cs_6_10"
    "stochasticGuide.hlsl|StochasticGuideCS|cs_6_10|STOCHASTIC_SURFACE_CLASS=1"
    "stochasticGuide.hlsl|StochasticGuideCS|cs_6_10|STOCHASTIC_SURFACE_CLASS=2"
    "stochasticGuide.hlsl|StochasticGuideCS|cs_6_10|STOCHASTIC_SURFACE_CLASS=2|STOCHASTIC_WIDE_SURFACE_CLASS=1"
    "stochasticGuide.hlsl|StochasticGuideCS|cs_6_10|STOCHASTIC_SURFACE_CLASS=3|STOCHASTIC_WIDE_SURFACE_CLASS=1"
    # Not a pipeline of its own: a host's define override (README.md, "Shaders") that alone calls StochasticHostSurfaceWithNormal.
    "stochasticGuide.hlsl|StochasticGuideCS|cs_6_10|STOCHASTIC_GUIDE_FAR_FIELD=0|STOCHASTIC_GUIDE_NORMAL=1"
    "stochasticSelect.hlsl|StochasticSelectCS|cs_6_10"
    "stochasticSelect.hlsl|StochasticSelectCS|cs_6_10|STOCHASTIC_SURFACE_CLASS=1"
    "stochasticSelect.hlsl|StochasticSelectCS|cs_6_10|STOCHASTIC_SURFACE_CLASS=2"
    "stochasticSelect.hlsl|StochasticSelectCS|cs_6_10|STOCHASTIC_SURFACE_CLASS=1|STOCHASTIC_WIDE_SURFACE_CLASS=1"
    "stochasticSelect.hlsl|StochasticSelectCS|cs_6_10|STOCHASTIC_SURFACE_CLASS=2|STOCHASTIC_WIDE_SURFACE_CLASS=1"
    "stochasticSelect.hlsl|StochasticSelectCS|cs_6_10|STOCHASTIC_SURFACE_CLASS=3|STOCHASTIC_WIDE_SURFACE_CLASS=1"
    "stochasticTrace.hlsl|StochasticTraceArgsCS|cs_6_10"
    "stochasticTrace.hlsl|StochasticTraceCS|cs_6_10"
    "stochasticTrace.hlsl|StochasticTraceGradientCS|cs_6_10"
    "stochasticShade.hlsl|StochasticShadeCS|cs_6_10"
    "stochasticShade.hlsl|StochasticShadeCS|cs_6_10|STOCHASTIC_SHADE_PAIRED=1"
    "stochasticReference.hlsl|StochasticReferenceCS|cs_6_10"
    "stochasticDenoise.hlsl|StochasticDenoiseTemporalCS|cs_6_6|DENOISE_DOWNSAMPLED=0"
    "stochasticDenoise.hlsl|StochasticDenoiseTemporalCS|cs_6_6|DENOISE_DOWNSAMPLED=1"
    "stochasticDenoise.hlsl|StochasticDenoiseSpatialCS|cs_6_6")

# A kernel added to the module and not to the list above fails here rather than going untested.
file(READ "${MODULE_ROOT}/src/StochasticLighting.cpp" _source)
string(REGEX MATCHALL "L\"Stochastic[A-Za-z]+CS\"" _declared "${_source}")
list(REMOVE_DUPLICATES _declared)
if(NOT _declared)
    message(FATAL_ERROR "StochasticFallbackCompileTest: found no entry point in src/StochasticLighting.cpp")
endif()
foreach(_name IN LISTS _declared)
    string(REGEX REPLACE "^L\"(.*)\"$" "\\1" _entry "${_name}")
    if(NOT "${_pipelines}" MATCHES "\\|${_entry}\\|")
        message(FATAL_ERROR "StochasticFallbackCompileTest: src/StochasticLighting.cpp declares ${_entry}, which this test does not compile")
    endif()
endforeach()

# Stage the shaders as a host does. The folder is made anew, so a file the module dropped cannot satisfy an include.
file(REMOVE_RECURSE "${WORK_DIR}/include" "${WORK_DIR}/out")
set(_stage "${WORK_DIR}/include/StochasticShaders")
file(GLOB _kernels "${MODULE_ROOT}/shaders/*.hlsl")
file(COPY ${_kernels} "${MODULE_ROOT}/shaders/include" "${MODULE_ROOT}/shaders/fallback" "${MODULE_ROOT}/include/ORGStochasticDI/RootConstants"
    DESTINATION "${_stage}")
file(COPY "${MODULE_SERVICES_SHADERS}/Modules" DESTINATION "${WORK_DIR}/include/ORGModuleServices")
file(MAKE_DIRECTORY "${WORK_DIR}/out")

# The fallback may read the module's own inputs only: any other name would be a resource its user has to provide.
file(GLOB _fallbacks "${_stage}/fallback/StochasticHost/*.hlsli")
foreach(_file IN LISTS _fallbacks)
    file(READ "${_file}" _text)
    string(REGEX MATCHALL "ResourceDescriptorIndex\\([^)]*\\)" _slots "${_text}")
    foreach(_slot IN LISTS _slots)
        if(NOT _slot MATCHES "\\([ ]*StochasticIn::")
            message(FATAL_ERROR "StochasticFallbackCompileTest: ${_file} reads a resource that is not the module's: ${_slot}")
        endif()
    endforeach()
endforeach()

# A host's program compiler rewrites each named slot, ResourceDescriptorIndex(<name>), to one of the module ABI's root constants.
# One constant stands for all of them here: which descriptor it is does not matter to a compile.
set(_common -HV 2021 -I "${WORK_DIR}/include" -I "${_stage}/fallback"
    -D "ResourceDescriptorIndex(name)=ResourceDescriptorIndex0" -D "OptionalResourceDescriptorIndex(name)=ResourceDescriptorIndex0")

set(_failures "")
set(_index 0)
foreach(_pipeline IN LISTS _pipelines)
    string(REPLACE "|" ";" _defines "${_pipeline}")
    list(POP_FRONT _defines _file _entry _target)
    list(TRANSFORM _defines PREPEND "-D")
    execute_process(
        COMMAND "${DXC}" -T ${_target} -E ${_entry} ${_defines} ${_common} -Fo "${WORK_DIR}/out/${_index}.dxil" "${_stage}/${_file}"
        RESULT_VARIABLE _result
        OUTPUT_VARIABLE _output
        ERROR_VARIABLE _output)
    if(NOT _result EQUAL 0 AND _output MATCHES "unable to parse shader model|invalid profile")
        message(FATAL_ERROR "StochasticFallbackCompileTest: \"${DXC}\" does not know shader model ${_target}. Pass -DDXC=<path of dxc>, version 1.10 or later.")
    endif()
    if(NOT _result EQUAL 0 OR NOT EXISTS "${WORK_DIR}/out/${_index}.dxil")
        string(SUBSTRING "${_output}" 0 2000 _output)
        string(APPEND _failures "${_pipeline} (dxc: ${_result})\n${_output}\n")
        message(STATUS "failed: ${_pipeline}")
    else()
        message(STATUS "compiled: ${_pipeline}")
    endif()
    math(EXPR _index "${_index} + 1")
endforeach()

if(_failures)
    message(FATAL_ERROR "StochasticFallbackCompileTest: the module does not compile against its fallback host interfaces:\n${_failures}")
endif()
message(STATUS "Stochastic lighting: ${_index} pipelines compile against the fallback host interfaces alone")
