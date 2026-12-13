# SPDX-FileCopyrightText: © 2026 Alexandros Theodotou <alex@zrythm.org>
# SPDX-License-Identifier: LicenseRef-ZrythmLicense
#
# Re-verify the Windows-on-ARM overlay at configure time.
#
# The build driver applies the overlay before configuring, so this hook is not the only
# thing standing between a clean checkout and an unpatched dependency tree. It exists
# because that ordering is easy to break by hand: running cmake directly, or re-running a
# configured build directory after re-syncing ext/, produces a build that compiles, passes
# its own tests, and silently lacks the SIMD and stack-walking changes the whole port is
# about. Re-running the engine here makes that state impossible to reach quietly, because
# the engine reports per-file state and exits non-zero on any anchor it cannot match.
#
# Paths are supplied by the build driver as cache variables, since the manifest lives in
# the overlay repository rather than in the source tree being configured. The historical
# in-tree locations are still used when those variables are absent, so a checkout that
# carries the overlay inside itself keeps working unchanged.

# The name is the one the patched CMakeLists calls. It is a build-system identifier
# inside files meant to go back upstream, so it has to match upstream's own naming -
# renaming it here would just mean the patch no longer configures. See
# docs/TRADEMARKS.md for where the project name may and may not appear.
function (zrythm_apply_arm64_overlay)
  if (NOT ZRYTHM_BUILD_OVERLAY)
    message (STATUS "build overlay: disabled (ZRYTHM_BUILD_OVERLAY=OFF)")
    return ()
  endif ()

  if (NOT WIN32)
    message (STATUS "build overlay: skipped (not Windows)")
    return ()
  endif ()

  # Only relevant to Windows on ARM: elsewhere the rules target macros the
  # corresponding code never consults, so skip rather than churn unrelated trees.
  set (_arch "${CMAKE_SYSTEM_PROCESSOR}|${CMAKE_CXX_COMPILER_ARCHITECTURE_ID}|${CMAKE_C_COMPILER_ARCHITECTURE_ID}")
  if (NOT _arch MATCHES "ARM64|arm64|aarch64|AARCH64")
    message (STATUS "build overlay: skipped (target architecture is not ARM64: ${_arch})")
    return ()
  endif ()

  set (_manifest "${ZRYTHM_BUILD_OVERLAY_MANIFEST}")
  set (_engine "${ZRYTHM_BUILD_OVERLAY_ENGINE}")
  if (NOT _manifest)
    set (_manifest "${CMAKE_SOURCE_DIR}/build-overlays/windows-arm64/overlay.json")
  endif ()
  if (NOT _engine)
    set (_engine "${CMAKE_SOURCE_DIR}/scripts/apply_build_overlay.py")
  endif ()
  if (NOT EXISTS "${_manifest}" OR NOT EXISTS "${_engine}")
    message (FATAL_ERROR
      "build overlay: manifest or engine not found (manifest=${_manifest} engine=${_engine}). "
      "Pass -DZRYTHM_BUILD_OVERLAY_MANIFEST and -DZRYTHM_BUILD_OVERLAY_ENGINE, or run the "
      "build driver, which supplies both.")
  endif ()

  if (NOT Python3_EXECUTABLE)
    find_program (_woa_python NAMES python python3 py)
    if (NOT _woa_python)
      message (FATAL_ERROR "build overlay: no Python interpreter to run ${_engine}")
    endif ()
    set (Python3_EXECUTABLE "${_woa_python}")
  endif ()

  set (_mode apply)
  if (ZRYTHM_BUILD_OVERLAY_CHECK)
    set (_mode check)
  endif ()

  execute_process (
    COMMAND "${Python3_EXECUTABLE}" "${_engine}"
            --root "${CMAKE_SOURCE_DIR}" --overlay "${_manifest}" --mode ${_mode}
    RESULT_VARIABLE _res
    OUTPUT_VARIABLE _out
    ERROR_VARIABLE _err
    OUTPUT_STRIP_TRAILING_WHITESPACE)

  # one message per output line, so the report stays readable in a CMake log
  string (REPLACE "\r\n" "\n" _out "${_out}")
  string (REPLACE ";" "\n" _out "${_out}")   # semicolons are message list separators
  string (APPEND _out "\n")
  while (_out MATCHES "([^\n]*)\n(.*)")
    set (_line "${CMAKE_MATCH_1}")
    set (_out "${CMAKE_MATCH_2}")
    if (NOT _line STREQUAL "")
      message (STATUS "overlay| ${_line}")
    endif ()
  endwhile ()

  if (NOT _res EQUAL 0)
    message (FATAL_ERROR
      "build overlay failed (mode=${_mode}, exit ${_res}):\n${_out}\n${_err}\n"
      "Re-run manually for details: \"${Python3_EXECUTABLE}\" \"${_engine}\" --mode ${_mode}")
  endif ()

  set (ZRYTHM_ARM64_OVERLAY_APPLIED ON PARENT_SCOPE)
endfunction ()
