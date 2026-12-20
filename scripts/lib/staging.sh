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
#   SEAL_ENTITLEMENTS  entitlements plist stage_verify_seal seals with
#                      (default: Config/Mimidasu.entitlements)
#   MAS_PROFILE    provisioning profile stage_verify_seal embeds (mas only)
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
    libggml.1.dylib \
    libggml-base.1.dylib \
    libggml-cpu.1.dylib \
    libggml-metal.1.dylib \
    libggml-blas.1.dylib \
    firered-vad.gguf
}

# The app-sized runtime is relinked from the dlsym manifest in
# CrispASRLibrary; a stale copy from an older build can exist at the expected
# path and still package. Check the session exports — the core session
# symbols and backend detection the app binds as required, plus the segment
# timings it binds optionally — rather than existence alone, so a runtime
# without any of them must not ship.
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
    _crispasr_session_result_segment_t0 \
    _crispasr_session_result_segment_t1 \
    _crispasr_detect_backend_from_gguf \
    _crispasr_session_result_free; do
    grep -qx "${symbol}" <<<"${exported}" || return 1
  done
}

# Newest macOS minos of a Mach-O ("27.0" …) across all of its slices; empty when
# no slice reports a readable macOS minimum; the literal "non-macos" when at
# least one slice is a Mach-O built for a non-macOS platform. Two load-command
# forms carry a macOS minos:
#   LC_BUILD_VERSION       → `platform MACOS` (or `MACCATALYST`, which dyld on
#                            macOS loads) followed by `minos <version>`
#   LC_VERSION_MIN_MACOSX  → `version <version>` (legacy toolchains)
# Any other platform — IOS/IOSSIMULATOR/TVOS/TVOSSIMULATOR/WATCHOS/
# WATCHOSSIMULATOR/BRIDGEOS/DRIVERKIT/VISIONOS/unknown, or a legacy
# LC_VERSION_MIN_IPHONEOS/TVOS/WATCHOS — is reported as "non-macos" instead of
# being skipped: dyld selects a slice by architecture alone, so a fat whose
# arm64 slice is platform IOS and whose x86_64 slice is macOS 11.0 is refused on
# an arm64 Mac even though the macOS slice looks fine. A slice header resets the
# command state so one slice never inherits another's `cmd`/`platform`.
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
    # One non-macOS slice outweighs every macOS minos read above: it is the
    # slice dyld would load on its architecture, and it refuses to load it.
    if [[ "${slice}" == "non-macos" ]]; then
      printf 'non-macos\n'
      return 0
    fi
    if [[ -z "${newest}" ]] || version_is_newer "${slice}" "${newest}"; then
      newest="${slice}"
    fi
  done < <(printf '%s\n' "${report}" | awk '
    function is_dotted(v) { return v ~ /^[0-9]+(\.[0-9]+)*$/ }
    /\(architecture / { cmd = ""; platform = ""; next }
    $1 == "cmd" { cmd = $2; platform = ""; next }
    $1 == "platform" {
      if (cmd == "LC_BUILD_VERSION") {
        platform = $2
        if (platform != "" && platform != "MACOS" && platform != "MACCATALYST") print "non-macos"
      }
      next
    }
    $1 == "minos" {
      if (cmd == "LC_BUILD_VERSION" && (platform == "MACOS" || platform == "MACCATALYST") && is_dotted($2)) print $2
      next
    }
    $1 == "version" {
      if (cmd == "LC_VERSION_MIN_MACOSX") {
        if (is_dotted($2)) print $2
      } else if (cmd ~ /^LC_VERSION_MIN_/) {
        print "non-macos"
      }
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

# Refuse any Mach-O built for a macOS newer than MACOS_FLOOR: the file passes
# every presence check, yet dyld rejects it on the floor and the app silently
# falls back to the mock transcriber. Absent paths are skipped, so a --cpu
# runtime without the Metal dylib uses the same call as a Metal runtime, and
# data files (no Mach-O magic) are legitimately skipped: they carry no load
# commands and no `minos` to verify.
# Fail closed: a present regular file that cannot be read is a violation — it
# cannot be ruled out as Mach-O — and so is a Mach-O whose macOS `minos` cannot
# be read (missing vtool, broken DEVELOPER_DIR/toolchain, nonzero vtool status,
# corrupt slice, or a binary with no recognised build-version load command).
# A Mach-O that carries a slice for a non-macOS platform is a violation of its
# own: on that slice's architecture dyld selects and refuses it, so the exact
# "loads and then silently becomes the mock" failure is still reachable even
# when another slice advertises an acceptable macOS minos. Only non-Mach-O data
# files are legitimately skipped: a gate that cannot verify the floor must not
# report that it did.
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
    if [[ "${minos}" == "non-macos" ]]; then
      echo "ERROR: ${f}" >&2
      echo "       carries a slice built for a non-macOS platform. dyld selects a slice by" >&2
      echo "       architecture, so on that architecture it would load and refuse this image —" >&2
      echo "       the app would fall back to the mock transcriber. Rebuild without the" >&2
      echo "       non-macOS slice (scripts/build_runtime.sh, scripts/build_tokenizer.sh), then repackage." >&2
      violations=1
      continue
    fi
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
    echo "ERROR: native runtime artifacts exceed the macOS ${MACOS_FLOOR} floor, carry a non-macOS slice, or could not be verified." >&2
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
# high: the gate rejects exactly what the app promises).
#
# Every deployment-target spelling is read, not just the first, because
# XcodeGen lets targets and settings override the project-level value:
#   MACOSX_DEPLOYMENT_TARGET: <value>   (double/single/unquoted, block or flow)
#   deploymentTarget:\n  macOS: <value>  (project options and per-target)
#   deploymentTarget.macOS: <value>     (dotted key, including longer paths)
# Every extracted value must exactly equal MACOS_FLOOR (string compare, so
# "15.50" is drift), and any value that cannot be read as a numeric version
# fails the guard: a YAML alias/anchor, a flow mapping with no inline value, or
# an unknown shape must never pass as "nothing to check". A file with no
# deployment-target key at all also fails.
#
# Comments are ignored (quote-aware, so a commented-out drift line is inert).
# This is a line-oriented reader, not a YAML parser: it understands the
# spellings above plus CRLF and a quoted key (double/single quotes, block or
# flow — a quoted scalar followed by optional spaces and ':' is read like its
# unquoted spelling), but not block scalars or a quoted key spanning lines, and
# a YAML alias/anchor value fails closed instead of being resolved.
require_floor_matches_project() {
  local project_yml="${REPO_ROOT}/project.yml"
  if [[ ! -f "${project_yml}" ]]; then
    echo "ERROR: ${project_yml} not found; cannot verify the macOS deployment target." >&2
    return 1
  fi
  if [[ ! -r "${project_yml}" ]]; then
    echo "ERROR: ${project_yml} is not readable; cannot verify the macOS deployment target." >&2
    return 1
  fi
  local kind lineno detail where matched=0 failed=0
  while IFS=$'\t' read -r kind lineno detail where; do
    case "${kind}" in
      VALUE)
        matched=$((matched + 1))
        if [[ "${detail}" != "${MACOS_FLOOR}" ]]; then
          echo "ERROR: macOS floor drift: scripts/lib/macos_floor.sh sets MACOS_FLOOR=${MACOS_FLOOR}," >&2
          echo "       but ${project_yml}:${lineno} sets ${where:-a macOS deployment target} to \"${detail}\"." >&2
          failed=1
        fi
        ;;
      PROBLEM)
        echo "ERROR: ${project_yml}:${lineno}: ${detail}" >&2
        failed=1
        ;;
      NO_MATCH) ;;
      *)
        echo "ERROR: ${project_yml}: unreadable floor-guard record \"${kind}\"; update this guard." >&2
        failed=1
        ;;
    esac
  done < <(tr -d '\r' < "${project_yml}" | awk '
    BEGIN {
      SQ = sprintf("%c", 39)
      DQ = "\""
      pending_indent = -1
      values = 0
    }
    function trim(s) {
      sub(/^[ \t]+/, "", s)
      sub(/[ \t]+$/, "", s)
      return s
    }
    # Drop a YAML comment: "#" starts one at line start or after whitespace,
    # except inside a quoted scalar (quoted values keep their # characters).
    function strip_comment(s,   i, n, c, q, out, prev) {
      n = length(s); q = ""; out = ""
      for (i = 1; i <= n; i++) {
        c = substr(s, i, 1)
        if (q != "") {
          out = out c
          if (c == q) q = ""
          continue
        }
        if (c == DQ || c == SQ) { q = c; out = out c; continue }
        if (c == "#") {
          prev = (i == 1) ? "" : substr(s, i - 1, 1)
          if (prev == "" || prev == " " || prev == "\t") break
        }
        out = out c
      }
      return out
    }
    function indent_of(s,   i) {
      for (i = 1; i <= length(s); i++) {
        if (substr(s, i, 1) != " " && substr(s, i, 1) != "\t") return i - 1
      }
      return length(s)
    }
    function is_boundary(c) {
      return c == "" || c == " " || c == "\t" || c == "{" || c == "," || c == "[" || c == "."
    }
    function is_dotted(v) {
      return v ~ /^[0-9]+(\.[0-9]+)*$/
    }
    function problem(lineno, msg) {
      printf "PROBLEM\t%d\t%s\n", lineno, msg
    }
    function emit_version(lineno, v, label) {
      printf "VALUE\t%d\t%s\t%s\n", lineno, v, label
      values++
    }
    # Parse a YAML scalar starting at rest (the text after the key colon).
    # Sets parsed_value / parsed_error; flow punctuation ends a plain scalar.
    function parse_scalar(rest,   s, q, c, n, i) {
      parsed_value = ""; parsed_error = ""
      s = rest
      sub(/^[ \t]+/, "", s)
      if (s == "") { parsed_error = "has no inline value"; return }
      c = substr(s, 1, 1)
      if (c == DQ || c == SQ) {
        i = index(substr(s, 2), c)
        if (i == 0) { parsed_error = "has an unterminated quoted value"; return }
        parsed_value = substr(s, 2, i - 1)
        return
      }
      n = length(s)
      for (i = 1; i <= n; i++) {
        c = substr(s, i, 1)
        if (c == "," || c == "}") { s = substr(s, 1, i - 1); break }
      }
      parsed_value = trim(s)
      if (parsed_value == "") parsed_error = "has no inline value"
    }
    function emit_parsed(lineno, label) {
      if (parsed_error != "") {
        problem(lineno, label " " parsed_error)
      } else if (!is_dotted(parsed_value)) {
        problem(lineno, label " value " parsed_value " is not a numeric version")
      } else {
        emit_version(lineno, parsed_value, label)
      }
    }
    # A quoted mapping key is legal YAML and XcodeGen reads it exactly like the
    # unquoted spelling, but the reader below matches bare key words: the
    # opening quote is not a boundary and the colon sits behind a closing
    # quote. Normalize a copy of the line by replacing the quote characters of
    # any quoted scalar that is immediately followed by optional spaces/tabs
    # and ':' with spaces. Every other character keeps its position and value
    # (quoted values are untouched), so key scanning can use this copy while
    # value parsing still slices the original at the same offsets.
    function normalize_quoted_keys(s,   i, n, c, out, j, k, found) {
      n = length(s); out = ""; i = 1
      while (i <= n) {
        c = substr(s, i, 1)
        if (c != DQ && c != SQ) { out = out c; i++; continue }
        found = 0
        for (j = i + 1; j <= n; j++) {
          if (substr(s, j, 1) == c) { found = 1; break }
        }
        if (!found) { out = out substr(s, i); break }
        # Only a scalar this quote opens at the start of a token can be a key;
        # find the first non-blank character after the closing quote.
        for (k = j + 1; k <= n && (substr(s, k, 1) == " " || substr(s, k, 1) == "\t"); k++) {}
        if (k <= n && substr(s, k, 1) == ":") {
          out = out " " substr(s, i + 1, j - i - 1) " "
        } else {
          out = out substr(s, i, j - i + 1)
        }
        i = j + 1
      }
      return out
    }
    # A flow-mapping deployment target ({ macOS: "15.5" }): read its macOS key.
    # code is the normalized line and orig the original; same length.
    function parse_flow_macos(code, orig,   s, from, p, prev, scan_at) {
      s = code
      # Blank the opening brace instead of deleting it: the value side slices
      # the original line at these same offsets, so nothing may shift.
      sub(/\{/, " ", s)
      from = 1
      while (from <= length(s)) {
        p = index(substr(s, from), "macOS")
        if (p == 0) break
        p = from + p - 1
        prev = (p == 1) ? "" : substr(s, p - 1, 1)
        scan_at = p + 5
        if (is_boundary(prev) && match(substr(s, scan_at), /^[ \t]*:/)) {
          parse_scalar(substr(orig, scan_at + RLENGTH))
          return
        }
        from = p + 5
      }
      parsed_value = ""; parsed_error = "has no inline macOS value"
    }
    # Every MACOSX_DEPLOYMENT_TARGET key on the line (block or flow mapping).
    function scan_settings(code, orig, lineno,   key, pos, p, start, prev, scan_at) {
      key = "MACOSX_DEPLOYMENT_TARGET"
      pos = 1
      while (pos <= length(code)) {
        p = index(substr(code, pos), key)
        if (p == 0) break
        start = pos + p - 1
        prev = (start == 1) ? "" : substr(code, start - 1, 1)
        if (is_boundary(prev)) {
          scan_at = start + 24
          if (match(substr(code, scan_at), /^[ \t]*:/)) {
            parse_scalar(substr(orig, scan_at + RLENGTH))
            emit_parsed(lineno, key)
          }
        }
        pos = start + 24
      }
    }
    # deploymentTarget[.macOS] keys: nested blocks, dotted keys, flow mappings.
    function scan_deployment_target(code, orig, lineno, ind,   key, pos, p, start, prev, scan_at, rest, before) {
      key = "deploymentTarget"
      pos = 1
      while (pos <= length(code)) {
        p = index(substr(code, pos), key)
        if (p == 0) break
        start = pos + p - 1
        prev = (start == 1) ? "" : substr(code, start - 1, 1)
        if (is_boundary(prev)) {
          scan_at = start + 16
          if (substr(code, scan_at, 6) == ".macOS") {
            scan_at = scan_at + 6
            if (match(substr(code, scan_at), /^[ \t]*:/)) {
              parse_scalar(substr(orig, scan_at + RLENGTH))
              emit_parsed(lineno, "deploymentTarget.macOS")
            }
          } else if (match(substr(code, scan_at), /^[ \t]*:/)) {
            rest = trim(substr(orig, scan_at + RLENGTH))
            if (rest == "") {
              before = substr(code, 1, start - 1)
              # A nested block key is line-leading or a dotted path
              # ("options.deploymentTarget:") whose children sit below it.
              if (trim(before) == "" || before ~ /^[A-Za-z0-9_.-]+\.$/) {
                pending_indent = ind
              } else {
                problem(lineno, "deploymentTarget has no inline value")
              }
            } else if (substr(rest, 1, 1) == "{") {
              parse_flow_macos(normalize_quoted_keys(rest), rest)
              emit_parsed(lineno, "deploymentTarget")
            } else {
              problem(lineno, "deploymentTarget is not a mapping with a macOS value")
            }
          }
        }
        pos = start + 16
      }
    }
    {
      raw = strip_comment($0)
      body = trim(raw)
      if (body == "") next
      ind = indent_of(raw)
      if (substr(body, 1, 2) == "- ") {
        body = trim(substr(body, 3))
        ind = ind + 2
      }
      norm = normalize_quoted_keys(body)
      if (pending_indent >= 0 && ind <= pending_indent) pending_indent = -1
      if (pending_indent >= 0 && match(norm, /^[ \t]*macOS[ \t]*:/)) {
        parse_scalar(substr(body, RLENGTH + 1))
        emit_parsed(NR, "deploymentTarget macOS")
        pending_indent = -1
        next
      }
      scan_deployment_target(norm, body, NR, ind)
      scan_settings(norm, body, NR)
    }
    END {
      if (values == 0) print "NO_MATCH"
    }
  ')
  if (( matched == 0 )); then
    echo "ERROR: could not read a macOS deployment target (MACOSX_DEPLOYMENT_TARGET or deploymentTarget.macOS) from ${project_yml}; update this guard." >&2
    return 1
  fi
  if (( failed )); then
    echo "ERROR: the macOS floor must be the same in scripts/lib/macos_floor.sh and project.yml." >&2
    echo "       Update every deployment target (project options, per-target deploymentTarget, and" >&2
    echo "       MACOSX_DEPLOYMENT_TARGET) to ${MACOS_FLOOR}." >&2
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
  # A runtime built with GGML_NATIVE=ON is tuned for the packaging machine's
  # CPU (`-mcpu=native`, and friends) and can SIGILL on an older Apple Silicon;
  # the minos gates cannot see it, because CPU flags do not change a Mach-O's
  # minos. build_runtime.sh records the setting in this marker on every
  # successful build; a tree without the marker falls back to the build tree.
  local native_marker="${crispasr_dir}/.ggml_native"
  local native_setting=""
  if [[ -f "${native_marker}" ]]; then
    if ! native_setting="$(tr -d '[:space:]' < "${native_marker}" 2>/dev/null)"; then
      echo "ERROR: cannot read ${native_marker}; cannot verify the ASR runtime was built without CPU tuning." >&2
      ok=0
    elif [[ "${native_setting}" == "ON" ]]; then
      echo "ERROR: the ASR runtime was built with GGML_NATIVE=ON (${native_marker})." >&2
      echo "       That tunes the CPU backend with -mcpu=native and can SIGILL on an older" >&2
      echo "       Apple Silicon. Rebuild before packaging: GGML_NATIVE=OFF scripts/build_runtime.sh" >&2
      ok=0
    elif [[ "${native_setting}" != "OFF" ]]; then
      echo "ERROR: ${native_marker} does not read as ON or OFF; cannot verify the runtime is" >&2
      echo "       free of CPU tuning. Re-run scripts/build_runtime.sh so the marker is rewritten." >&2
      ok=0
    fi
  else
    local build_ninja="${REPO_ROOT}/vendor/CrispASR/build/build.ninja"
    if [[ -f "${build_ninja}" ]]; then
      if [[ ! -r "${build_ninja}" ]]; then
        echo "ERROR: ${build_ninja} is not readable; cannot verify the runtime was built without CPU tuning." >&2
        ok=0
      elif grep -q -E -- '-mcpu=|-march=|-mtune=' "${build_ninja}"; then
        echo "ERROR: ${build_ninja} was configured with CPU tuning flags (-mcpu/-march/-mtune)." >&2
        echo "       Such a runtime can SIGILL on an older Apple Silicon. Rebuild before packaging:" >&2
        echo "       GGML_NATIVE=OFF scripts/build_runtime.sh" >&2
        ok=0
      fi
    else
      echo "NOTE: cannot verify the ASR runtime is free of CPU-tuned code (no GGML_NATIVE marker and no vendor build tree); a GGML_NATIVE=ON build would be refused here." >&2
    fi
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
        if [[ "${shipped}" == libggml-metal.1.dylib ]]; then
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
# the advertised floor. Symlinks are enumerated separately (`find -type f`
# never follows one): a bundled symlink must resolve to an existing path inside
# the bundle, so a dangling link (incomplete bundle) or one that escapes it (a
# dylib the gate never saw, outside the app's control) is a violation; a link
# resolving inside is covered by the regular-file scan, and resolving to a
# directory is fine (standard `Foo.framework/Versions/Current` layout). Call
# after stage_runtime; exits the packaging script on violation.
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
  # Same temp-file-backed enumeration for symlinks, which `find -type f` never
  # follows: a symlinked Mach-O would otherwise ship unchecked, and one pointing
  # outside the bundle would pull in a dylib this gate never inspected.
  local app_real
  app_real="$(cd "${app}" && pwd -P)" || {
    echo "ERROR: cannot resolve ${app} to verify the symlinks it ships." >&2
    exit 1
  }
  if ! listing="$(mktemp "${TMPDIR:-/tmp}/mimidasu-bundle-links.XXXXXX")"; then
    echo "ERROR: cannot create a temporary file to enumerate symlinks in ${app}." >&2
    exit 1
  fi
  if ! find "${app}" -type l -print0 > "${listing}"; then
    rm -f "${listing}"
    echo "ERROR: cannot enumerate symlinks in ${app}; a bundled symlink could dangle or escape the app." >&2
    exit 1
  fi
  local link resolved symlink_violations=0
  while IFS= read -r -d '' link; do
    # realpath resolves the whole chain; python3 is the fallback for a macOS
    # without the utility. -e is the authoritative existence test: for a
    # dangling link some realpath builds print nothing and others print the
    # unresolved path.
    if command -v realpath >/dev/null 2>&1; then
      resolved="$(realpath "${link}" 2>/dev/null)" || resolved=""
    else
      resolved="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "${link}" 2>/dev/null)" || resolved=""
    fi
    if [[ -z "${resolved}" || ! -e "${resolved}" ]]; then
      echo "ERROR: ${link}" >&2
      echo "       is a dangling symlink in the shipped bundle: its target does not exist," >&2
      echo "       so the packaged app is incomplete. Restage the bundle or drop the link." >&2
      symlink_violations=1
      continue
    fi
    case "${resolved}" in
      "${app_real}" | "${app_real}"/*) ;;
      *)
        echo "ERROR: ${link}" >&2
        echo "       -> ${resolved}" >&2
        echo "       symlink escapes the app bundle; the shipped app must be self-contained." >&2
        symlink_violations=1
        ;;
    esac
  done < "${listing}"
  rm -f "${listing}"
  if (( symlink_violations )); then
    echo "ERROR: packaged app ${app} contains dangling or escaping symlinks." >&2
    exit 1
  fi
  # find normally lists the main executable too; checking it again keeps the
  # rule independent of where the executable sits in the enumeration.
  bundled_files+=("${executable}")
  if ! require_minos_floor ${bundled_files[@]+"${bundled_files[@]}"}; then
    echo "ERROR: packaged app ${app} does not satisfy the macOS ${MACOS_FLOOR} Mach-O floor." >&2
    exit 1
  fi
}

# Verify the app inside a finished DMG against the floor: the DMG is what a user
# installs, so a stale or re-signed artifact must not slip past the gate that
# ran on the staging tree. Mounts read-only and nobrowse at a fresh temp
# mountpoint, finds exactly one Mimidasu*.app at the volume root, and runs
# require_bundled_minos_floor on it. Fail closed on every step — unmountable
# DMG, no app (or several), a failing bundled gate — and return nonzero on a
# failed detach too. The volume is always detached before returning (a normal
# detach, then a forced one if a read-only mount stays busy) and only /tmp is
# written; nothing is left mounted.
require_dmg_minos_floor() {
  local dmg="$1"
  if [[ ! -f "${dmg}" ]]; then
    echo "ERROR: DMG not found: ${dmg}; cannot verify its bundled app against the macOS ${MACOS_FLOOR} floor." >&2
    return 1
  fi
  local mountpoint listing
  if ! mountpoint="$(mktemp -d "${TMPDIR:-/tmp}/mimidasu-dmg-mount.XXXXXX")"; then
    echo "ERROR: cannot create a mountpoint to verify ${dmg}." >&2
    return 1
  fi
  if ! listing="$(mktemp "${TMPDIR:-/tmp}/mimidasu-dmg-root.XXXXXX")"; then
    echo "ERROR: cannot create a temporary file to inspect ${dmg}." >&2
    rmdir "${mountpoint}" 2>/dev/null || true
    return 1
  fi
  local attach_output
  if ! attach_output="$(hdiutil attach -readonly -nobrowse -mountpoint "${mountpoint}" "${dmg}" 2>&1)"; then
    echo "ERROR: cannot mount ${dmg} read-only to verify its bundled app:" >&2
    printf '%s\n' "${attach_output}" | sed 's/^/       /' >&2
    rm -f "${listing}"
    rmdir "${mountpoint}" 2>/dev/null || true
    return 1
  fi
  local status=0 entry app="" app_count=0
  if ! find "${mountpoint}" -mindepth 1 -maxdepth 1 -type d -name 'Mimidasu*.app' -print0 > "${listing}"; then
    echo "ERROR: cannot enumerate the root of ${dmg}; cannot verify its bundled app." >&2
    status=1
  fi
  if (( status == 0 )); then
    while IFS= read -r -d '' entry; do
      app="${entry}"
      app_count=$((app_count + 1))
    done < "${listing}"
    if (( app_count == 0 )); then
      echo "ERROR: ${dmg} has no Mimidasu*.app at its root; cannot verify the packaged app's minos." >&2
      status=1
    elif (( app_count > 1 )); then
      echo "ERROR: ${dmg} has ${app_count} Mimidasu*.app bundles at its root; cannot tell which one ships." >&2
      status=1
    fi
  fi
  rm -f "${listing}"
  if (( status == 0 )); then
    # require_bundled_minos_floor exits on failure; the subshell keeps that
    # exit from skipping the detach below.
    if ! ( require_bundled_minos_floor "${app}" ); then
      echo "ERROR: ${dmg} contains an app that does not satisfy the macOS ${MACOS_FLOOR} floor." >&2
      status=1
    fi
    # The shipped runtime, under its bundled name, must also carry the
    # required session exports: a reused DMG never passed this run's
    # packaging gate, and a missing dylib must fail here rather than be
    # skipped the way a missing minos candidate is. Runs before the detach
    # below like the floor gate, so the volume is always detached.
    local shipped_runtime="${app}/Contents/Frameworks/crispasr/libcrispasr.dylib"
    if [[ ! -f "${shipped_runtime}" ]]; then
      echo "ERROR: ${dmg} contains no ASR runtime at Contents/Frameworks/crispasr/libcrispasr.dylib; cannot verify its required symbols." >&2
      status=1
    elif ! app_runtime_has_symbols "${shipped_runtime}"; then
      echo "ERROR: ${dmg} contains an ASR runtime missing required session symbols (stale or incomplete). Rebuild with scripts/build_runtime.sh and repackage." >&2
      status=1
    fi
  fi
  local detach_status=0
  if ! hdiutil detach "${mountpoint}" >/dev/null 2>&1; then
    # A read-only volume we mounted ourselves is safe to force; one that stays
    # mounted would break the next notarize/package run.
    if ! hdiutil detach -force "${mountpoint}" >/dev/null 2>&1; then
      echo "ERROR: cannot detach ${mountpoint} (mounted from ${dmg}); the volume may still be mounted." >&2
      detach_status=1
    fi
  fi
  rmdir "${mountpoint}" 2>/dev/null || true
  if (( status != 0 || detach_status != 0 )); then
    return 1
  fi
  return 0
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
  # set loads the `.1` ggml names — the dev prefix additionally carries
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
      if [[ "${shipped}" == libggml-metal.1.dylib ]]; then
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

stage_readme() {
  local app="$1"
  local launch_notes
  if [[ "${SIGN_IDENTITY}" == "Developer ID Application:"* ]]; then
    launch_notes='This app is signed with a Developer ID certificate.
If macOS blocks the first launch:
  1. Double-click Mimidasu.app once.
  2. Open System Settings → Privacy & Security → scroll to "Open Anyway".
  3. Or run:  xattr -cr /Applications/Mimidasu.app'
  elif [[ "${SIGN_IDENTITY}" == "-" ]]; then
    launch_notes='This app is signed with an ad-hoc local signature (not notarized by Apple).
First launch may be blocked by macOS:
  1. Double-click Mimidasu.app once.
  2. Open System Settings → Privacy & Security → scroll to "Open Anyway".
  3. Or run:  xattr -cr /Applications/Mimidasu.app'
  elif [[ "${SIGN_IDENTITY}" == "Mimidasu Dev" ]]; then
    launch_notes='This app is signed with a self-signed local certificate ("Mimidasu Dev").
First launch may be blocked by macOS:
  1. Double-click Mimidasu.app once.
  2. Open System Settings → Privacy & Security → scroll to "Open Anyway".
  3. Or run:  xattr -cr /Applications/Mimidasu.app'
  else
    launch_notes='This app is signed with a locally configured certificate (not notarized by Apple).
First launch may be blocked by macOS:
  1. Double-click Mimidasu.app once.
  2. Open System Settings → Privacy & Security → scroll to "Open Anyway".
  3. Or run:  xattr -cr /Applications/Mimidasu.app'
  fi
  local tmp; tmp="$(mktemp)"
  # The subshell owns the temp file: its EXIT trap removes it on success
  # and failure (a failing step exits it and aborts the bare caller under
  # set -e); a function-level trap would clobber a caller's EXIT trap.
  (
    trap 'rm -f "${tmp}"' EXIT
    cat > "${tmp}" <<EOF
Mimidasu — real-time system audio transcriber/translator

${launch_notes}

Compatibility: Apple Silicon, macOS ${MACOS_FLOOR}+.
First run: grant System Audio Recording access (system audio
capture via a Core Audio process tap); one-time
translation language-pack download prompt.

$(cat "${REPO_ROOT}/THIRD_PARTY_NOTICES.md" 2>/dev/null || true)
EOF
    # Append the AGPL text after the heredoc so shell expansion can't touch
    # the license text.
    printf '\n' >> "${tmp}"
    cat "${REPO_ROOT}/LICENSE.md" >> "${tmp}"
    mkdir -p "${app}/Contents/Resources"
    cp "${tmp}" "${app}/Contents/Resources/README.txt"
    # cp's mode follows umask (new file) or the existing destination's
    # mode, so set the shipped README's mode explicitly (world-readable
    # like every other staged resource).
    chmod 644 "${app}/Contents/Resources/README.txt"
  )
}

# Stage a built app bundle, verify the staged bundle, and seal it — the one
# seeded entry both packaging scripts call, so the verify-before-seal order
# cannot drift between channels.
#
# Usage: stage_verify_seal "$APP" dmg|mas
#
# Reads the caller globals documented at the top of this file (REPO_ROOT,
# SIGN_IDENTITY, CS_HARDEN — an array that may be unset or empty), plus
# MAS_PROFILE (for the mas channel only; the .provisionprofile to embed) and
# SEAL_ENTITLEMENTS (both channels; the entitlements plist to seal with;
# defaults to Config/Mimidasu.entitlements when unset).
#
# Order is load-bearing. The runtime, notices/readme, the embedded profile
# (mas), and the symbol strip all modify the bundle, and the floor gate runs
# only after every one of them: the staged copies are what ships, so the
# bundle verified must be the bundle sealed, never an intermediate state.
# The embedded profile authorizes the sandbox entitlements at launch, so it
# must be in place before the outer bundle is sealed. Staged data files and
# the browser-downloaded profile can carry com.apple.quarantine, which the
# notary submission and App Store upload validation reject anywhere inside
# the package — strip it before the seal and gate on it again after signing.
# Signing is last for the same reason: Nested dylibs are already signed by
# stage_runtime and this seals the outer bundle over them, and the
# entitlements must be re-applied here — a seal without --entitlements would
# silently drop the sandbox set the Release build embedded, shipping an
# unsandboxed app.
#
# Returns 2 on a usage error and 0 only after the final quarantine gate
# passes. The step calls below are deliberately BARE — never wrapped in
# `|| return 1`: bash ignores errexit for the whole subtree of a command
# invoked in a `||` context, and the step helpers rely on the caller's
# `set -e` to abort on an inner failure (a failed copy or nested signing
# inside stage_runtime must stop the seal, not be masked by whatever runs
# next). Callers invoke this entry bare under `set -e` like every other
# step, so the first failure — explicit exit or errexit — ends the script
# before any artifact is produced.
stage_verify_seal() {
  if [[ $# -ne 2 ]]; then
    echo "usage: stage_verify_seal <app> dmg|mas" >&2
    return 2
  fi
  local app="$1" channel="$2"
  case "${channel}" in
    dmg|mas) ;;
    *)
      echo "usage: stage_verify_seal <app> dmg|mas" >&2
      return 2
      ;;
  esac

  stage_runtime "${app}"
  if [[ "${channel}" == "dmg" ]]; then
    stage_notices "${app}" LICENSE.md
    stage_readme "${app}"
  else
    stage_notices "${app}" LICENSE-MAS.md
    # The embedded profile authorizes the sandbox entitlements at launch;
    # it must be in place before the outer bundle is sealed.
    if [[ -z "${MAS_PROFILE:-}" ]]; then
      echo "ERROR: MAS_PROFILE is unset; cannot embed a provisioning profile for the mas channel." >&2
      return 1
    fi
    if [[ ! -f "${MAS_PROFILE}" ]]; then
      echo "ERROR: provisioning profile not found at ${MAS_PROFILE}; cannot embed it." >&2
      return 1
    fi
    cp -f "${MAS_PROFILE}" "${app}/Contents/embedded.provisionprofile"
  fi
  strip_app_binary "${app}"
  # The floor gate: after ALL staging above, so what is verified is exactly
  # what the seal below covers.
  require_bundled_minos_floor "${app}"
  strip_quarantine "${app}"
  codesign --force --sign "${SIGN_IDENTITY}" ${CS_HARDEN[@]+"${CS_HARDEN[@]}"} \
    --entitlements "${SEAL_ENTITLEMENTS:-${REPO_ROOT}/Config/Mimidasu.entitlements}" "${app}"
  if [[ "${channel}" == "mas" ]]; then
    codesign --verify --deep --strict "${app}"
  fi
  require_no_quarantine "${app}"
  return 0
}
