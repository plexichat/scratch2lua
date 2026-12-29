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
    host_render_monitor.c
    host_render_ui.c
    host_render_pen.c
    host_gdi.c
    host_chrome.c
    host_ui.c
    host_win32.c
    host_keymap.c
    host_pack.c
    host_pack_bytecode.c
    host_engine_source.c
    gpu/host_gpu.c
    gpu/host_gpu_pen.c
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
#
# S2L_ENGINE_BACKEND selects the implementation of that contract:
#   luajit - vendored LuaJIT 2.1 (c/vendor/luajit) behind c/lua54
#   lua54  - vendored stock Lua 5.4 (c/vendor/lua54) behind c/lua54
#   slc    - the custom C interpreter in c/src
# The default is LuaJIT on native x86_64 when make is available to build it,
# falling back to stock Lua 5.4 and then the custom interpreter. Pass
# -DS2L_ENGINE_BACKEND=slc|lua54|luajit to override.
set(_s2l_backend_default "slc")
if(EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/../../c/vendor/lua54/lua.h)
    set(_s2l_backend_default "lua54")
endif()
if(CMAKE_SIZEOF_VOID_P EQUAL 8
   AND CMAKE_SYSTEM_PROCESSOR MATCHES "^(x86_64|AMD64|amd64)$"
   AND EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/../../c/vendor/luajit/src/lj_arch.h)
    find_program(MAKE_EXECUTABLE NAMES mingw32-make make gmake)
    if(MAKE_EXECUTABLE)
        set(_s2l_backend_default "luajit")
    endif()
endif()
set(S2L_ENGINE_BACKEND "${_s2l_backend_default}" CACHE STRING "Engine backend: luajit (vendored LuaJIT 2.1), lua54 (vendored Lua 5.4) or slc (custom C interpreter)")
set_property(CACHE S2L_ENGINE_BACKEND PROPERTY STRINGS slc lua54 luajit)
set(ENGINE_SRC_DIR ${CMAKE_CURRENT_SOURCE_DIR}/../../c/src)
set(LUAJIT_LIB "")
if(S2L_ENGINE_BACKEND STREQUAL "lua54")
    file(GLOB ENGINE_SOURCES ${CMAKE_CURRENT_SOURCE_DIR}/../../c/vendor/lua54/*.c)
    file(GLOB LUA54_BACKEND_SOURCES ${CMAKE_CURRENT_SOURCE_DIR}/../../c/lua54/*.c)
    list(APPEND ENGINE_SOURCES ${LUA54_BACKEND_SOURCES})
    set(ENGINE_INCLUDE_DIRS
        ${CMAKE_CURRENT_SOURCE_DIR}/../../c/vendor/lua54
        ${CMAKE_CURRENT_SOURCE_DIR}/../../c/lua54
        ${ENGINE_SRC_DIR})
elseif(S2L_ENGINE_BACKEND STREQUAL "luajit")
    set(S2L_LUAJIT_BACKEND ON)
    file(GLOB ENGINE_SOURCES ${CMAKE_CURRENT_SOURCE_DIR}/../../c/lua54/*.c)
    set(LUAJIT_SRC_DIR ${CMAKE_CURRENT_SOURCE_DIR}/../../c/vendor/luajit/src)
    set(LUAJIT_LIB ${LUAJIT_SRC_DIR}/libluajit.a)
    set(ENGINE_INCLUDE_DIRS
        ${LUAJIT_SRC_DIR}
        ${CMAKE_CURRENT_SOURCE_DIR}/../../c/lua54
        ${ENGINE_SRC_DIR})
    find_program(MAKE_EXECUTABLE NAMES mingw32-make make gmake)
    if(NOT MAKE_EXECUTABLE)
        message(FATAL_ERROR "S2L_ENGINE_BACKEND=luajit needs make to build c/vendor/luajit")
    endif()
    add_custom_command(
        OUTPUT ${LUAJIT_LIB}
        COMMAND ${MAKE_EXECUTABLE} -C ${LUAJIT_SRC_DIR} BUILDMODE=static libluajit.a
        WORKING_DIRECTORY ${LUAJIT_SRC_DIR}
        COMMENT "Building vendored LuaJIT")
    add_custom_target(luajit_lib DEPENDS ${LUAJIT_LIB})
elseif(S2L_ENGINE_BACKEND STREQUAL "slc")
    file(GLOB ENGINE_SOURCES ${ENGINE_SRC_DIR}/*.c)
    list(FILTER ENGINE_SOURCES EXCLUDE REGEX "main\\.c$")
    set(ENGINE_INCLUDE_DIRS ${ENGINE_SRC_DIR})
else()
    message(FATAL_ERROR "Unknown S2L_ENGINE_BACKEND '${S2L_ENGINE_BACKEND}' (expected luajit, lua54 or slc)")
endif()
set(HAVE_ENGINE OFF)
if(EXISTS ${ENGINE_SRC_DIR}/host_engine.c)
    set(HAVE_ENGINE ON)
    add_library(s2lengine STATIC ${ENGINE_SOURCES})
    target_include_directories(s2lengine PUBLIC ${ENGINE_INCLUDE_DIRS})
    if(LUAJIT_LIB)
        add_dependencies(s2lengine luajit_lib)
        target_link_libraries(s2lengine PUBLIC ${LUAJIT_LIB} ${CMAKE_DL_LIBS})
    endif()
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
if(S2L_LUAJIT_BACKEND)
    target_compile_definitions(scratchhost PRIVATE S2L_ENGINE_LUAJIT=1)
endif()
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

if(HAVE_ENGINE AND EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/tests/test_stdlib.c)
    # The stdlib gate: the fixture's stage requires every module in stdlib/, so
    # the engine parses and runs the whole tree with the selected backend.
    set(STDLIB_GATE_DIR ${CMAKE_CURRENT_BINARY_DIR}/stdlib_gate)
    file(REMOVE_RECURSE ${STDLIB_GATE_DIR})
    file(COPY ${CMAKE_CURRENT_SOURCE_DIR}/tests/stdlib_gate/
         DESTINATION ${STDLIB_GATE_DIR})
    file(COPY ${CMAKE_CURRENT_SOURCE_DIR}/../../stdlib/
         DESTINATION ${STDLIB_GATE_DIR}/stdlib)
    add_executable(test_stdlib tests/test_stdlib.c)
    target_link_libraries(test_stdlib PRIVATE hostcore s2lengine)
    target_compile_options(test_stdlib PRIVATE -Wall -Wextra -Wno-unused-parameter)
    add_test(NAME stdlib COMMAND test_stdlib ${STDLIB_GATE_DIR})
endif()

if(HAVE_ENGINE AND EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/tests/test_input.c)
    # The input gate: window messages must reach host_window_events, and a fed
    # input must reach a running script. Hidden window only.
    set(INPUT_GATE_DIR ${CMAKE_CURRENT_BINARY_DIR}/input_gate)
    file(REMOVE_RECURSE ${INPUT_GATE_DIR})
    file(COPY ${CMAKE_CURRENT_SOURCE_DIR}/tests/input_gate/ DESTINATION ${INPUT_GATE_DIR})
    file(COPY ${CMAKE_CURRENT_SOURCE_DIR}/../../stdlib/ DESTINATION ${INPUT_GATE_DIR}/stdlib)
    add_executable(test_input tests/test_input.c)
    target_link_libraries(test_input PRIVATE hostcore s2lengine)
    target_compile_options(test_input PRIVATE -Wall -Wextra -Wno-unused-parameter)
    add_test(NAME input COMMAND test_input ${INPUT_GATE_DIR})
endif()

if(HAVE_ENGINE AND EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/tests/test_ui.c)
    # The UI gate: on-stage monitors, ask input, bubbles and the pause/ask
    # controls, checked through the engine frames and the CPU renderer.
    set(UI_GATE_DIR ${CMAKE_CURRENT_BINARY_DIR}/ui_gate)
    file(REMOVE_RECURSE ${UI_GATE_DIR})
    file(COPY ${CMAKE_CURRENT_SOURCE_DIR}/tests/ui_gate/ DESTINATION ${UI_GATE_DIR})
    file(COPY ${CMAKE_CURRENT_SOURCE_DIR}/../../stdlib/ DESTINATION ${UI_GATE_DIR}/stdlib)
    # The ask-label fixture hides the asking sprite before asking, so the
    # prompt has to render as the ask box label rather than a say bubble.
    set(UI_LABEL_GATE_DIR ${CMAKE_CURRENT_BINARY_DIR}/ui_label_gate)
    file(REMOVE_RECURSE ${UI_LABEL_GATE_DIR})
    file(COPY ${CMAKE_CURRENT_SOURCE_DIR}/tests/ui_label_gate/ DESTINATION ${UI_LABEL_GATE_DIR})
    file(COPY ${CMAKE_CURRENT_SOURCE_DIR}/../../stdlib/ DESTINATION ${UI_LABEL_GATE_DIR}/stdlib)
    add_executable(test_ui tests/test_ui.c host_run_common.c)
    target_link_libraries(test_ui PRIVATE hostcore s2lengine)
    target_compile_options(test_ui PRIVATE -Wall -Wextra -Wno-unused-parameter)
    add_test(NAME ui COMMAND test_ui ${UI_GATE_DIR} ${UI_LABEL_GATE_DIR})
endif()

if(HAVE_ENGINE AND EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/tests/test_pen.c)
    # The pen gate: host frame pen ops and the merge tail reset across frames.
    set(PEN_GATE_DIR ${CMAKE_CURRENT_BINARY_DIR}/pen_gate)
    file(REMOVE_RECURSE ${PEN_GATE_DIR})
    file(COPY ${CMAKE_CURRENT_SOURCE_DIR}/tests/pen_gate/ DESTINATION ${PEN_GATE_DIR})
    file(COPY ${CMAKE_CURRENT_SOURCE_DIR}/../../stdlib/ DESTINATION ${PEN_GATE_DIR}/stdlib)
    add_executable(test_pen tests/test_pen.c)
    target_link_libraries(test_pen PRIVATE hostcore s2lengine)
    target_compile_options(test_pen PRIVATE -Wall -Wextra -Wno-unused-parameter)
    add_test(NAME pen COMMAND test_pen ${PEN_GATE_DIR})
endif()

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

if(EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/tests/test_gpu_prefetch.c)
    add_executable(test_gpu_prefetch tests/test_gpu_prefetch.c)
    target_link_libraries(test_gpu_prefetch PRIVATE hostcore)
    target_compile_options(test_gpu_prefetch PRIVATE -Wall -Wextra -Wno-unused-parameter)
    add_test(NAME gpu_prefetch COMMAND test_gpu_prefetch)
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
