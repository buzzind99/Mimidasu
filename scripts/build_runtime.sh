#!/usr/bin/env bash
#
# Build the CrispASR native runtime (one-time, dev machine) and
# install its SDK into the repo so the app can link/load it.
#
#   scripts/build_runtime.sh           # Metal (GPU) build — default
#   scripts/build_runtime.sh --cpu     # CPU-only build for debugging
#
# Outputs:
#   local/install/crispasr/                          SDK prefix (libs, headers, CLI)
#   local/frameworks/crispasr/libcrispasr.dylib + ggml companions
#   local/frameworks/crispasr/libcrispasr-app.dylib  app-sized relink
#   Mimidasu/native/include/crispasr/crispasr_session.h  refreshed stable header
#
# The dylib set is isolated in a `crispasr/` subdirectory (ids and load
# commands use @loader_path/@rpath into that directory).
#
# Prereqs: xcode-select --install; brew install cmake ninja
#   (CMake >= 3.26)

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VENDOR_DIR="${REPO_ROOT}/vendor/CrispASR"
SDK_DIR="${REPO_ROOT}/local/install/crispasr"
FRAMEWORKS_DIR="${REPO_ROOT}/local/frameworks/crispasr"
UPSTREAM="https://github.com/CrispStrobe/CrispASR.git"
CRISPASR_REF="${CRISPASR_REF:-1c8cfaab997d4bec962faa0079798219f3af62b8}"
BUILD_DIR="build"

# The shipped dylibs must load on the app's deployment target; the floor lives
# in one place so the build flags and the packaging gate cannot drift.
# shellcheck source=scripts/lib/macos_floor.sh
source "${REPO_ROOT}/scripts/lib/macos_floor.sh"

GGML_METAL=ON
# Release portability: GGML_NATIVE=ON tunes the CPU backend to the build host's
# chip (-mcpu=native), which can SIGILL on older Apple Silicon. Local dev can
# opt back in with GGML_NATIVE=ON.
GGML_NATIVE="${GGML_NATIVE:-OFF}"
if [[ "${1:-}" == "--cpu" ]]; then
  GGML_METAL=OFF
fi

echo "==> CrispASR runtime build (GGML_METAL=${GGML_METAL}, GGML_NATIVE=${GGML_NATIVE}, floor macOS ${MACOS_FLOOR})"

# 1. Clone + submodules (ggml is a submodule; the CLI also needs c2pa-audio)
if [[ ! -d "${VENDOR_DIR}" ]]; then
  echo "==> Cloning ${UPSTREAM} (pinned ${CRISPASR_REF})"
  git clone "${UPSTREAM}" "${VENDOR_DIR}"
  git -C "${VENDOR_DIR}" checkout -q "${CRISPASR_REF}"
else
  current_ref="$(git -C "${VENDOR_DIR}" rev-parse HEAD 2>/dev/null || true)"
  if [[ "${current_ref}" != "${CRISPASR_REF}" ]]; then
    echo "WARNING: vendor/CrispASR is at ${current_ref:-<unknown>}, pinned ref is ${CRISPASR_REF}"
    echo "         Override CRISPASR_REF to build a different commit intentionally."
  fi
fi
pushd "${VENDOR_DIR}" >/dev/null
git submodule update --init --recursive

# Homebrew's libsentencepiece links abseil without re-exporting its symbols,
# which breaks the final link of libcrispasr. It is only used by the
# irodori-tts backend (TTS — unused by Mimidasu), so drop the optional link and
# let that backend fall back to its built-in tokenizer.
perl -0pi -e 's/find_library\(SENTENCEPIECE_LIB sentencepiece\)\nif\(SENTENCEPIECE_LIB\)\n.*?\nendif\(\)\n//s' \
  src/CMakeLists.txt
# The strip above is a silent no-op if upstream reformats that block; fail
# loudly here instead of linking Homebrew sentencepiece/abseil into the
# runtime (no downstream gate inspects load commands for either).
if grep -q "find_library(SENTENCEPIECE_LIB" src/CMakeLists.txt; then
  echo "ERROR: sentencepiece strip did not apply to src/CMakeLists.txt" >&2
  echo "       Upstream may have reformatted the block; update the perl" >&2
  echo "       pattern in build_runtime.sh before rebuilding." >&2
  exit 1
fi
if grep -q "irodori-tts PUBLIC \${SENTENCEPIECE_LIB}" src/CMakeLists.txt; then
  echo "ERROR: sentencepiece link survived the strip in src/CMakeLists.txt" >&2
  exit 1
fi

# 2. Configure + build
echo "==> Configuring"
EXTRA_CMAKE_ARGS=(
  -DGGML_METAL="${GGML_METAL}"
  # Embed the Metal shader library into libggml-metal (the default when
  # GGML_METAL is ON) so nothing besides the dylibs needs staging.
  -DGGML_METAL_EMBED_LIBRARY="${GGML_METAL}"
  # Portability: stamp every Mach-O (and the relink below, which inherits the
  # scraped link command) with the app's floor instead of the build host's OS.
  -DCMAKE_OSX_DEPLOYMENT_TARGET="${MACOS_FLOOR}"
  # Keep the CPU backend on a baseline ISA so older Apple Silicon can't SIGILL.
  -DGGML_NATIVE="${GGML_NATIVE}"
  # Propagate -mmacosx-version-min to the Metal compiler for the embedded
  # shader library; ggml defaults this to empty (= host/SDK version).
  -DGGML_METAL_MACOSX_VERSION_MIN="${MACOS_FLOOR}"
  # Shared libcrispasr dylib exposing the crispasr_session C ABI.
  -DBUILD_SHARED_LIBS=ON
  -DCRISPASR_BUILD_TESTS=OFF
  -DCRISPASR_BUILD_SERVER=OFF
  # Size: LTO lets the compiler fold cross-translation-unit code, dedupe
  # template instantiations and drop code the link can prove unused. The
  # shipped copies are stripped in scripts/lib/staging.sh as well.
  -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=ON
  -DGGML_LTO=ON
)
cmake -B "${BUILD_DIR}" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  "${EXTRA_CMAKE_ARGS[@]}"

echo "==> Building (this takes a while)"
cmake --build "${BUILD_DIR}" -j"$(sysctl -n hw.ncpu)" --target crispasr-cli crispasr-lib
popd >/dev/null

# 3. Collect artifacts into the local prefix. The build tree produces
#    bin/crispasr (CLI), src/libcrispasr.dylib, and the ggml companion dylibs.
echo "==> Installing to ${SDK_DIR}"
BUILD_BIN="${VENDOR_DIR}/${BUILD_DIR}/bin"
mkdir -p "${SDK_DIR}/bin" "${SDK_DIR}/lib" "${SDK_DIR}/include/crispasr"
# Drop the previous build's dylibs so a --cpu rebuild cannot inherit a stale
# Metal library from the SDK prefix.
rm -f "${SDK_DIR}/lib"/*.dylib
cp -f "${BUILD_BIN}/crispasr" "${SDK_DIR}/bin/crispasr"
# The previous run's app-sized dylib also lives in the build tree, but it is
# not an SDK output (section 4b rebuilds it). Excluding it keeps a failed
# relink from leaving an older app runtime for staging to ship.
find "${VENDOR_DIR}/${BUILD_DIR}/src" "${VENDOR_DIR}/${BUILD_DIR}/ggml/src" \
  -name "*.dylib" ! -name "libcrispasr-app.dylib" | while read -r dylib; do
  cp -f "${dylib}" "${SDK_DIR}/lib/"
done
# The build tree itself may retain a Metal dylib from an earlier build; a
# CPU-only runtime must not ship it (staging fails loudly instead of picking
# up an unused copy).
if [[ "${GGML_METAL}" == "OFF" ]]; then
  rm -f "${SDK_DIR}/lib"/libggml-metal*.dylib
fi
cp -f "${VENDOR_DIR}/include/crispasr.h" \
      "${VENDOR_DIR}/include/crispasr_session.h" \
      "${SDK_DIR}/include/crispasr/"

# 4. Stage dylibs into local/frameworks/crispasr. Every dylib gets its
#    build-tree RPATHs stripped and @loader_path added instead, so the set
#    resolves its own @rpath dependencies (CMake names them @rpath/<lib>)
#    from its own directory — no consumer rpath config required and no
#    dependency on this dev machine's build tree.
echo "==> Staging into ${FRAMEWORKS_DIR}"
strip_rpaths() {
  local f="$1" path
  for path in $(otool -l "$f" | awk '/LC_RPATH/{getline; getline; print $2}'); do
    install_name_tool -delete_rpath "$path" "$f" 2>/dev/null || true
  done
  install_name_tool -add_rpath "@loader_path" "$f" 2>/dev/null || true
}
mkdir -p "${FRAMEWORKS_DIR}"
# Drop the previous build's staged copies first: a --cpu rebuild must not
# leave a Metal dylib behind for staging to ship. The build tree's own alias
# copies are re-copied below; staging ships only the named `.1`/unversioned
# files. The VAD model is data and stays.
rm -f "${FRAMEWORKS_DIR}"/*.dylib "${FRAMEWORKS_DIR}/crispasr"
# The CPU-baseline marker describes the runtime in this directory; drop the
# previous run's value while the staged copies are replaced, and write it back
# only once staging (including the relink) has succeeded. A failed rebuild then
# cannot leave an "OFF" marker next to a newly staged native-tuned runtime.
rm -f "${FRAMEWORKS_DIR}/.ggml_native"
for dylib in "${SDK_DIR}"/lib/*.dylib; do
  name="$(basename "${dylib}")"
  cp -f "${dylib}" "${FRAMEWORKS_DIR}/${name}"
  install_name_tool -id "@rpath/${name}" "${FRAMEWORKS_DIR}/${name}"
  strip_rpaths "${FRAMEWORKS_DIR}/${name}"
  # The SDK copy above stays unstripped for manual debugging; the copy the
  # dev app loads is stripped so the dev bundle matches the shipped footprint.
  strip -x "${FRAMEWORKS_DIR}/${name}"
done
# A copy of the CLI next to the dylibs is handy for manual debugging.
cp -f "${SDK_DIR}/bin/crispasr" "${FRAMEWORKS_DIR}/crispasr"
strip_rpaths "${FRAMEWORKS_DIR}/crispasr"

# 4b. Build the app-sized libcrispasr for the shipped bundle.
#
# The runtime exports the whole CLI/binding surface (every ASR, TTS, diarization
# and music backend) but the app only resolves a small set of symbols with
# dlsym (Mimidasu/ASR/CrispASRLibrary.swift). Relink the same objects with a
# dead-strip and an export whitelist derived from that file: only those symbols
# stay visible, so the linker drops every unreferenced backend. The full
# libcrispasr.dylib stays in place for the CLI/dev runtime; staging swaps this
# trimmed copy in for the app bundle.
echo "==> Relinking app-sized libcrispasr"
FULL_REL="$(cd "${VENDOR_DIR}/${BUILD_DIR}" && find src -maxdepth 1 -type f -name 'libcrispasr.*.dylib' | sort -V | tail -1)"
if [[ -z "${FULL_REL}" ]]; then
  echo "ERROR: no libcrispasr dylib found in ${VENDOR_DIR}/${BUILD_DIR}/src" >&2
  exit 1
fi
EXPORTS_FILE="${VENDOR_DIR}/${BUILD_DIR}/crispasr-app-exports.txt"
: > "${EXPORTS_FILE}"
AVAILABLE_SYMBOLS="$(nm -gU "${VENDOR_DIR}/${BUILD_DIR}/${FULL_REL}" | awk '{print $3}' | sort -u)"
while IFS= read -r symbol; do
  [[ -n "${symbol}" ]] || continue
  macho_symbol="_${symbol}"
  # Optional symbols (VAD dispatcher, shutdown) may be absent on older
  # runtimes; every required session symbol must be there.
  if grep -qx "${macho_symbol}" <<<"${AVAILABLE_SYMBOLS}"; then
    printf '%s\n' "${macho_symbol}" >> "${EXPORTS_FILE}"
  fi
done < <(sed -n 's/.*fn("\([A-Za-z0-9_]*\)".*/\1/p' \
  "${REPO_ROOT}/Mimidasu/ASR/CrispASRLibrary.swift" | sort -u)
for required in crispasr_set_gpu_backend crispasr_session_open_explicit \
  crispasr_session_close crispasr_session_transcribe_lang \
  crispasr_session_result_n_segments crispasr_session_result_segment_text \
  crispasr_session_result_segment_t0 crispasr_session_result_segment_t1 \
  crispasr_session_result_free crispasr_detect_backend_from_gguf; do
  if ! grep -qx "_${required}" "${EXPORTS_FILE}"; then
    echo "ERROR: required symbol ${required} is missing from ${FULL_REL}" >&2
    exit 1
  fi
done

LINK_CMD="$(cd "${VENDOR_DIR}/${BUILD_DIR}" && ninja -t commands "${FULL_REL}" | tail -1)"
LINK_CMD="${LINK_CMD#: && }"
LINK_CMD="${LINK_CMD% && :}"
RELINK_CMD="${LINK_CMD/ -o ${FULL_REL}/ -o src/libcrispasr-app.dylib}"
if [[ "${RELINK_CMD}" == "${LINK_CMD}" ]]; then
  # Never fall through: running the unmodified command would relink the full
  # runtime with the trimmed export list and overwrite it.
  echo "ERROR: could not retarget the link command for ${FULL_REL}" >&2
  echo "       expected an '-o ${FULL_REL}' argument; refusing to overwrite the full runtime." >&2
  exit 1
fi
rm -f "${VENDOR_DIR}/${BUILD_DIR}/src/libcrispasr-app.dylib"
# A failed relink must leave the app runtime missing, never a previous copy
# that staging would accept.
rm -f "${FRAMEWORKS_DIR}/libcrispasr-app.dylib"
(cd "${VENDOR_DIR}/${BUILD_DIR}" && eval "${RELINK_CMD} -Wl,-dead_strip -Wl,-x -Wl,-exported_symbols_list,${EXPORTS_FILE}")
TRIMMED="${VENDOR_DIR}/${BUILD_DIR}/src/libcrispasr-app.dylib"
install_name_tool -id "@rpath/libcrispasr.dylib" "${TRIMMED}"
strip_rpaths "${TRIMMED}"
strip -x "${TRIMMED}"
cp -f "${TRIMMED}" "${FRAMEWORKS_DIR}/libcrispasr-app.dylib"
echo "    $(basename "${TRIMMED}"): $(stat -f%z "${TRIMMED}") bytes, $(wc -l < "${EXPORTS_FILE}" | tr -d ' ') exported symbols"

# 5. Refresh the vendored stable headers used by the engine.
mkdir -p "${REPO_ROOT}/Mimidasu/native/include/crispasr"
cp -f "${SDK_DIR}/include/crispasr/crispasr.h" \
      "${SDK_DIR}/include/crispasr/crispasr_session.h" \
      "${REPO_ROOT}/Mimidasu/native/include/crispasr/"

# 6. Fetch the FireRedVAD model used for speech endpointing (2.4 MB). The
#    dylib dispatches on the basename, so it must keep this exact name;
#    package.sh bundles it along with the dylibs.
VAD_MODEL="${FRAMEWORKS_DIR}/firered-vad.gguf"
VAD_URL="https://huggingface.co/cstr/firered-vad-GGUF/resolve/main/firered-vad.gguf"
# Pinned digest: this model gets bundled into release DMGs, so its integrity
# is enforced on every build (existing or freshly downloaded).
VAD_SHA256="${VAD_SHA256:-72d37db1a5d2a9db386d1452b3f54d13f97bea79710105fc65acd050ea7db600}"
if [[ ! -f "${VAD_MODEL}" ]]; then
  echo "==> Fetching FireRedVAD model"
  curl -fL --retry 3 -o "${VAD_MODEL}" "${VAD_URL}"
fi
echo "==> Verifying FireRedVAD model"
vad_actual="$(shasum -a 256 "${VAD_MODEL}" | awk '{print $1}')"
if [[ "${vad_actual}" != "${VAD_SHA256}" ]]; then
  echo "ERROR: FireRedVAD model SHA-256 mismatch" >&2
  echo "       expected ${VAD_SHA256}" >&2
  echo "       got      ${vad_actual}" >&2
  rm -f "${VAD_MODEL}"
  exit 1
fi

# 7. Ad-hoc sign everything so the app loads it locally. (-type f keeps the
#    crispasr directory itself out — signing a directory creates a
#    _CodeSignature that then breaks the app bundle's outer seal.)
echo "==> Ad-hoc signing"
find "${FRAMEWORKS_DIR}" -type f \( -name "*.dylib" -o -name crispasr -o -name "*.gguf" \) | while read -r f; do
  codesign --force --sign - "${f}"
done

# Record the CPU baseline the staged runtime was built with. Packaging refuses
# a runtime whose marker says ON: GGML_NATIVE=ON tunes for the build host
# (-mcpu=native) and can SIGILL on older Apple Silicon, so it stays a
# local-dev override. Written last — after every artifact is staged, verified
# and signed — so it never describes a build that did not finish.
printf '%s\n' "${GGML_NATIVE}" > "${FRAMEWORKS_DIR}/.ggml_native"

echo
echo "Done. The app picks up the runtime from ${FRAMEWORKS_DIR} when run from"
echo "this checkout; scripts/package.sh bundles it into Mimidasu.app/Contents/Frameworks."
