# ORGStochasticLighting: stochastic (MegaLights-style) direct lighting for OpenRenderGraph hosts. It builds as a subdirectory of
# a host (BasicRenderer adds it) or on its own.
#
# Target ORGStochasticLighting::StochasticLighting: stochastic::MakeExtension (ORGStochasticDI/StochasticLighting.h) adds the
# guide, the estimator's selection, trace and shading (or the brute-force reference) and the denoiser. Its C++ includes
# OpenRenderGraph, ORGModuleServices and its own headers; its shaders include each other, the module ABI (ORGModuleServices/)
# and the host's three interface implementations (StochasticHost/stochastic_*.hlsli, on the host's include path).
cmake_minimum_required(VERSION 3.21)

if(CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
    project(ORGStochasticLighting LANGUAGES C CXX)
    enable_testing()
endif()

# OpenRenderGraph and ORGModuleServices: the host's targets, or the source trees ORG_OPENRENDERGRAPH_DIR and ORG_MODULE_SERVICES_DIR
# name (the same two variables for every ORG module).
if(NOT TARGET ORGModuleServices::ORGModuleServices)
    set(ORG_MODULE_SERVICES_DIR "" CACHE PATH "ORGModuleServices source tree")
    if(NOT EXISTS "${ORG_MODULE_SERVICES_DIR}/cmake/OrgModule.cmake")
        message(FATAL_ERROR "ORGStochasticLighting needs ORGModuleServices, and there is no target ORGModuleServices::ORGModuleServices. Either add "
            "OpenRenderGraph and ORGModuleServices to the build before ORGStochasticLighting, or set ORG_MODULE_SERVICES_DIR to its source tree "
            "(https://github.com/panthuncia/ORGModuleServices); it is \"${ORG_MODULE_SERVICES_DIR}\".")
    endif()
    set(ORG_MODULE_SERVICES_CMAKE_DIR "${ORG_MODULE_SERVICES_DIR}/cmake")
endif()
include("${ORG_MODULE_SERVICES_CMAKE_DIR}/OrgModule.cmake")
org_module_dependencies(ORGStochasticLighting)

add_library(ORGStochasticLighting STATIC
    include/ORGStochasticDI/StochasticLighting.h
    include/ORGStochasticDI/RootConstants/stochasticLightingRootConstants.h
    src/StochasticFrameCheck.h
    src/StochasticResources.h
    src/StochasticResources.cpp
    src/StochasticLighting.cpp)
add_library(ORGStochasticLighting::StochasticLighting ALIAS ORGStochasticLighting)
set_target_properties(ORGStochasticLighting PROPERTIES CXX_STANDARD 23 CXX_STANDARD_REQUIRED ON)
target_include_directories(ORGStochasticLighting PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/include")
target_link_libraries(ORGStochasticLighting PUBLIC OpenRenderGraph::OpenRenderGraph ORGModuleServices::ORGModuleServices)
if(MSVC)
    target_compile_options(ORGStochasticLighting PRIVATE /Zc:preprocessor /EHsc)
endif()

# The shaders. A host compiles them at run time from the folder stochastic_stage_module_shaders stages them into, registered
# as the "StochasticShaders/" include prefix:
#   <dir>/                the kernels (pipelines name them StochasticShaders/stochasticSelect.hlsl, ...)
#   <dir>/include/        stochasticCommon.hlsli, stochasticSplit.hlsli
#   <dir>/RootConstants/  stochasticLightingRootConstants.h (shared with the C++)
#   <dir>/fallback/       StochasticHost/, the module's own implementations of the host's interfaces
set(STOCHASTIC_SHADER_FILES
    "${CMAKE_CURRENT_LIST_DIR}/shaders/stochasticDenoise.hlsl"
    "${CMAKE_CURRENT_LIST_DIR}/shaders/stochasticGuide.hlsl"
    "${CMAKE_CURRENT_LIST_DIR}/shaders/stochasticReference.hlsl"
    "${CMAKE_CURRENT_LIST_DIR}/shaders/stochasticSelect.hlsl"
    "${CMAKE_CURRENT_LIST_DIR}/shaders/stochasticShade.hlsl"
    "${CMAKE_CURRENT_LIST_DIR}/shaders/stochasticTrace.hlsl")
set(STOCHASTIC_SHADER_INCLUDE_FILES
    "${CMAKE_CURRENT_LIST_DIR}/shaders/include/stochasticCommon.hlsli"
    "${CMAKE_CURRENT_LIST_DIR}/shaders/include/stochasticSplit.hlsli")
set(STOCHASTIC_ROOT_CONSTANT_FILES
    "${CMAKE_CURRENT_LIST_DIR}/include/ORGStochasticDI/RootConstants/stochasticLightingRootConstants.h")
# The module's own implementations of the host's interfaces, for a host that has nothing better yet (README.md, "Host functions").
set(STOCHASTIC_SHADER_FALLBACK_FILES
    "${CMAKE_CURRENT_LIST_DIR}/shaders/fallback/StochasticHost/stochastic_lights.hlsli"
    "${CMAKE_CURRENT_LIST_DIR}/shaders/fallback/StochasticHost/stochastic_surface.hlsli"
    "${CMAKE_CURRENT_LIST_DIR}/shaders/fallback/StochasticHost/stochastic_visibility.hlsli")
target_sources(ORGStochasticLighting PRIVATE ${STOCHASTIC_SHADER_FILES} ${STOCHASTIC_SHADER_INCLUDE_FILES} ${STOCHASTIC_SHADER_FALLBACK_FILES})
set_source_files_properties(${STOCHASTIC_SHADER_FILES} ${STOCHASTIC_SHADER_INCLUDE_FILES} ${STOCHASTIC_SHADER_FALLBACK_FILES} PROPERTIES HEADER_FILE_ONLY ON)
org_module_shader_files(Stochastic "" ${STOCHASTIC_SHADER_FILES})
org_module_shader_files(Stochastic "include" ${STOCHASTIC_SHADER_INCLUDE_FILES})
org_module_shader_files(Stochastic "RootConstants" ${STOCHASTIC_ROOT_CONSTANT_FILES})
org_module_shader_files(Stochastic "fallback/StochasticHost" ${STOCHASTIC_SHADER_FALLBACK_FILES})

# stochastic_stage_module_shaders(<target> <stage dir>): stages the shaders into <stage dir> before <target> builds.
function(stochastic_stage_module_shaders target stage_dir)
    org_module_stage_shaders(Stochastic "${target}" "${stage_dir}")
endfunction()

# The boundary: nothing here includes a host's or another module's headers, or names a host resource.
org_module_switch(ORGSTOCHASTIC_BUILD_TESTS "Build ORGStochasticLighting's tests")
if(ORGSTOCHASTIC_BUILD_TESTS)
    # Every pipeline compiled against the fallback interfaces alone. Left out without a DXC to compile with.
    find_program(ORGSTOCHASTIC_DXC dxc HINTS "${ORG_RUNTIME_DIR}" "${CMAKE_CURRENT_LIST_DIR}/../../BasicRenderer" DOC "dxc 1.10 or later, for StochasticFallbackCompileTest")
    if(ORGSTOCHASTIC_DXC)
        add_test(NAME StochasticFallbackCompileTest
            COMMAND "${CMAKE_COMMAND}"
                "-DDXC=${ORGSTOCHASTIC_DXC}"
                "-DMODULE_ROOT=${CMAKE_CURRENT_SOURCE_DIR}"
                "-DMODULE_SERVICES_SHADERS=${ORG_MODULE_SERVICES_SHADER_DIR}"
                "-DWORK_DIR=${CMAKE_CURRENT_BINARY_DIR}/StochasticFallbackCompileTest"
                -P "${CMAKE_CURRENT_LIST_DIR}/cmake/StochasticFallbackCompileTest.cmake")
    else()
        message(STATUS "StochasticFallbackCompileTest: left out (no dxc; set ORGSTOCHASTIC_DXC)")
    endif()
    org_module_boundary_audit(StochasticModuleBoundaryAudit INCLUDE_PREFIX ORGStochasticDI/ SHADER_PREFIXES StochasticShaders/ ORGModuleServices/ StochasticHost/stochastic_)
endif()
