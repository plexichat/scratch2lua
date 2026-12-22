cmake_minimum_required(VERSION 3.20)
project(scratch2lua_host C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release)
endif()

set(HOST_SOURCES
    host_json.c
    host_zip.c
    host_project.c
    host_project_json.c
    host_project_lua.c
    host_frame.c
    host_frame_tokens.c
    host_trace_bin.c
    host_render.c
    host_render_draw.c
    host_render_bubble.c
    host_render_pen.c
    host_gdi.c
    host_ui.c
    host_win32.c
    host_keymap.c
    host_pack.c
    host_engine_source.c
    gpu/host_gpu.c
    gpu/host_gpu_window.c
    gpu/host_gpu_atlas.c
    gpu/host_gpu_draw.c
    vendor/puff.c
)

# TurboWarp-compatible extras. Every module here is optional at the source
# level: the build picks up whatever exists so a feature branch can land
# without the others.
file(GLOB TW_SOURCES ${CMAKE_CURRENT_SOURCE_DIR}/tw/*.c)
list(APPEND HOST_SOURCES ${TW_SOURCES})

# The image and audio back ends are separate modules; the build picks them up
# as soon as they exist so the rest of the host can be developed and tested
# without them.
foreach(optional host_image.c host_audio.c)
    if(EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/${optional})
        list(APPEND HOST_SOURCES ${optional})
    else()
        message(WARNING "src/host/${optional} is missing; the host will not link")
    endif()
endforeach()
if(EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/host_audio.c)
    list(APPEND HOST_SOURCES host_audio_decode.c host_audio_mix.c)
endif()

# Development aid only: a stand-in image back end used while host_image.c is
# being written. Never set in a shipped build.
set(HOST_IMAGE_FALLBACK "" CACHE FILEPATH "Stand-in image back end (development only)")
if(HOST_IMAGE_FALLBACK AND NOT EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/host_image.c)
    list(APPEND HOST_SOURCES ${HOST_IMAGE_FALLBACK})
endif()

# The live engine (the slc C interpreter driving decompiled projects). Linked
# into the host behind S2L_HAVE_ENGINE once c/src ships the s2l_engine_* bridge
# (host_engine.c implementing the contract in c/src/host_engine.h); until then
# the host builds replay-only from trace files.
file(GLOB ENGINE_SOURCES ${CMAKE_CURRENT_SOURCE_DIR}/../../c/src/*.c)
list(FILTER ENGINE_SOURCES EXCLUDE REGEX "main\\.c$")
set(HAVE_ENGINE OFF)
if(EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/../../c/src/host_engine.c)
    set(HAVE_ENGINE ON)
    add_library(s2lengine STATIC ${ENGINE_SOURCES})
    target_include_directories(s2lengine PUBLIC ${CMAKE_CURRENT_SOURCE_DIR}/../../c/src)
endif()

add_library(hostcore STATIC ${HOST_SOURCES})
target_include_directories(hostcore PUBLIC
    ${CMAKE_CURRENT_SOURCE_DIR}
    ${CMAKE_CURRENT_SOURCE_DIR}/vendor)
target_compile_options(hostcore PRIVATE -Wall -Wextra -Wno-unused-parameter)
target_link_libraries(hostcore PUBLIC gdi32 user32 winmm m d3d11 dxgi dxguid d3dcompiler)

add_executable(scratchhost
    host_main.c
    host_crash.c
    host_trace_source.c
    host_run_common.c
    host_run_offscreen.c
    host_run_window.c)
target_link_libraries(scratchhost PRIVATE hostcore)
target_link_options(scratchhost PRIVATE -static)
target_compile_options(scratchhost PRIVATE -Wall -Wextra -Wno-unused-parameter)
if(HAVE_ENGINE)
    target_compile_definitions(scratchhost PRIVATE S2L_HAVE_ENGINE=1)
    target_compile_definitions(hostcore PRIVATE S2L_HAVE_ENGINE=1)
    target_link_libraries(scratchhost PRIVATE s2lengine)
endif()

enable_testing()

add_executable(test_project tests/test_project.c)
target_link_libraries(test_project PRIVATE hostcore)
add_test(NAME project COMMAND test_project)

add_executable(test_keymap tests/test_keymap.c)
target_link_libraries(test_keymap PRIVATE hostcore)
target_compile_options(test_keymap PRIVATE -Wall -Wextra -Wno-unused-parameter)
add_test(NAME keymap COMMAND test_keymap ${CMAKE_CURRENT_SOURCE_DIR}/../..)

if(EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/tests/test_frame.c)
    add_executable(test_frame tests/test_frame.c)
    target_link_libraries(test_frame PRIVATE hostcore)
    add_test(NAME frame COMMAND test_frame)
endif()

if(EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/tests/test_render.c)
    add_executable(test_render tests/test_render.c)
    target_link_libraries(test_render PRIVATE hostcore)
    add_test(NAME render COMMAND test_render)
endif()

if(EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/tests/test_image.c)
    add_executable(test_image tests/test_image.c tests/image_checks.c)
    target_link_libraries(test_image PRIVATE hostcore)
    add_test(NAME image COMMAND test_image)
endif()

if(EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/tests/test_audio.c)
    add_executable(test_audio tests/test_audio.c tests/audio_test_util.c tests/audio_test_mixer.c tests/audio_test_decode.c)
    target_link_libraries(test_audio PRIVATE hostcore)
    add_test(NAME audio COMMAND test_audio)
endif()

if(EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/tools/s2l-verify/verify_main.c)
    file(GLOB VERIFY_SOURCES ${CMAKE_CURRENT_SOURCE_DIR}/tools/s2l-verify/*.c)
    add_executable(s2l-verify ${VERIFY_SOURCES})
    target_link_libraries(s2l-verify PRIVATE hostcore)
    add_test(NAME verify_selftest COMMAND s2l-verify selftest)
endif()

if(EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/tools/s2l-parity/parity_main.c)
    add_executable(s2l-parity tools/s2l-parity/parity_main.c)
    target_link_libraries(s2l-parity PRIVATE hostcore)
endif()

# TurboWarp extras: one test program per module, picked up as it lands.
file(GLOB TW_TESTS ${CMAKE_CURRENT_SOURCE_DIR}/tw/tests/test_*.c)
foreach(tw_test ${TW_TESTS})
    get_filename_component(tw_test_name ${tw_test} NAME_WE)
    add_executable(${tw_test_name} ${tw_test})
    target_link_libraries(${tw_test_name} PRIVATE hostcore)
    target_compile_options(${tw_test_name} PRIVATE -Wall -Wextra -Wno-unused-parameter)
    add_test(NAME ${tw_test_name} COMMAND ${tw_test_name})
endforeach()
