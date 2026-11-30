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

    add_test(NAME dxil_translator_vulkan12_portable
        COMMAND dxil_vulkan_portable_smoke
            "${CMAKE_CURRENT_LIST_DIR}/../../../lib/gpu/d3d12/tests/fixtures/simple_vertex.dxil"
            "${CMAKE_CURRENT_BINARY_DIR}/simple_vertex.spv")

    find_package(Vulkan REQUIRED)
    add_executable(dxil_vulkan_offscreen_test tests/offscreen_probe.cpp)
    target_compile_features(dxil_vulkan_offscreen_test PRIVATE cxx_std_14)
    target_link_libraries(dxil_vulkan_offscreen_test PRIVATE rosette_dxil_vulkan Vulkan::Vulkan)
    add_test(NAME dxil_to_vulkan_offscreen_triangle
        COMMAND dxil_vulkan_offscreen_test
            "${CMAKE_CURRENT_LIST_DIR}/fixtures/triangle.vs.dxil"
            "${CMAKE_CURRENT_LIST_DIR}/fixtures/triangle.ps.dxil")
endif()
