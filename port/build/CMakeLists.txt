# macOS (Apple Silicon) build of the game source (source/ and third_party/), against the Xbox SDK API that port/sdk
# implements.
#
#   cmake -S port/build -B build-pc/macos -G Ninja --toolchain port/build/toolchains/aarch64-apple-darwin.cmake
#   ninja -C build-pc/macos halo3 halo3_app
#
# Stage 1: every unit in source/ and third_party/ compiles directly; the SDK is declared by the port's clean-room headers
# (port/sdk/xbox-api/include: no XDK on the build machine), with port/sdk overrides ahead of them.
# -DHALO3_XDK_HEADERS=ON compiles against an XDK install (XDK_DIR) instead, only to A/B the objects.
cmake_minimum_required(VERSION 3.24)
# The game is a retail (NDEBUG) build, never _DEBUG (which would turn on the SDK's debug-only inline code, e.g. d3d9.h's
# PIX methods).
# Optimized with debug information by default (-O2 -g); configure with -DCMAKE_BUILD_TYPE=Debug for -O0.
if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE RelWithDebInfo CACHE STRING "" FORCE)
endif()
project(halo3_pc C CXX)

# Every target, in every configuration (directory options come before the targets' own):
#   - Apple M1 code generation without floating-point contraction (each operation rounded as the Xbox's FPU does) and
#     with frame pointers (the crash reporter walks them);
#   - the semantics the decompiled PowerPC code relies on, whatever the optimizer: pointer casts between unrelated
#     types (-fno-strict-aliasing), wrapping signed arithmetic (-fwrapv), null checks the optimizer must keep
#     (-fno-delete-null-pointer-checks), and a defined value in every local before its first store
#     (-ftrivial-auto-var-init=zero): the Xbox code zeroes vectors as v ^ v of an unset v, which PowerPC computes as 0
#     but an optimizer may fold to anything (GAME-CHANGES F89).
if(NOT HALO3_PORT_TARGET STREQUAL "macos" OR NOT HALO3_PORT_ARCH STREQUAL "aarch64")
  message(FATAL_ERROR "This port builds for macOS on Apple Silicon only: configure with "
    "--toolchain port/build/toolchains/aarch64-apple-darwin.cmake (HALO3_PORT_TARGET=macos, HALO3_PORT_ARCH=aarch64; "
    "got '${HALO3_PORT_TARGET}' / '${HALO3_PORT_ARCH}').")
endif()
if(HALO3_THINLTO)
  message(FATAL_ERROR "The Mach-O stage-1 link requires native objects. Set HALO3_THINLTO=OFF.")
endif()
add_compile_options(-fno-strict-aliasing -fwrapv -fno-delete-null-pointer-checks
                    -ftrivial-auto-var-init=zero -ffp-contract=off -fno-omit-frame-pointer -mcpu=apple-m1)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
enable_language(OBJCXX)

get_filename_component(HALO3_REPO "${CMAKE_CURRENT_LIST_DIR}/../.." ABSOLUTE)
set(HALO3_PORT "${HALO3_REPO}/port")
option(HALO3_REPRODUCIBLE "Normalize embedded source paths for deterministic builds" OFF)
if(HALO3_REPRODUCIBLE)
  add_compile_options("-ffile-prefix-map=${HALO3_REPO}=.")
endif()
# The Xbox SDK API the game is compiled against: clean-room declarations of exactly what the game and port/sdk use,
# ABI- and code-identical to the XDK's: every object compiles to the same bytes (port/sdk/xbox-api/README.md).
set(HALO3_SDK_HEADERS "${HALO3_PORT}/sdk/xbox-api/include" CACHE PATH "Clean-room Xbox 360 SDK headers")
option(HALO3_XDK_HEADERS "Compile against the XDK headers in XDK_DIR instead of HALO3_SDK_HEADERS (A/B checks)" OFF)
set(HALO3_RETAIL_PE "${HALO3_REPO}/local/reference/default.pe" CACHE FILEPATH
  "The retail image, loaded (indexed by RVA): the stage-1 link poisons data stubs that have retail values")
if(HALO3_XDK_HEADERS)
  set(XDK_DIR "${HALO3_REPO}/local/xdk/XDK" CACHE PATH "Xbox 360 XDK (headers only; from the owner's install)")
  if(NOT EXISTS "${XDK_DIR}/include/xbox/xtl.h")
    message(FATAL_ERROR "XDK headers not found under ${XDK_DIR}/include/xbox")
  endif()
  set(halo3_sdk_headers "${XDK_DIR}/include/xbox")
  set(halo3_crt_intrin "${XDK_DIR}/Source/crt/intrin.h")
  set(halo3_sdk_define)
else()
  if(NOT EXISTS "${HALO3_SDK_HEADERS}/xtl.h")
    message(FATAL_ERROR "clean-room SDK headers not found under ${HALO3_SDK_HEADERS}")
  endif()
  set(halo3_sdk_headers "${HALO3_SDK_HEADERS}")
  set(halo3_crt_intrin "${HALO3_SDK_HEADERS}/intrin.h")
  set(halo3_sdk_define PORT_ZERO_XDK=1)
endif()

# The game and the SDK headers see a big-endian PowerPC Xbox (the guest): the PPC macros are defined, with _WIN32 and
# _XBOX as the Xbox build had them. __stdcall is dropped: PowerPC has one calling convention, and the game redeclares
# SDK functions without it.
# __forceinline becomes plain inline: the Xbox build inlines some __forceinline functions defined in one unit into
# callers in other units (link-time code generation); as plain inline functions, the unit that defines and uses one
# emits a shared copy that the other units link to.
# _STATIC_CPPLIB: the C++ library is linked statically (the Xbox has no C++ runtime DLL, and the port links none), so
# no unit declares it imported (port/sdk/runtime/stl_throw.cpp: std::char_traits<char>::length).
set(halo3_defines _M_PPC=1 _M_PPCBE _XBOX XBOX NDEBUG _WIN32 _Complex=_cplx_arg __stdcall= _stdcall=
    __forceinline=inline _STATIC_CPPLIB
    "PORT_XDK_CRT_INTRIN_H=\"${halo3_crt_intrin}\"" ${halo3_sdk_define})
set(halo3_flags
    -fms-extensions -fms-compatibility -fms-compatibility-version=14 -fno-builtin -nobuiltininc
    -U_M_X64 -U_M_AMD64 -U_M_IX86 -U__x86_64__ -U__i386__ -U_X86_ -U__SSE__ -U__SSE2__ -U__MMX__
    -Wno-everything
    -Werror=return-type -Wno-return-type-c-linkage
    -Werror=implicit-function-declaration -Werror=int-conversion -Werror=incompatible-pointer-types
    -Werror=uninitialized -Wno-sometimes-uninitialized -Werror=array-bounds
    -Werror=sizeof-pointer-memaccess -Werror=memset-transposed-args -Werror=sizeof-pointer-div
    -Werror=sizeof-array-div -Werror=bool-operation -Werror=logical-not-parentheses
    -Werror=tautological-overlap-compare -Werror=delete-incomplete -Werror=infinite-recursion
    -Werror=return-stack-address -Werror=dangling-else -Werror=format
    -ferror-limit=0 -fno-caret-diagnostics -fdiagnostics-show-option
    # No unit uses dynamic_cast, typeid, try or catch, and the retail build has no C++ exceptions. Without them
    # the MS ABI also needs no "largest" COMDATs (vftables with RTTI) or EH funclets, which Mach-O cannot express.
    -fno-rtti -fno-exceptions
    # A load or store through a pointer assumes at most 4-byte alignment (objects keep their declared alignment). The
    # Xbox moves vector data with lvx / stvx, which never fault, and the code reaches vectors through
    # pointers to storage the PC build does not lay out 16-aligned (float arrays, 12-byte points, pooled objects);
    # assuming the type's 16 made those accesses aligned vector moves, which fault (GAME-CHANGES F92).
    -fmax-type-align=4
    # Neutralize Xbox 360 MSVC decompilation hints (__assume(0) on switch defaults) so Clang keeps switch bounds checks.
    "SHELL:-include ${HALO3_PORT}/sdk/include/port_game_compat.h")
# The game's MS-ABI code is compiled for Windows ARM64 into Mach-O objects; SEH (__try) has no host runtime:
# port/sdk/include/port_seh.h maps it to plain blocks.
list(APPEND halo3_defines HALO3_64BIT=1 HALO3_MACHO=1)
list(APPEND halo3_flags --target=aarch64-pc-windows-msvc-macho -fno-autolink -ffixed-x18 -femulated-tls
  "SHELL:-Xclang -mrelocation-model -Xclang pic -Xclang -pic-level -Xclang 2"
  "SHELL:-include ${HALO3_PORT}/sdk/include/port_seh.h")

# Search order: port overrides, the game's headers (and the base for the XDK-relative <../../Source/crt/intrin.h>),
# then the SDK headers.
set(halo3_includes
    "${HALO3_PORT}/sdk/include"
    "${HALO3_REPO}/source"
    "${HALO3_REPO}/third_party"
    "${HALO3_REPO}/third_party/havok"
    "${HALO3_REPO}/third_party/xdk"
    "${HALO3_REPO}")
# The xdk-compat case forwarders (port/sdk/xdk-compat/include/xbox: PPCIntrinsics.h -> ppcintrinsics.h) are not on
# the path: on the default case-insensitive APFS they resolve to themselves through port/sdk/include and hide the real
# SDK header behind an already-set include guard, so __vector4 and the VMX intrinsics would never be declared.
set(halo3_system_includes "${halo3_sdk_headers}")

list(APPEND halo3_defines HALO3_BOTS_ENABLED=1)
file(GLOB_RECURSE halo3_units RELATIVE "${HALO3_REPO}" CONFIGURE_DEPENDS
     "${HALO3_REPO}/source/*.cpp"
     "${HALO3_REPO}/third_party/bink/*.cpp"
     "${HALO3_REPO}/third_party/havok/*.cpp"
     "${HALO3_REPO}/third_party/xdk/*.cpp"
     "${HALO3_REPO}/third_party/zlib/*.cpp")
list(SORT halo3_units)
# Per-unit C language overrides for the 4 C translation units.
set(halo3_c_units
  "third_party/xdk/crt/sprintf.cpp"
  "third_party/xdk/crt/strncpy_s.cpp"
  "third_party/xdk/xapi/loader.cpp"
  "third_party/zlib/adler32.cpp")

set(halo3_sources)
foreach(unit IN LISTS halo3_units)
  set(path "${HALO3_REPO}/${unit}")
  list(APPEND halo3_sources "${path}")
  if(unit IN_LIST halo3_c_units)
    set_source_files_properties("${path}" PROPERTIES LANGUAGE C)
  endif()
endforeach()
list(LENGTH halo3_sources halo3_unit_count)
message(STATUS "halo3: ${halo3_unit_count} units, target ${HALO3_PORT_TARGET}")

add_library(halo3_game OBJECT ${halo3_sources})
target_compile_definitions(halo3_game PRIVATE ${halo3_defines})
target_compile_options(halo3_game PRIVATE ${halo3_flags})
target_include_directories(halo3_game PRIVATE ${halo3_includes})
target_include_directories(halo3_game SYSTEM PRIVATE ${halo3_system_includes})

# The port's own code (port/sdk): host code for aarch64-apple-darwin, never the Xbox SDK headers: every
# port/sdk/*/*.c (the macOS host services are the *_macos.c files) and the AppKit/Metal glue, runtime/*_macos.mm.
file(GLOB halo3_runtime_sources CONFIGURE_DEPENDS "${HALO3_PORT}/sdk/*/*.c")
file(GLOB macos_runtime CONFIGURE_DEPENDS "${HALO3_PORT}/sdk/runtime/*_macos.mm")
list(APPEND halo3_runtime_sources ${macos_runtime})
set_source_files_properties(${macos_runtime} PROPERTIES COMPILE_OPTIONS "-fobjc-arc")
add_library(halo3_runtime OBJECT ${halo3_runtime_sources})
# Some compiler caches omit C23 #embed inputs from their direct-mode cache key.
foreach(face IN ITEMS halo3 halo3_tvnord)
  set(otf "${HALO3_PORT}/data/fonts/${face}.otf")
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${otf}")
  file(SHA256 "${otf}" digest)
  list(APPEND hd_font_digests "PORT_${face}_DIGEST=${digest}")
endforeach()
set_source_files_properties("${HALO3_PORT}/sdk/runtime/hd_font.c"
  PROPERTIES COMPILE_OPTIONS -std=c23 COMPILE_DEFINITIONS "${hd_font_digests}")
option(HALO3_RELEASE_BUILD "Hide debug/developer-only Guide settings and CLI options" OFF)
include("${HALO3_PORT}/tools/keycaps.cmake")
if(CMAKE_BUILD_TYPE STREQUAL "Release" OR HALO3_RELEASE_BUILD)
  target_compile_definitions(halo3_runtime PRIVATE HALO3_RELEASE_BUILD=1)
endif()
target_compile_definitions(halo3_runtime PRIVATE HALO3_64BIT=1)
target_compile_options(halo3_runtime PRIVATE -fms-extensions -fno-builtin -include "${HALO3_PORT}/sdk/runtime/port_abi.h")

# Load-time data conversion (port/data: cache-file byte order, Xenos texture untiling and transcoding): host C++ for
# aarch64-apple-darwin with C linkage at its interface, never the Xbox SDK headers, and no C++ runtime (no exceptions,
# RTTI or dynamic initializers).
file(GLOB halo3_data_sources CONFIGURE_DEPENDS "${HALO3_PORT}/data/*.cpp")
add_library(halo3_data OBJECT ${halo3_data_sources})
target_compile_definitions(halo3_data PRIVATE HALO3_64BIT=1)
target_compile_options(halo3_data PRIVATE -fno-exceptions -fno-rtti -fno-threadsafe-statics -include "${HALO3_PORT}/sdk/runtime/port_abi.h")

# The PC renderer (port/sdk/d3d: the Xenos GPU frontend vulkan_device.cpp and xenos_*.cpp, the backend seam gpu_*.cpp,
# the Metal backend metal_*.mm, and the Vulkan 1.3 backend vulkan_*.cpp) and the shader pack it draws with
# (port/shaders): host C++ like port/data, never the Xbox SDK headers; the Vulkan loader is opened at run time
# (port/sdk/runtime/vulkan_host_macos.c). The zlib interface (inflating the pack) is the game's own include/zlib/zlib.h,
# implemented by port/sdk/runtime/zlib_shim.cpp.
file(GLOB halo3_gpu_sources CONFIGURE_DEPENDS "${HALO3_PORT}/shaders/*.cpp" "${HALO3_PORT}/sdk/d3d/vulkan_*.cpp"
     "${HALO3_PORT}/sdk/d3d/gpu_*.cpp" "${HALO3_PORT}/sdk/d3d/xenos_*.cpp")
add_library(halo3_gpu OBJECT ${halo3_gpu_sources})
set_target_properties(halo3_gpu PROPERTIES CXX_STANDARD 17 CXX_STANDARD_REQUIRED YES CXX_EXTENSIONS NO)
file(GLOB halo3_metal_sources CONFIGURE_DEPENDS "${HALO3_PORT}/sdk/d3d/metal_*.mm")
target_sources(halo3_gpu PRIVATE ${halo3_metal_sources})
set_source_files_properties(${halo3_metal_sources} PROPERTIES COMPILE_OPTIONS "-fobjc-arc")
target_compile_definitions(halo3_gpu PRIVATE HALO3_64BIT=1)
target_compile_options(halo3_gpu PRIVATE -fno-exceptions -fno-rtti -fno-threadsafe-statics -include "${HALO3_PORT}/sdk/runtime/port_abi.h")
target_include_directories(halo3_gpu PRIVATE "${HALO3_REPO}/third_party")

# SDK implementations that need the SDK's own layouts (port/sdk/*/*.cpp: the D3D device the game's inline D3D code
# reads and writes): built like the game, against the SDK headers. The renderer is host code (halo3_gpu).
file(GLOB halo3_sdk_sources CONFIGURE_DEPENDS "${HALO3_PORT}/sdk/*/*.cpp")
list(FILTER halo3_sdk_sources EXCLUDE REGEX "/sdk/d3d/(vulkan|gpu|xenos)_[^/]*\\.cpp$")
list(FILTER halo3_sdk_sources EXCLUDE REGEX "/sdk/navmesh/")
add_library(halo3_sdk OBJECT ${halo3_sdk_sources})
target_compile_definitions(halo3_sdk PRIVATE ${halo3_defines})
target_compile_options(halo3_sdk PRIVATE ${halo3_flags} "SHELL:-include ${HALO3_PORT}/sdk/runtime/port_abi.h")
target_include_directories(halo3_sdk PRIVATE ${halo3_includes})
target_include_directories(halo3_sdk SYSTEM PRIVATE ${halo3_system_includes})

# The title-side hooks (port/app), built like the SDK.
foreach(extra IN ITEMS achievements_exit_flush bot_lobby campaign_bot guide_ingame_ui guide_menu high_hz_interpolation
    invite_lobby mp_bots start_menu_pc_settings ui_mouse)
  target_sources(halo3_sdk PRIVATE "${HALO3_PORT}/app/features/${extra}.cpp")
endforeach()
target_sources(halo3_sdk PRIVATE "${HALO3_PORT}/app/title_hooks_macos.cpp")
target_compile_definitions(halo3_sdk PRIVATE HALO3_NO_AUTO_HOPPER=1)
target_compile_options(halo3_sdk PRIVATE -iquote "${HALO3_PORT}/sdk")
# Host-ABI Detour navmesh runtime behind the PORT_MS_ABI C boundary (bot_nav_*).
file(GLOB halo3_detour_sources CONFIGURE_DEPENDS "${HALO3_REPO}/third_party/recastnavigation/Detour/Source/*.cpp")
add_library(halo3_botnav OBJECT
  "${HALO3_PORT}/sdk/bots/navigation.cc"
  "${HALO3_PORT}/sdk/navmesh/navmesh.cpp"
  "${HALO3_PORT}/sdk/navmesh/query.cpp"
  ${halo3_detour_sources})
target_compile_features(halo3_botnav PRIVATE cxx_std_17)
target_compile_definitions(halo3_botnav PRIVATE H3NAV_BUILD=1)
target_compile_options(halo3_botnav PRIVATE -fexceptions -fvisibility=hidden)
target_include_directories(halo3_botnav PRIVATE "${HALO3_REPO}/third_party/recastnavigation/Detour/Include")
if(CMAKE_BUILD_TYPE STREQUAL "Release" OR HALO3_RELEASE_BUILD)
  target_compile_definitions(halo3_sdk PRIVATE HALO3_RELEASE_BUILD=1)
endif()
set(logo_source "${HALO3_PORT}/app/features/h3_hd_logo.cpp")
set(logo_images "${CMAKE_CURRENT_BINARY_DIR}/h3_hd_logo.png" "${CMAKE_CURRENT_BINARY_DIR}/bungie_hd_logo.png")
add_custom_command(OUTPUT ${logo_images}
  COMMAND bash "${HALO3_PORT}/app/render-menu-logos.sh" "${CMAKE_CURRENT_BINARY_DIR}"
  DEPENDS "${HALO3_PORT}/app/render-menu-logos.sh" "${HALO3_PORT}/app/assets/halo-3-menu-press.svg"
          "${HALO3_PORT}/app/assets/bungie-halo-3-menu.svg" VERBATIM)
target_sources(halo3_sdk PRIVATE "${logo_source}")
set_source_files_properties("${logo_source}" PROPERTIES OBJECT_DEPENDS "${logo_images}"
  COMPILE_OPTIONS "--embed-dir=${CMAKE_CURRENT_BINARY_DIR}")

# Stage-1 link: a trial link lists what is undefined, port/tools/stubgen defines it, the final link makes the Mach-O
# binary (port/build/link-stage1.sh). The game and SDK objects go through the Mach-O game pass first.
find_program(HALO3_LLVM_CONFIG NAMES llvm-config-22 llvm-config NO_CMAKE_FIND_ROOT_PATH REQUIRED)
set(pass "${CMAKE_BINARY_DIR}/macho-game-pass${CMAKE_SHARED_MODULE_SUFFIX}")
add_custom_command(OUTPUT "${pass}"
  COMMAND bash "${HALO3_PORT}/tools/macho/build-pass.sh" "${HALO3_LLVM_CONFIG}" "${CMAKE_CXX_COMPILER}"
      "${HALO3_PORT}/tools/macho/game-pass.cpp" "${pass}"
  DEPENDS "${HALO3_PORT}/tools/macho/build-pass.sh" "${HALO3_PORT}/tools/macho/game-pass.cpp" VERBATIM)
add_custom_target(macho_game_pass DEPENDS "${pass}")
foreach(group IN ITEMS game sdk)
  add_dependencies(halo3_${group} macho_game_pass)
  target_compile_options(halo3_${group} PRIVATE "-fpass-plugin=${pass}")
endforeach()
get_target_property(macos_sdk_sources halo3_sdk SOURCES)
set_property(SOURCE ${halo3_sources} ${macos_sdk_sources} APPEND PROPERTY OBJECT_DEPENDS "${pass}")
set_target_properties(halo3_game halo3_sdk PROPERTIES POSITION_INDEPENDENT_CODE OFF)
set(halo3_object_list "")
foreach(group IN ITEMS game runtime data gpu sdk botnav)
  string(APPEND halo3_object_list "$<JOIN:$<TARGET_OBJECTS:halo3_${group}>,\n>\n")
endforeach()
file(GENERATE OUTPUT "${CMAKE_BINARY_DIR}/stage1-objects.txt" CONTENT "${halo3_object_list}")
add_custom_target(halo3 ALL
  COMMAND "${HALO3_PORT}/build/link-stage1.sh" macos "${CMAKE_BINARY_DIR}" "${HALO3_RETAIL_PE}" aarch64
    "${CMAKE_C_COMPILER}" "${CMAKE_OSX_SYSROOT}" "${CMAKE_OSX_DEPLOYMENT_TARGET}"
  DEPENDS halo3_game halo3_sdk halo3_gpu halo3_runtime halo3_data halo3_botnav USES_TERMINAL)
if(CMAKE_HOST_APPLE)
  find_program(HALO3_PYTHON NAMES python3 NO_CMAKE_FIND_ROOT_PATH REQUIRED)
  add_custom_command(OUTPUT "${CMAKE_BINARY_DIR}/halo3.metallib"
    COMMAND "${HALO3_PYTHON}" "${HALO3_PORT}/tools/metal/shaders.py" --output "${CMAKE_BINARY_DIR}/halo3.metallib"
    DEPENDS "${HALO3_PORT}/tools/metal/shaders.py" "${HALO3_PORT}/sdk/d3d/metal_rect.metal" VERBATIM)
  set(HALO3_TOOLS_DIR "" CACHE PATH "Prebuilt xiso/xex2pe/shaderpack for the macOS app (empty: build with Odin)")
  add_custom_target(halo3_app
    COMMAND "${CMAKE_COMMAND}" -E env "HALO3_TOOLS_DIR=${HALO3_TOOLS_DIR}"
      bash "${HALO3_PORT}/packaging/macos/package.sh" "${CMAKE_BINARY_DIR}"
    DEPENDS halo3 "${CMAKE_BINARY_DIR}/halo3.metallib" USES_TERMINAL VERBATIM)
  add_custom_target(halo3_dmg
    COMMAND bash "${HALO3_PORT}/packaging/macos/make-dmg.sh" "${CMAKE_BINARY_DIR}/Halo 3.app"
      "${CMAKE_BINARY_DIR}/Halo3-macOS-arm64.dmg"
    BYPRODUCTS "${CMAKE_BINARY_DIR}/Halo3-macOS-arm64.dmg" "${CMAKE_BINARY_DIR}/Halo3-macOS-arm64.dmg.sha256"
    DEPENDS halo3_app USES_TERMINAL VERBATIM
    COMMENT "Packaging the macOS Apple Silicon DMG")
endif()
