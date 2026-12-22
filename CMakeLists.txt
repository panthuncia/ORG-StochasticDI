# ORGStochasticLighting: stochastic (MegaLights-style) direct lighting for OpenRenderGraph hosts. It builds as a subdirectory of
# a host (BasicRenderer adds it) or on its own.
#
# Target ORGStochasticLighting::StochasticLighting: stochastic::MakeExtension (StochasticLighting/StochasticLighting.h) adds the
# guide, the estimator's selection, trace and shading (or the brute-force reference) and the denoiser. Its C++ includes
# OpenRenderGraph, ORGModuleServices and its own headers; its shaders include each other, the module ABI (ORGModuleServices/)
# and the host's three interface implementations (StochasticHost/stochastic_*.hlsli, on the host's include path).
cmake_minimum_required(VERSION 3.21)

if(CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
    project(ORGStochasticLighting LANGUAGES C CXX)
    enable_testing()
    # Standalone, OpenRenderGraph and ORGModuleServices come from source trees.
    set(ORGSTOCHASTIC_OPENRENDERGRAPH_DIR "${CMAKE_CURRENT_LIST_DIR}/external/OpenRenderGraph" CACHE PATH "OpenRenderGraph source tree")
    set(ORGSTOCHASTIC_MODULE_SERVICES_DIR "${CMAKE_CURRENT_LIST_DIR}/external/ORGModuleServices" CACHE PATH "ORGModuleServices source tree")
    if(NOT TARGET OpenRenderGraph::OpenRenderGraph)
        add_subdirectory("${ORGSTOCHASTIC_OPENRENDERGRAPH_DIR}" "${CMAKE_CURRENT_BINARY_DIR}/_deps/OpenRenderGraph")
    endif()
    if(NOT TARGET ORGModuleServices::ORGModuleServices)
        add_subdirectory("${ORGSTOCHASTIC_MODULE_SERVICES_DIR}" "${CMAKE_CURRENT_BINARY_DIR}/_deps/ORGModuleServices")
    endif()
endif()

add_library(ORGStochasticLighting STATIC
    include/StochasticLighting/StochasticLighting.h
    include/StochasticLighting/RootConstants/stochasticLightingRootConstants.h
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
    "${CMAKE_CURRENT_LIST_DIR}/include/StochasticLighting/RootConstants/stochasticLightingRootConstants.h")
target_sources(ORGStochasticLighting PRIVATE ${STOCHASTIC_SHADER_FILES} ${STOCHASTIC_SHADER_INCLUDE_FILES})
set_source_files_properties(${STOCHASTIC_SHADER_FILES} ${STOCHASTIC_SHADER_INCLUDE_FILES} PROPERTIES HEADER_FILE_ONLY ON)
# Global properties, because hosts call stochastic_stage_module_shaders from their own directories.
set_property(GLOBAL PROPERTY STOCHASTIC_SHADER_FILES ${STOCHASTIC_SHADER_FILES})
set_property(GLOBAL PROPERTY STOCHASTIC_SHADER_INCLUDE_FILES ${STOCHASTIC_SHADER_INCLUDE_FILES})
set_property(GLOBAL PROPERTY STOCHASTIC_ROOT_CONSTANT_FILES ${STOCHASTIC_ROOT_CONSTANT_FILES})

# stochastic_stage_module_shaders(<target> <stage dir>): stages the shaders into <stage dir> before <target> builds.
function(stochastic_stage_module_shaders target stage_dir)
    get_property(STOCHASTIC_SHADER_FILES GLOBAL PROPERTY STOCHASTIC_SHADER_FILES)
    get_property(STOCHASTIC_SHADER_INCLUDE_FILES GLOBAL PROPERTY STOCHASTIC_SHADER_INCLUDE_FILES)
    get_property(STOCHASTIC_ROOT_CONSTANT_FILES GLOBAL PROPERTY STOCHASTIC_ROOT_CONSTANT_FILES)
    string(MAKE_C_IDENTIFIER "${target}" _id)
    set(_stamp "${CMAKE_CURRENT_BINARY_DIR}/${_id}_StochasticShaders.stamp")
    add_custom_command(
        OUTPUT "${_stamp}"
        COMMAND "${CMAKE_COMMAND}" -E make_directory "${stage_dir}/include" "${stage_dir}/RootConstants"
        COMMAND "${CMAKE_COMMAND}" -E copy_if_different ${STOCHASTIC_SHADER_FILES} "${stage_dir}"
        COMMAND "${CMAKE_COMMAND}" -E copy_if_different ${STOCHASTIC_SHADER_INCLUDE_FILES} "${stage_dir}/include"
        COMMAND "${CMAKE_COMMAND}" -E copy_if_different ${STOCHASTIC_ROOT_CONSTANT_FILES} "${stage_dir}/RootConstants"
        COMMAND "${CMAKE_COMMAND}" -E touch "${_stamp}"
        DEPENDS ${STOCHASTIC_SHADER_FILES} ${STOCHASTIC_SHADER_INCLUDE_FILES} ${STOCHASTIC_ROOT_CONSTANT_FILES}
        COMMENT "Staging the stochastic lighting module's shaders for ${target}"
        VERBATIM)
    add_custom_target(${_id}_StochasticShaders DEPENDS "${_stamp}")
    add_dependencies(${target} ${_id}_StochasticShaders)
endfunction()

# The boundary: nothing here includes a host's headers or names a host resource.
add_test(NAME StochasticModuleBoundaryAudit
    COMMAND "${CMAKE_COMMAND}" "-DSTOCHASTIC_MODULE_ROOT=${CMAKE_CURRENT_SOURCE_DIR}" -P "${CMAKE_CURRENT_LIST_DIR}/cmake/StochasticModuleBoundaryAudit.cmake")
