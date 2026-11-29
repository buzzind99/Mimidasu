#!/usr/bin/env bash
#
# Shared packaging helpers sourced by scripts/package.sh (DMG) and
# scripts/package_mas.sh (Mac App Store).
#
# The caller must set:
#   REPO_ROOT      absolute repo root
#   SIGN_IDENTITY  codesign identity ("Mimidasu Dev", ad-hoc "-", or
#                  "Apple Distribution: …" for MAS)
# and may set:
#   CS_HARDEN      array of extra codesign flags (e.g. --timestamp)
#
# Not executable on its own.

# The floor is owned by macos_floor.sh so the runtime build and this packaging
# gate share one definition (see also its header).
# shellcheck source=scripts/lib/macos_floor.sh
source "${REPO_ROOT}/scripts/lib/macos_floor.sh"

jmdict_artifact_tag() {
  # releaseTag + "." + buildRevision — the artifact name keys on both (see
  # scripts/build_dictionary.sh's ARTIFACT_TAG).
  local pin_swift="${REPO_ROOT}/Mimidasu/Dictionary/JMDictPin.swift"
  local tag rev
  tag="$(sed -n 's/.*static let releaseTag = "\(.*\)"/\1/p' "${pin_swift}" | head -1)"
  rev="$(sed -n 's/.*static let buildRevision = "\(.*\)"/\1/p' "${pin_swift}" | head -1)"
  if [[ -z "${tag}" || -z "${rev}" ]]; then
    echo "ERROR: cannot extract releaseTag/buildRevision from ${pin_swift}; update this helper." >&2
    return 1
  fi
  printf '%s.%s\n' "${tag}" "${rev}"
}

# Every file stage_runtime copies out of local/frameworks/crispasr. The
# pre-build gate and the staging loop share this list so the gate can never
# pass something staging will later reject.
staged_crispasr_files() {
  printf '%s\n' \
    libcrispasr.dylib \
    libggml.0.dylib \
    libggml-base.0.dylib \
    libggml-cpu.0.dylib \
    libggml-metal.0.dylib \
    libggml-blas.0.dylib \
    firered-vad.gguf
}

# The app-sized runtime is relinked from the dlsym manifest in
# CrispASRLibrary; a stale copy from an older build can exist at the expected
# path and still package. Check the required session exports rather than
# existence alone. Backend detection is deliberately not required: the engine
# falls back to the GGUF file name, so a pre-detection runtime still runs.
app_runtime_has_symbols() {
  local dylib="$1" exported symbol
  exported="$(nm -gU "${dylib}" 2>/dev/null | awk '{print $3}')" || return 1
  [[ -n "${exported}" ]] || return 1
  for symbol in \
    _crispasr_set_gpu_backend \
    _crispasr_session_open_explicit \
    _crispasr_session_close \
    _crispasr_session_transcribe_lang \
    _crispasr_session_result_n_segments \
    _crispasr_session_result_segment_text \
    _crispasr_session_result_free; do
    grep -qx "${symbol}" <<<"${exported}" || return 1
  done
}

# Newest macOS minos of a Mach-O ("27.0" …) across all of its slices; empty when
# no slice reports a readable macOS minimum. Two load-command forms carry one:
#   LC_BUILD_VERSION       → `platform MACOS` followed by `minos <version>`
#   LC_VERSION_MIN_MACOSX  → `version <version>` (legacy toolchains)
# Per-slice platform matters: an IOS/IOSSIM/WATCHOS/TVOS/MACCATALYST slice has
# no macOS minos — dyld on macOS refuses it — so it is skipped rather than
# compared against a macOS floor, and a slice header resets the command state
# so one slice never inherits another's `cmd`/`platform`.
#
# vtool's status is part of the answer: a fat Mach-O with one corrupt slice
# prints the healthy slices and then exits nonzero, and that printed subset is
# not a verification. A nonzero status (or a toolchain vtool cannot run)
# returns empty, and the caller fails closed.
#
# The awk patterns are anchored on the first field rather than a bare
# `/minos/`: the report opens with the file's path as a header line, so an
# unanchored match could catch the path and print the wrong field. `$1 ==
# "minos"` matches only the version line (`    minos 15.5`), and the command +
# platform gate keeps it to a readable macOS LC_BUILD_VERSION / legacy form.
# Slices are compared with version_is_newer (component-wise numeric), not as
# strings — "27.0" is newer than "15.5" while "9.5" is not.
macho_minos() {
  local path="$1" report slice newest=""
  # Capture status and output together: vtool can emit a readable slice and
  # still fail (another slice is corrupt), so the exit status must veto the
  # whole answer instead of being swallowed by the pipeline.
  if ! report="$(vtool -show-build "${path}" 2>/dev/null)"; then
    printf '\n'
    return 0
  fi
  while IFS= read -r slice; do
    [[ -n "${slice}" ]] || continue
    if [[ -z "${newest}" ]] || version_is_newer "${slice}" "${newest}"; then
      newest="${slice}"
    fi
  done < <(printf '%s\n' "${report}" | awk '
    function is_dotted(v) { return v ~ /^[0-9]+(\.[0-9]+)*$/ }
    /\(architecture / { cmd = ""; platform = ""; next }
    $1 == "cmd" { cmd = $2; platform = ""; next }
    $1 == "platform" { if (cmd == "LC_BUILD_VERSION") platform = $2; next }
    $1 == "minos" {
      if (cmd == "LC_BUILD_VERSION" && platform == "MACOS" && is_dotted($2)) print $2
      next
    }
    $1 == "version" {
      if (cmd == "LC_VERSION_MIN_MACOSX" && is_dotted($2)) print $2
      next
    }
  ')
  printf '%s\n' "${newest}"
}

# True (exit 0) when dotted version $1 is strictly newer than dotted version
# $2, compared component-wise as numbers ("27.0" is newer than "15.5" but "9.5"
# is not). Any number of components is accepted.
version_is_newer() {
  awk -v actual="$1" -v floor="$2" 'BEGIN {
    na = split(actual, a, "."); nf = split(floor, f, ".")
    n = na > nf ? na : nf
    for (i = 1; i <= n; i++) {
      av = (i <= na) ? a[i] + 0 : 0
      fv = (i <= nf) ? f[i] + 0 : 0
      if (av != fv) exit (av > fv ? 0 : 1)
    }
    exit 1
  }'
}

# Classify path $1, printed on stdout:
#   macho      — the first four bytes are a Mach-O magic (thin or fat)
#   data       — a readable file without a Mach-O magic (the bundled VAD .gguf
#                and any other inert data file)
#   unreadable — an existing regular file whose first bytes could not be read
#   absent     — no regular file at that path (missing, directory, dangling
#                symlink); these are outside the gate's check set
# Always exits 0 so a caller can capture the answer under `set -e`; the caller
# decides whether an unreadable file is fatal. od reads the file directly: a
# `head | od` pipeline would hide head's failure behind od's success and
# classify an unreadable Mach-O as data. Both byte orders are accepted, for
# thin 32/64-bit images and for fat/fat64 containers (a big-endian image can
# still sit on an Apple Silicon disk).
macho_file_kind() {
  local path="$1" magic
  if [[ ! -f "${path}" ]]; then
    printf 'absent\n'
    return 0
  fi
  if ! magic="$(od -An -tx1 -N4 -- "${path}" 2>/dev/null)"; then
    printf 'unreadable\n'
    return 0
  fi
  # od pads and separates bytes (" fe ed fa cf"); collapse to "feedfacf".
  magic="${magic//[[:space:]]/}"
  case "${magic}" in
    feedface|cefaedfe|feedfacf|cffaedfe|cafebabe|bebafeca|cafebabf|bfbafeca)
      printf 'macho\n' ;;
    *) printf 'data\n' ;;
  esac
  return 0
}

# True (exit 0) when $1 is Mach-O. Thin wrapper over macho_file_kind for
# callers that only need the boolean; unreadable and absent paths are both
# "not Mach-O" here, so a floor gate must use macho_file_kind instead.
is_macho_file() {
  [[ "$(macho_file_kind "$1")" == "macho" ]]
}

# Refuse any Mach-O built for a macOS newer than MACOS_FLOOR: the file passes
# every presence check, yet dyld rejects it on the floor and the app silently
# falls back to the mock transcriber. Absent paths are skipped, so a --cpu
# runtime without the Metal dylib uses the same call as a Metal runtime, and
# data files (no Mach-O magic) are legitimately skipped: they carry no load
# commands and no `minos` to verify.
# Fail closed: a present regular file that cannot be read is a violation — it
# cannot be ruled out as Mach-O — and so is a Mach-O whose macOS `minos` cannot
# be read (missing vtool, broken DEVELOPER_DIR/toolchain, nonzero vtool status,
# corrupt slice, a non-macOS platform, or a binary with no recognised
# build-version load command). Only non-Mach-O data files are legitimately
# skipped: a gate that cannot verify the floor must not report that it did.
# Reports every offending file with its reason, then returns 1.
require_minos_floor() {
  # Without vtool nothing is verifiable: refuse to package rather than report a
  # floor nobody checked. (The magic check below can filter data files, but it
  # cannot read a Mach-O's build version — only vtool can — so its absence is
  # fatal.)
  if ! command -v vtool >/dev/null 2>&1; then
    echo "ERROR: vtool not found; cannot verify Mach-O build versions against the macOS ${MACOS_FLOOR} floor." >&2
    echo "       Install the Xcode command-line tools (xcode-select --install) or invoke it" >&2
    echo "       through xcrun (xcrun vtool), then repackage." >&2
    return 1
  fi
  local f minos kind violations=0
  for f in "$@"; do
    kind="$(macho_file_kind "${f}")"
    case "${kind}" in
      data|absent|"") continue ;;
      unreadable)
        echo "ERROR: ${f}" >&2
        echo "       exists but cannot be read, so it cannot be ruled out as Mach-O; its macOS" >&2
        echo "       ${MACOS_FLOOR} minos is unverified. Fix the file's permissions and repackage." >&2
        violations=1
        continue
        ;;
      macho) ;;
      *)
        echo "ERROR: ${f}" >&2
        echo "       has an unknown file classification (${kind}); cannot verify the macOS ${MACOS_FLOOR} floor." >&2
        violations=1
        continue
        ;;
    esac
    minos="$(macho_minos "${f}")"
    if [[ -z "${minos}" ]]; then
      echo "ERROR: ${f}" >&2
      echo "       is a Mach-O but vtool reported no readable macOS minos (LC_BUILD_VERSION or" >&2
      echo "       LC_VERSION_MIN_MACOSX); cannot verify the macOS ${MACOS_FLOOR} floor — check" >&2
      echo "       the Xcode toolchain, or the binary may have been built for another platform." >&2
      violations=1
      continue
    fi
    if version_is_newer "${minos}" "${MACOS_FLOOR}"; then
      echo "ERROR: ${f}" >&2
      echo "       is built for macOS ${minos}; the floor is ${MACOS_FLOOR}, so dyld cannot load it there." >&2
      violations=1
    fi
  done
  if (( violations )); then
    echo "ERROR: native runtime artifacts exceed the macOS ${MACOS_FLOOR} floor or could not be verified." >&2
    echo "       Fix: rebuild them with the floor set — scripts/build_runtime.sh passes" >&2
    echo "       -DCMAKE_OSX_DEPLOYMENT_TARGET=${MACOS_FLOOR}; libdictionary.dylib is rebuilt by" >&2
    echo "       scripts/build_tokenizer.sh. Then repackage." >&2
    return 1
  fi
  return 0
}

# The floor has one owner (macos_floor.sh), but project.yml restates it for
# Xcode's deployment target and nothing else ties the two together: bumping one
# side alone would leave the gate checking a floor the app is not built for
# (too low: the app's own Mach-O refuses to launch on the advertised floor; too
# high: the gate rejects exactly what the app promises). Parsed the way
# package.sh reads MARKETING_VERSION: first matching single-line setting.
require_floor_matches_project() {
  local project_yml="${REPO_ROOT}/project.yml" project_floor
  if [[ ! -f "${project_yml}" ]]; then
    echo "ERROR: ${project_yml} not found; cannot verify the macOS deployment target." >&2
    return 1
  fi
  project_floor="$(sed -n 's/^ *MACOSX_DEPLOYMENT_TARGET: *"\([^"]*\)".*/\1/p' "${project_yml}" | head -1 || true)"
  if [[ -z "${project_floor}" ]]; then
    echo "ERROR: could not read MACOSX_DEPLOYMENT_TARGET from ${project_yml}; update this guard." >&2
    return 1
  fi
  if [[ "${project_floor}" != "${MACOS_FLOOR}" ]]; then
    echo "ERROR: macOS floor drift: scripts/lib/macos_floor.sh sets MACOS_FLOOR=${MACOS_FLOOR}," >&2
    echo "       but project.yml sets MACOSX_DEPLOYMENT_TARGET: \"${project_floor}\"." >&2
    echo "       Update both (and deploymentTarget.macOS) so the gate checks the floor the app promises." >&2
    return 1
  fi
  return 0
}

# Fail before spending build time when any runtime artifact is absent, and
# refuse artifacts built for a newer macOS than the floor. A package without
# the ASR runtime runs as the labeled mock (Guideline 2.1, app completeness)
# and one without the dictionary can never start a session, so neither should
# ever be produced by a packaging step.
require_runtime_artifacts() {
  local ok=1 artifact_tag
  local crispasr_dir="${REPO_ROOT}/local/frameworks/crispasr"
  local shipped source
  # Mach-Os to verify against MACOS_FLOOR once presence is settled. The .gguf
  # is data and drops out of the minos check on its own.
  local -a minos_candidates=()
  # Checked first: a drifted floor weakens every result below, so report it
  # before the artifact diagnostics it would contaminate.
  if ! require_floor_matches_project; then
    ok=0
  fi
  if [[ ! -f "${REPO_ROOT}/local/frameworks/libdictionary.dylib" ]]; then
    echo "ERROR: dictionary runtime not built. Run scripts/build_tokenizer.sh first." >&2
    ok=0
  fi
  if [[ ! -f "${REPO_ROOT}/local/dictionaries/ipadic-mecab-2_7_0/system.dic.zst" ]]; then
    echo "ERROR: system.dic.zst not fetched. Run scripts/build_tokenizer.sh first." >&2
    ok=0
  fi
  artifact_tag="$(jmdict_artifact_tag)"
  if [[ ! -f "${REPO_ROOT}/local/dictionaries/jmdict-${artifact_tag}.sqlite.zst" ]]; then
    echo "ERROR: jmdict-${artifact_tag}.sqlite.zst not built. Run scripts/build_dictionary.sh first." >&2
    ok=0
  fi
  if [[ ! -d "${crispasr_dir}" ]]; then
    echo "ERROR: ASR runtime not built. Run scripts/build_runtime.sh first." >&2
    ok=0
  else
    while IFS= read -r shipped; do
      source="${crispasr_dir}/${shipped}"
      if [[ "${shipped}" == libcrispasr.dylib ]]; then
        source="${crispasr_dir}/libcrispasr-app.dylib"
        if [[ ! -f "${source}" ]]; then
          echo "ERROR: app-sized ASR runtime missing. Re-run scripts/build_runtime.sh." >&2
          ok=0
          continue
        fi
      fi
      if [[ ! -f "${source}" ]]; then
        echo "ERROR: ${shipped} missing from ${crispasr_dir}. Run scripts/build_runtime.sh first." >&2
        if [[ "${shipped}" == libggml-metal.0.dylib ]]; then
          echo "       (--cpu runtime builds don't produce it — package with the default Metal build)" >&2
        fi
        ok=0
      fi
      # Missing paths are skipped by require_minos_floor; present ones are
      # checked below, before staging copies anything.
      minos_candidates+=("${source}")
    done < <(staged_crispasr_files)
    if [[ -f "${crispasr_dir}/libcrispasr-app.dylib" ]] \
      && ! app_runtime_has_symbols "${crispasr_dir}/libcrispasr-app.dylib"; then
      echo "ERROR: app-sized ASR runtime is stale or incomplete. Re-run scripts/build_runtime.sh." >&2
      ok=0
    fi
  fi
  # The dictionary tokenizer dylib ships alongside the runtime and must load on
  # the same floor. Missing is already reported above; absent paths are skipped.
  minos_candidates+=("${REPO_ROOT}/local/frameworks/libdictionary.dylib")
  if ! require_minos_floor ${minos_candidates[@]+"${minos_candidates[@]}"}; then
    ok=0
  fi
  (( ok )) || exit 1
}

# Post-stage gate: every Mach-O actually inside the finished app bundle must
# honour the floor (require_runtime_artifacts checked the local/ sources they
# came from, not the staged copy). Contents/Frameworks/*.dylib and
# Contents/Frameworks/crispasr/*.dylib are the current shipping set, but a
# future embedded framework, XPC service, helper, extra executable in
# Contents/MacOS, or dylib in Contents/Resources would ship unchecked if this
# gate only globbed those directories. Every regular file in the bundle is
# therefore a candidate: data files drop out on the magic check, any Mach-O is
# checked. The main executable is also checked explicitly — it carries Xcode's
# deployment target as its LC_BUILD_VERSION minos, so it is the last spot where
# a project.yml/macos_floor.sh drift could turn into an app that launches above
# the advertised floor. Call after stage_runtime; exits the packaging script on
# violation.
require_bundled_minos_floor() {
  local app="$1"
  local executable="${app}/Contents/MacOS/Mimidasu"
  # Absence is only tolerated when there is no app directory at all (a caller
  # probing a bundle that does not exist yet). A present app missing its binary
  # is a staging bug, not a skip, and must not silently narrow this gate to the
  # files we happen to find.
  if [[ ! -d "${app}" ]]; then
    return 0
  fi
  if [[ ! -f "${executable}" ]]; then
    echo "ERROR: ${executable} is missing; cannot verify the packaged app's own minos." >&2
    exit 1
  fi
  # Enumerate every regular file, then run the floor gate over the whole set.
  # The listing goes through a temporary file rather than process substitution:
  # a failed find inside `<(...)` would be invisible and quietly narrow the
  # gate, and the gate must never report success over files it did not see.
  local listing
  if ! listing="$(mktemp "${TMPDIR:-/tmp}/mimidasu-bundle-files.XXXXXX")"; then
    echo "ERROR: cannot create a temporary file to enumerate ${app} for the minos gate." >&2
    exit 1
  fi
  if ! find "${app}" -type f -print0 > "${listing}"; then
    rm -f "${listing}"
    echo "ERROR: cannot enumerate ${app}; every bundled Mach-O must be verified against the macOS ${MACOS_FLOOR} floor." >&2
    exit 1
  fi
  local -a bundled_files=()
  local f
  while IFS= read -r -d '' f; do
    bundled_files+=("${f}")
  done < "${listing}"
  rm -f "${listing}"
  # find normally lists the main executable too; checking it again keeps the
  # rule independent of where the executable sits in the enumeration.
  bundled_files+=("${executable}")
  if ! require_minos_floor ${bundled_files[@]+"${bundled_files[@]}"}; then
    echo "ERROR: packaged app ${app} does not satisfy the macOS ${MACOS_FLOOR} Mach-O floor." >&2
    exit 1
  fi
}

# App Store upload validation rejects any package file that carries the
# com.apple.quarantine extended attribute (error 91109). Browser-downloaded
# inputs — the provisioning profile above all — pick the attribute up, and
# plain `cp` preserves it. Targeted deletion only: a blanket `xattr -c` would
# also try (and fail) to drop the system-managed com.apple.provenance.
strip_quarantine() {
  local app="$1"
  xattr -dr com.apple.quarantine "${app}" 2>/dev/null || true
}

# Hard gate after staging: a quarantine attribute that survives into the
# artifact fails the upload late (Transporter / App Store Connect), so fail
# here instead, listing the offending paths.
require_no_quarantine() {
  local app="$1" hits
  hits="$(xattr -r "${app}" 2>/dev/null | grep ': com.apple.quarantine$' | sed 's/: com.apple.quarantine$//' || true)"
  if [[ -n "${hits}" ]]; then
    echo "ERROR: quarantined files remain in the bundle:" >&2
    sed 's/^/  /' <<<"${hits}" >&2
    echo "  Strip with: xattr -dr com.apple.quarantine \"${app}\"" >&2
    exit 1
  fi
}

# Copy the runtime dylibs and bundled model data into the app bundle and sign
# every nested Mach-O with SIGN_IDENTITY.
stage_runtime() {
  local app="$1"
  require_runtime_artifacts

  local fwdir="${app}/Contents/Frameworks"
  local resdir="${app}/Contents/Resources"
  mkdir -p "${fwdir}" "${resdir}"

  # Dictionary tokenizer dylib — independent of the ASR runtime. Without it
  # the bundled dictionary model can never be decompressed. The local build
  # keeps its symbols; the shipped copy does not need them.
  cp -f "${REPO_ROOT}/local/frameworks/libdictionary.dylib" "${fwdir}/libdictionary.dylib"
  strip -x "${fwdir}/libdictionary.dylib"
  codesign --force --sign "${SIGN_IDENTITY}" ${CS_HARDEN[@]+"${CS_HARDEN[@]}"} "${fwdir}/libdictionary.dylib"

  # Bundled dictionary model — decompressed once on first launch (never
  # bundled decompressed, never downloaded).
  cp -f "${REPO_ROOT}/local/dictionaries/ipadic-mecab-2_7_0/system.dic.zst" "${resdir}/system.dic.zst"

  # JMDict lookup DB — versioned by pin tag + build revision
  # (Mimidasu/Dictionary/JMDictPin.swift, produced by
  # scripts/build_dictionary.sh). The versioned filename is the staleness
  # key: a new pin or a new ingestion recipe ships a new file; the stale one
  # is inert.
  local tag
  tag="$(jmdict_artifact_tag)"
  cp -f "${REPO_ROOT}/local/dictionaries/jmdict-${tag}.sqlite.zst" \
    "${resdir}/jmdict-${tag}.sqlite.zst"

  # The CrispASR dylib set is self-contained (its dylibs resolve their own
  # @rpath dependencies via a @loader_path RPATH), so it bundles as a plain
  # subdirectory of Contents/Frameworks — found at release time via the app's
  # `@executable_path/../Frameworks/crispasr` rpath (project.yml). Ship only
  # what the load commands name: the app dlopens `libcrispasr.dylib` and the
  # set loads the `.0` ggml names — the dev prefix additionally carries
  # versioned alias copies and an unused `libwhisper.dylib`/CLI that would
  # double the bundle for no benefit.
  local crispasr_dir="${fwdir}/crispasr"
  mkdir -p "${crispasr_dir}"
  local shipped source
  while IFS= read -r shipped; do
    # The shipped libcrispasr is the app-sized relink: the full dylib stays in
    # local/frameworks/crispasr for the CLI/dev runtime. Both resolve their
    # ggml companions from their own directory.
    source="${REPO_ROOT}/local/frameworks/crispasr/${shipped}"
    if [[ "${shipped}" == libcrispasr.dylib ]]; then
      source="${REPO_ROOT}/local/frameworks/crispasr/libcrispasr-app.dylib"
    fi
    if [[ ! -f "${source}" ]]; then
      echo "ERROR: ${shipped} missing from local/frameworks/crispasr. Run scripts/build_runtime.sh first." >&2
      if [[ "${shipped}" == libggml-metal.0.dylib ]]; then
        echo "       (--cpu runtime builds don't produce it — package with the default Metal build)" >&2
      fi
      exit 1
    fi
    cp -f "${source}" "${crispasr_dir}/${shipped}"
    # The VAD model is data; only the Mach-O dylibs carry a symbol table.
    if [[ "${shipped}" == *.dylib ]]; then
      strip -x "${crispasr_dir}/${shipped}"
    fi
  done < <(staged_crispasr_files)

  # Sign nested code with SIGN_IDENTITY. Everything under Contents/Frameworks
  # is a code location, so `codesign --deep`/App Store validation treats even
  # the data-only VAD model there as nested code and requires a signature —
  # sign the .gguf alongside the dylibs. `while read` over process
  # substitution (not a pipeline) keeps `set -e` failures visible instead of
  # swallowing them in a subshell.
  local f
  while IFS= read -r -d '' f; do
    codesign --force --sign "${SIGN_IDENTITY}" ${CS_HARDEN[@]+"${CS_HARDEN[@]}"} "${f}"
  done < <(find "${fwdir}/crispasr" -type f \( -name "*.dylib" -o -name "*.gguf" \) -print0)
}

# Strip local symbols from the main executable before the bundle is sealed.
# Xcode leaves the Release product unstripped by default here, which roughly
# triples the executable's size; the separate dSYM still symbolicates crashes.
strip_app_binary() {
  local app="$1"
  strip -x "${app}/Contents/MacOS/Mimidasu"
}

# Ship the third-party license notices next to the bundled data, plus the
# license governing this channel: DMG builds ship AGPL (LICENSE.md), App
# Store builds ship the Apple Standard EULA notice (LICENSE-MAS.md).
stage_notices() {
  local app="$1" license="$2"
  local resdir="${app}/Contents/Resources"
  mkdir -p "${resdir}"
  cp -f "${REPO_ROOT}/THIRD_PARTY_NOTICES.md" "${resdir}/THIRD_PARTY_NOTICES.txt"
  cp -f "${REPO_ROOT}/${license}" "${resdir}/${license%.md}.txt"
}
