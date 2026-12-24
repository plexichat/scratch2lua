cmake_minimum_required(VERSION 3.20)
project(scratch2lua_bench C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release)
endif()

set(REPO_ROOT ${CMAKE_CURRENT_SOURCE_DIR}/..)
set(HOST_DIR ${REPO_ROOT}/src/host)
set(ENGINE_DIR ${REPO_ROOT}/c/src)

# The host modules the benchmark drives: project loading, the frame model, the
# software renderer, the GPU backend behind it, the image back end, the mixer,
# and the debug UI that the windowed path draws. The window and packer are
# deliberately not linked — a benchmark has no window. host_win32.c is linked
# for host_window_seconds, which the S2L_PROFILE instrumentation in the frame
# and render paths calls; it opens no window on its own.
set(HOST_SOURCES
    ${HOST_DIR}/host_json.c
    ${HOST_DIR}/host_zip.c
    ${HOST_DIR}/host_project.c
    ${HOST_DIR}/host_project_json.c
    ${HOST_DIR}/host_project_lua.c
    ${HOST_DIR}/host_frame.c
    ${HOST_DIR}/host_frame_tokens.c
    ${HOST_DIR}/host_render.c
    ${HOST_DIR}/host_render_draw.c
    ${HOST_DIR}/host_render_bubble.c
    ${HOST_DIR}/host_render_monitor.c
    ${HOST_DIR}/host_render_ui.c
    ${HOST_DIR}/host_render_pen.c
    ${HOST_DIR}/gpu/host_gpu.c
    ${HOST_DIR}/gpu/host_gpu_pen.c
    ${HOST_DIR}/gpu/host_gpu_window.c
    ${HOST_DIR}/gpu/host_gpu_atlas.c
    ${HOST_DIR}/gpu/host_gpu_draw.c
    ${HOST_DIR}/host_image.c
    ${HOST_DIR}/host_audio.c
    ${HOST_DIR}/host_audio_decode.c
    ${HOST_DIR}/host_audio_mix.c
    ${HOST_DIR}/host_ui.c
    ${HOST_DIR}/host_gdi.c
    ${HOST_DIR}/host_win32.c
    ${HOST_DIR}/vendor/puff.c
)

# The C Lua engine, minus its CLI entry point (bench supplies main()) and its
# sb3 command shim (which calls back into the CLI).
file(GLOB ENGINE_SOURCES ${ENGINE_DIR}/*.c)
list(REMOVE_ITEM ENGINE_SOURCES ${ENGINE_DIR}/main.c ${ENGINE_DIR}/sb3.c)

add_executable(bench bench_main.c bench_workloads.c bench_report.c bench_engine.c bench_profile.c ${HOST_SOURCES} ${ENGINE_SOURCES})

target_include_directories(bench PRIVATE
    ${HOST_DIR}
    ${HOST_DIR}/vendor
    ${ENGINE_DIR}
)

target_compile_options(bench PRIVATE -O3 -Wall -Wextra -Wno-unused-parameter)
target_link_libraries(bench PRIVATE gdi32 user32 winmm m psapi d3d11 dxgi dxguid d3dcompiler)

if(CMAKE_BUILD_TYPE STREQUAL "Release")
    set(BENCH_FLAGS "-O3 -DNDEBUG")
else()
    set(BENCH_FLAGS "-O3 -g")
endif()
target_compile_definitions(bench PRIVATE
    BENCH_COMPILER="${CMAKE_C_COMPILER_ID} ${CMAKE_C_COMPILER_VERSION}"
    BENCH_BUILD_FLAGS="${BENCH_FLAGS} static"
    BENCH_STDLIB_DIR="${REPO_ROOT}/stdlib"
)
