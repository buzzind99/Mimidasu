#!/bin/zsh
#   scripts/test.sh          run tests with coverage, print compact summary
#   scripts/test.sh --fast   skip coverage (no instrumentation, no cov parse)
#   scripts/test.sh --tier 0|1|2|3   tier selection (see scripts/test-tiers.tsv):
#     0 smoke picks · 1 affected (codegraph -d 2 ∩ manifest + risk overlay, cap 8)
#     · 2 full-minus-live (optional fast pre-check; coverage gates run, floors informational)
#     · 3 full incl. live suites — the gate (floors enforce). No flag = tier 3.
#     Tiers 0/1 skip coverage+gates when tier selection actually applies
#     (an explicit -only-testing run keeps its gates). No --tier value is
#     combined with explicit -only-testing: args (explicit selection wins).
#   scripts/test.sh --audit-tiers   validate scripts/test-tiers.tsv only, exit
#   scripts/test.sh <extra xcodebuild args...>
#   Parallel testing (`-parallel-testing-enabled YES
#   -maximum-parallel-testing-workers N`, MIMIDASU_PARALLEL_WORKERS workers,
#   default 4) is on by default for tier0/tier1 selections and explicit
#   -only-testing selections of at most 16 suites, and off for full
#   tier2/tier3 runs. Measured 2026-12-20: on this stack (Xcode 27, macOS
#   TEST_HOST destination) parallel testing does not spawn clone host
#   processes; it enables Swift Testing parallelism inside the one host
#   process. Small selections measure about 2x faster (8 heavy suites:
#   36.5s serial vs 17.4s parallel). Full tier2 selections are
#   nondeterministic under it (host-process death, hangs, and poll-budget
#   timeouts across repeated runs; serial tier2 passes in about 113s),
#   so full runs stay serial. Force on anywhere with
#   MIMIDASU_PARALLEL_TESTING=1, off with MIMIDASU_PARALLEL_TESTING=0.
#   Parallel attempts are bounded by MIMIDASU_PARALLEL_TIMEOUT seconds
#   (default 300; must be a positive number when a parallel attempt runs
#   — invalid values fail fast instead of running unbounded; expiry
#   kills the process group, exit 124). Auto-
#   enabled attempts that then fail rerun once serially and the serial
#   verdict stands; forced parallel never falls back. Serial runs are
#   unbounded.
#   Never combine with live (Tier3) suites — parallel testing races
#   artifact seeding (guard below).
#
# xcodegen generate → xcodebuild test (output captured to build/xcodebuild.log)
# → xcresulttool test summary (+ per-line xccov export when coverage is on) →
# compact summary: test pass/fail (failing test names + messages), overall %,
# folder-floor gates, the changed-line gate (added executable lines vs HEAD:
# ≥85% overall, 100% on risk files unless waived in
# scripts/coverage-waivers.txt), a skip-baseline check (fails above 8 skips),
# uncovered lines in failed folders only (capped), wall time (tests + res
# parse + cov parse + cov write = total).
# Full detail: build/xcodebuild.log, build/test-results.json,
# build/lcov.info, build/cov-html/index.html.
# Exits non-zero if tests fail, the result bundle is missing, or a coverage
# gate (folder floor, changed-line, waiver, or skip-baseline) fails.
set -euo pipefail

cd "$(dirname "$0")/.."

FAST=0
TIER=3
TIER_SET=0
AUDIT_ONLY=0
args=()
raw_args=("$@")
arg_i=1
while (( arg_i <= ${#raw_args[@]} )); do
  arg="${raw_args[arg_i]}"
  case "$arg" in
    --fast) FAST=1 ;;
    --audit-tiers) AUDIT_ONLY=1 ;;
    --tier)
      if [[ "$TIER_SET" -eq 1 ]]; then
        echo "error: --tier given twice" >&2
        exit 2
      fi
      arg_i=$((arg_i + 1))
      if (( arg_i > ${#raw_args[@]} )) || [[ "${raw_args[arg_i]}" != [0-3] ]]; then
        echo "error: --tier needs a value 0-3" >&2
        exit 2
      fi
      TIER="${raw_args[arg_i]}"
      TIER_SET=1 ;;
    --tier=*)
      if [[ "$TIER_SET" -eq 1 ]]; then
        echo "error: --tier given twice" >&2
        exit 2
      fi
      TIER="${arg#--tier=}"
      if [[ "$TIER" != [0-3] ]]; then
        echo "error: --tier needs a value 0-3" >&2
        exit 2
      fi
      TIER_SET=1 ;;
    *) args+=("$arg") ;;
  esac
  arg_i=$((arg_i + 1))
done

mkdir -p build  # the audit writes build/.tier-audit.json before anything else creates build/
echo "==> tier audit"
TEST_TIERS_OUT="build/.tier-audit.json" python3 scripts/lib/tier_audit.py
if [[ "$AUDIT_ONLY" -eq 1 ]]; then
  exit 0
fi

# Tier selection: build -only-testing: / -skip-testing: args from the manifest.
# An explicit -only-testing: in the passthrough args always wins (targeted runs).
EXPLICIT_ONLY=0
for a in ${args[@]+"${args[@]}"}; do
  case "$a" in -only-testing:*|-only-testing=*|-only-testing) EXPLICIT_ONLY=1 ;; esac
done
TIER_ARGS_FILE="build/.tier-args.txt"
: > "$TIER_ARGS_FILE"
if [[ "$EXPLICIT_ONLY" -eq 1 ]]; then
  echo "==> tier $TIER: explicit -only-testing given; tier selection skipped"
elif [[ "$TIER" -eq 3 && "$TIER_SET" -eq 0 ]]; then
  echo "==> tier 3 (default): full run incl. live suites; --tier 2 excludes them"
elif [[ "$TIER" -eq 3 ]]; then
  echo "==> tier 3: full run incl. live suites"
else
  TIER="$TIER" python3 scripts/lib/tier_select.py
  while IFS= read -r tier_arg; do
    [[ -n "$tier_arg" ]] && args+=("$tier_arg")
  done < "$TIER_ARGS_FILE"
fi

# Tiers 0/1 are selection runs: coverage collection and every gate are Tier2+
# concerns (folder floors and skip-baseline are meaningless on a subset).
# (Only when tier selection actually applied; an explicit -only-testing wins
# and the tier label is inert, so a targeted non-fast run keeps its gates.)
if [[ "$TIER" -lt 2 && "$FAST" -eq 0 && "$EXPLICIT_ONLY" -eq 0 ]]; then
  FAST=1
  echo "==> coverage/gates: skipped (tier $TIER selection run)"
fi
# Parallel-testing mode resolution (see header): forced by env, else auto
# for small selections only. Auto counts explicit -only-testing suites;
# tier0/tier1 selections are bounded by construction (tier0 is 47
# single-test flags; tier1 caps at 8 suites).
PARALLEL_MODE="${MIMIDASU_PARALLEL_TESTING:-auto}"
parallel_on=0
parallel_forced=0
if [[ "$PARALLEL_MODE" == "1" ]]; then
  parallel_on=1
  parallel_forced=1
elif [[ "$PARALLEL_MODE" == "auto" ]]; then
  if [[ "$EXPLICIT_ONLY" -eq 1 ]]; then
    only_count=0
    prev_was_only=0
    for a in ${args[@]+"${args[@]}"}; do
      if [[ "$prev_was_only" -eq 1 ]]; then
        only_count=$((only_count + 1))
        prev_was_only=0
      else
        case "$a" in
          -only-testing:*|-only-testing=*) only_count=$((only_count + 1)) ;;
          -only-testing) prev_was_only=1 ;;
        esac
      fi
    done
    if [[ "$only_count" -le 16 ]]; then
      parallel_on=1
    fi
  elif [[ "$TIER" -lt 2 ]]; then
    parallel_on=1
  fi
fi
# Parallel testing races artifact seeding; never run a live (tier3) suite
# in parallel. Decide from the resolved selection, not the
# tier label: an explicit -only-testing can pull a live suite into any tier,
# tier1's changed-test group can include one, and a default tier3 full run
# always includes them.
if [[ "$parallel_on" -eq 1 ]]; then
  tier3_suites=()
  while IFS=$'\t' read -r kind sid stier sarea; do
    [[ "$kind" == "suite" && "$stier" == "3" ]] && tier3_suites+=("$sid")
  done < scripts/test-tiers.tsv
  live_selected=0
  if [[ "$EXPLICIT_ONLY" -eq 0 && "$TIER" -eq 3 ]]; then
    live_selected=1
  fi
  prev_was_only=0
  for a in ${args[@]+"${args[@]}"}; do
    suite_id=""
    if [[ "$prev_was_only" -eq 1 ]]; then
      suite_id="$a"; prev_was_only=0
    else
      case "$a" in
        -only-testing:*) suite_id="${a#-only-testing:}" ;;
        -only-testing=*) suite_id="${a#-only-testing=}" ;;
        -only-testing) prev_was_only=1; continue ;;
      esac
    fi
    [[ -n "$suite_id" ]] || continue
    # Whole-target selection (-only-testing:MimidasuTests[/]) names no suite:
    # it runs everything incl. live suites under clones — treat as live.
    case "$suite_id" in MimidasuTests|MimidasuTests/) live_selected=1 ;; esac
    suite_name="${suite_id#*/}"
    suite_name="${suite_name%%/*}"
    for t3 in ${tier3_suites[@]+"${tier3_suites[@]}"}; do
      [[ "$suite_name" == "$t3" ]] && live_selected=1
    done
  done
  if [[ "$live_selected" -eq 1 ]]; then
    if [[ "$parallel_forced" -eq 1 ]]; then
      echo "error: parallel testing would run live (tier3) suite(s) under cloned destinations (hangs on this stack; races artifact seeding). Unset MIMIDASU_PARALLEL_TESTING, use --tier 2, or target a non-live suite." >&2
      exit 2
    fi
    parallel_on=0
    echo "==> parallel testing: off (selection includes a live tier3 suite)"
  fi
fi

echo "==> dictionary artifacts"
scripts/lib/ensure_test_dictionaries.sh

t_start=$(python3 -c 'import time; print(time.time())')

RESULT_BUNDLE="build/cov.xcresult"
BUILD_LOG="build/xcodebuild.log"

rm -rf "$RESULT_BUNDLE" build/test-results.json "$BUILD_LOG" build/cov.json \
  build/lcov.info build/xcodebuild-parallel.log

# Stamp-skip: regenerate only when project.yml, the signing xcconfig, or
# the source file tree changed (add/remove/rename under the target dirs
# needs regeneration too; content edits are xcodebuild's rebuild job), or
# the stamp/project is missing. The stamp lives in build/ and survives the
# rm above. A missing signing.xcconfig yields no fingerprint, so generation
# always runs and surfaces the error as before.
XCODEGEN_STAMP="build/.xcodegen.stamp"
gen_fingerprint=""
if [[ -f project.yml && -f local/signing.xcconfig ]]; then
  gen_fingerprint=$({ cat project.yml local/signing.xcconfig; find Mimidasu MimidasuTests \( -type f -o -type l \) -print0 | sort -z; } | shasum -a 256 | awk '{print $1}')
fi
if [[ -n "$gen_fingerprint" && -d Mimidasu.xcodeproj && -f "$XCODEGEN_STAMP" \
      && "$(cat "$XCODEGEN_STAMP")" == "$gen_fingerprint" ]]; then
  echo "==> xcodegen generate (skipped, stamp current)"
else
  echo "==> xcodegen generate"
  xcodegen generate
  if [[ -n "$gen_fingerprint" ]]; then
    mkdir -p build
    print -r -- "$gen_fingerprint" > "$XCODEGEN_STAMP"
  fi
fi

coverage_args=()
if [[ "$FAST" -eq 0 ]]; then
  coverage_args=(-enableCodeCoverage YES)
else
  echo "==> coverage: skipped (--fast)"
fi

parallel_args=()
if [[ "$parallel_on" -eq 1 ]]; then
  parallel_args=(-parallel-testing-enabled YES -maximum-parallel-testing-workers "${MIMIDASU_PARALLEL_WORKERS:-4}")
  echo "==> parallel testing: on (workers ${MIMIDASU_PARALLEL_WORKERS:-4})"
elif [[ "$PARALLEL_MODE" == "auto" && "$EXPLICIT_ONLY" -eq 0 && "$TIER" -ge 2 ]]; then
  echo "==> parallel testing: off (full tier$TIER run; set MIMIDASU_PARALLEL_TESTING=1 to force)"
fi

# One xcodebuild attempt into RESULT_BUNDLE/BUILD_LOG using the current
# parallel_args (empty = serial); $1 is a wall-clock bound in seconds
# (0 = unbounded). Sets build_status (124 when the bound expires).
run_xcodebuild() {
  rm -rf "$RESULT_BUNDLE" "$BUILD_LOG" build/test-results.json build/cov.json \
    build/lcov.info
  echo "==> xcodebuild test (output → $BUILD_LOG)"
  set +e
  # `${arr[@]+"${arr[@]}"}` expands to nothing (not an error) when the array is
  # empty — plain `"${arr[@]}"` trips zsh's `set -u` on empty arrays.
  if [[ "$1" -gt 0 ]]; then
    python3 scripts/lib/run_bounded.py "$1" "$BUILD_LOG" xcodebuild test \
      -project Mimidasu.xcodeproj \
      -scheme Mimidasu \
      -destination 'platform=macOS,arch=arm64' \
      ${coverage_args[@]+"${coverage_args[@]}"} \
      ${parallel_args[@]+"${parallel_args[@]}"} \
      -resultBundlePath "$RESULT_BUNDLE" \
      -quiet \
      ${args[@]+"${args[@]}"}
  else
    xcodebuild test \
      -project Mimidasu.xcodeproj \
      -scheme Mimidasu \
      -destination 'platform=macOS,arch=arm64' \
      ${coverage_args[@]+"${coverage_args[@]}"} \
      ${parallel_args[@]+"${parallel_args[@]}"} \
      -resultBundlePath "$RESULT_BUNDLE" \
      -quiet \
      ${args[@]+"${args[@]}"} > "$BUILD_LOG" 2>&1
  fi
  build_status=$?
  set -e
}

if [[ "$parallel_on" -eq 1 ]]; then
  # Validate before the attempt: garbage, zero, negative, or non-finite
  # values must fail fast here — the `[[ -gt 0 ]]` gate in run_xcodebuild
  # would otherwise read them as unbounded and silently hang forever.
  PARALLEL_TIMEOUT_RAW="${MIMIDASU_PARALLEL_TIMEOUT:-300}"
  if ! PARALLEL_TIMEOUT=$(python3 -c 'import math, sys
try:
    value = float(sys.argv[1])
except ValueError:
    sys.exit(1)
print(value) if math.isfinite(value) and value > 0 else sys.exit(1)' "$PARALLEL_TIMEOUT_RAW"); then
    echo "error: MIMIDASU_PARALLEL_TIMEOUT must be a positive number of seconds (got '$PARALLEL_TIMEOUT_RAW'); refusing an unbounded parallel attempt" >&2
    exit 2
  fi
  run_xcodebuild "$PARALLEL_TIMEOUT"
  if [[ "$build_status" -eq 124 ]]; then
    echo "==> parallel testing timed out after ${PARALLEL_TIMEOUT}s"
  fi
else
  run_xcodebuild 0
fi
# Auto-enabled parallel is an optimization, not the verdict: if the
# parallel attempt fails, rerun serially once and let that run decide
# (its log/bundle replace the parallel ones; the parallel log is kept
# alongside for triage). Forced parallel (env=1) never falls back.
if [[ "$parallel_on" -eq 1 && "$parallel_forced" -eq 0 && "$build_status" -ne 0 ]]; then
  echo "==> parallel testing failed (xcodebuild exit $build_status); falling back to serial"
  cp "$BUILD_LOG" build/xcodebuild-parallel.log 2>/dev/null || true
  parallel_args=()
  run_xcodebuild 0
fi

if [ "$build_status" -ne 0 ] && [ ! -d "$RESULT_BUNDLE" ]; then
  elapsed=$(python3 -c "import time; print(f'{time.time() - $t_start:.1f}')")
  echo "error: xcodebuild exited $build_status and left no result bundle at $RESULT_BUNDLE after ${elapsed}s; log tail:" >&2
  tail -40 "$BUILD_LOG" >&2
  exit "$build_status"
fi

t_cov=$(python3 -c 'import time; print(time.time())')
echo "==> parsing results & writing coverage"
if ! xcrun xcresulttool get test-results summary --path "$RESULT_BUNDLE" \
    > build/test-results.json 2>/dev/null; then
  echo "warning: could not read test summary from result bundle" >&2
  : > build/test-results.json
  if [ "$build_status" -ne 0 ]; then
    echo "==> xcodebuild log tail:" >&2
    tail -40 "$BUILD_LOG" >&2
  fi
fi

XCODEBUILD_STATUS="$build_status" T_START="$t_start" T_COV="$t_cov" FAST="$FAST" \
  TIER="$TIER" \
  EXPLICIT_ONLY="$EXPLICIT_ONLY" \
  python3 scripts/lib/coverage_gates.py
