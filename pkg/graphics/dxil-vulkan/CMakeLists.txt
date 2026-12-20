cmake_minimum_required(VERSION 3.19)
project(rosette_dxil_vulkan LANGUAGES C CXX)

set(DXIL_SPIRV_CLI OFF CACHE BOOL "Build only the DXIL translator library" FORCE)
set(DXIL_SPV_MISC_CLI OFF CACHE BOOL "Disable DXIL translator utilities" FORCE)
set(DXIL_SPV_FUZZ_CLI OFF CACHE BOOL "Disable DXIL fuzzing tools" FORCE)
set(DXIL_SPIRV_NATIVE_LLVM OFF CACHE BOOL "Use the vendored LLVM bitcode reader" FORCE)

set(dxil_spirv_source "${CMAKE_CURRENT_LIST_DIR}/../../vendor/sources/dxil-spirv")
add_subdirectory("${dxil_spirv_source}" "${CMAKE_CURRENT_BINARY_DIR}/third_party/dxil-spirv")

add_library(rosette_dxil_vulkan STATIC src/rosette_dxil_spirv.cpp)
target_compile_features(rosette_dxil_vulkan PUBLIC cxx_std_14)
target_include_directories(rosette_dxil_vulkan
    PUBLIC "${CMAKE_CURRENT_LIST_DIR}/include"
    PRIVATE "${dxil_spirv_source}")
target_link_libraries(rosette_dxil_vulkan PUBLIC dxil-spirv-c-static)
set_target_properties(rosette_dxil_vulkan PROPERTIES POSITION_INDEPENDENT_CODE ON)

# This target translates a checked-in DXIL fixture through Rosette's public C
# wrapper and validates its SPIR-V memory-model baseline without a Vulkan
# device or GPU dispatch.
add_executable(dxil_vulkan_portable_smoke
    ../../../lib/gpu/d3d12/tests/dxil_spirv_smoke.cpp)
target_compile_features(dxil_vulkan_portable_smoke PRIVATE cxx_std_14)
target_link_libraries(dxil_vulkan_portable_smoke PRIVATE rosette_dxil_vulkan)

include(CTest)
if(BUILD_TESTING)
    add_executable(dxil_vulkan_api_contract_test tests/api_contract_test.cpp)
    target_compile_features(dxil_vulkan_api_contract_test PRIVATE cxx_std_14)
    target_link_libraries(dxil_vulkan_api_contract_test PRIVATE rosette_dxil_vulkan)
    add_test(NAME dxil_translator_api_mapping_contracts COMMAND dxil_vulkan_api_contract_test)

    function(add_dxil_stage_test name fixture execution_model)
        set(arguments
            "${CMAKE_CURRENT_LIST_DIR}/${fixture}"
            "${CMAKE_CURRENT_BINARY_DIR}/${name}.spv"
            "${execution_model}")
        if(ARGC GREATER 3)
            list(APPEND arguments "${ARGV3}")
        endif()
        add_test(NAME "dxil_translator_${name}"
            COMMAND dxil_vulkan_portable_smoke ${arguments})
    endfunction()

    add_dxil_stage_test(vertex "../../../lib/gpu/d3d12/tests/fixtures/simple_vertex.dxil" 0)
    add_dxil_stage_test(pixel "fixtures/triangle.ps.dxil" 4)
    add_dxil_stage_test(compute_resource "fixtures/simple_compute.dxil" 5 descriptor)
    add_dxil_stage_test(geometry "fixtures/simple_geometry.dxil" 3)
    add_dxil_stage_test(hull "fixtures/simple_hull.dxil" 1)
    add_dxil_stage_test(domain "fixtures/simple_domain.dxil" 2)
    add_dxil_stage_test(mesh "fixtures/simple_mesh.dxil" 5365)
    add_dxil_stage_test(amplification "fixtures/simple_amplification.dxil" 5364)
    add_dxil_stage_test(ray_generation "fixtures/simple_ray_generation.dxil" 5313)
    add_dxil_stage_test(ray_intersection "fixtures/simple_ray_intersection.dxil" 5314)
    add_dxil_stage_test(ray_any_hit "fixtures/simple_ray_any_hit.dxil" 5315)
    add_dxil_stage_test(ray_closest_hit "fixtures/simple_ray_closest_hit.dxil" 5316)
    add_dxil_stage_test(ray_miss "fixtures/simple_ray_miss.dxil" 5317)
    add_dxil_stage_test(ray_callable "fixtures/simple_ray_callable.dxil" 5318)

    find_package(Vulkan REQUIRED)
    add_executable(dxil_vulkan_offscreen_test tests/offscreen_probe.cpp)
    target_compile_features(dxil_vulkan_offscreen_test PRIVATE cxx_std_14)
    target_link_libraries(dxil_vulkan_offscreen_test PRIVATE rosette_dxil_vulkan Vulkan::Vulkan)
    add_test(NAME dxil_to_vulkan_offscreen_triangle
        COMMAND dxil_vulkan_offscreen_test
            "${CMAKE_CURRENT_LIST_DIR}/fixtures/triangle.vs.dxil"
            "${CMAKE_CURRENT_LIST_DIR}/fixtures/triangle.ps.dxil")
endif()
