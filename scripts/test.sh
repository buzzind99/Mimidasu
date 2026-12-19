#!/bin/zsh
#   scripts/test.sh          run tests with coverage, print compact summary
#   scripts/test.sh --fast   skip coverage (no instrumentation, no cov parse)
#   scripts/test.sh <extra xcodebuild args...>
#   MIMIDASU_PARALLEL_TESTING=1 scripts/test.sh   run suites across cloned
#     destinations (-parallel-testing-enabled YES -maximum-parallel-testing-
#     workers, MIMIDASU_PARALLEL_WORKERS workers, default 4). Measured
#     2026-12-19: hangs mid-run on this stack (Xcode 27, macOS TEST_HOST
#     destination) at 4 and 2 workers vs ~106s serial — adoption rejected,
#     keep off. Never combine with live (Tier3) suites — cloned
#     destinations race artifact seeding.
#
# xcodegen generate → xcodebuild test (output captured to build/xcodebuild.log)
# → xcresulttool test summary (+ per-line xccov export when coverage is on) →
# compact summary: test pass/fail (failing test names + messages), overall %,
# folder-floor gates, the changed-line gate (added executable lines vs HEAD:
# ≥85% overall, 100% on risk files unless waived in
# scripts/coverage-waivers.txt), a skip-baseline check (fails above 8 skips),
# uncovered lines in failed folders only (capped), wall time (total +
# coverage parse + coverage write).
# Full detail: build/xcodebuild.log, build/test-results.json,
# build/lcov.info, build/cov-html/index.html.
# Exits non-zero if tests fail, the result bundle is missing, or a coverage
# gate (folder floor, changed-line, waiver, or skip-baseline) fails.
set -euo pipefail

cd "$(dirname "$0")/.."

FAST=0
args=()
for arg in "$@"; do
  if [[ "$arg" == "--fast" ]]; then FAST=1; else args+=("$arg"); fi
done

echo "==> dictionary artifacts"
scripts/lib/ensure_test_dictionaries.sh

t_start=$(python3 -c 'import time; print(time.time())')

RESULT_BUNDLE="build/cov.xcresult"
BUILD_LOG="build/xcodebuild.log"

rm -rf "$RESULT_BUNDLE" build/test-results.json "$BUILD_LOG" build/cov.json \
  build/lcov.info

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
if [[ "${MIMIDASU_PARALLEL_TESTING:-0}" == "1" ]]; then
  parallel_args=(-parallel-testing-enabled YES -maximum-parallel-testing-workers "${MIMIDASU_PARALLEL_WORKERS:-4}")
  echo "==> parallel testing: on (workers ${MIMIDASU_PARALLEL_WORKERS:-4})"
fi

echo "==> xcodebuild test (output → $BUILD_LOG)"
set +e
# `${arr[@]+"${arr[@]}"}` expands to nothing (not an error) when the array is
# empty — plain `"${arr[@]}"` trips zsh's `set -u` on empty arrays.
xcodebuild test \
  -project Mimidasu.xcodeproj \
  -scheme Mimidasu \
  -destination 'platform=macOS,arch=arm64' \
  ${coverage_args[@]+"${coverage_args[@]}"} \
  ${parallel_args[@]+"${parallel_args[@]}"} \
  -resultBundlePath "$RESULT_BUNDLE" \
  -quiet \
  ${args[@]+"${args[@]}"} > "$BUILD_LOG" 2>&1
build_status=$?
set -e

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
  python3 - <<'PY'
import json, os, shutil, subprocess, sys, time
import fnmatch, re
from datetime import date

fast = os.environ.get("FAST") == "1"

build_status = int(os.environ.get("XCODEBUILD_STATUS") or 0)
try:
    with open("build/test-results.json") as f:
        tests = json.load(f)
except (OSError, ValueError):
    tests = None
failures = (tests or {}).get("testFailures") or []
skip_failed = False
zero_tests = False

t_parse = time.time()

prefixes = [
    ("State/",       "Mimidasu/State/"),
    ("Export/",      "Mimidasu/Export/"),
    ("Dictionary/",  "Mimidasu/Dictionary/"),
    ("Favorites/",   "Mimidasu/Favorites/"),
    ("Text/",        "Mimidasu/Text/"),
    ("Session/",     "Mimidasu/Session/"),
    ("Translation/", "Mimidasu/Translation/"),
    ("Model/",       "Mimidasu/Model/"),
    ("ASR/",         "Mimidasu/ASR/"),
    ("Audio/",       "Mimidasu/Audio/"),
    ("FFI/",         "Mimidasu/FFI/"),
    ("Security/",    "Mimidasu/Security/"),
    ("Archive/",     "Mimidasu/Archive/"),
    ("App/",         "Mimidasu/App/"),
    ("UI/",          "Mimidasu/UI/"),
]

# Folder floors are ratchets: lowered deliberately (State 97.0, Dictionary
# 98.5, Favorites 98.0, Text 98.5, Translation 98.5, Model 98.0, ASR 95.0,
# Archive 99.0; Session/Export/FFI/Security kept, Audio kept at 54.1).
# The primary gate is changed-line coverage below; floors only stop drift.
floors = {
    "State/":       97.0,
    "Export/":     100.0,
    "Dictionary/":  98.5,
    "Favorites/":   98.0,
    "Text/":       98.5,
    "Session/":     98.5,
    "Translation/": 98.5,
    "Model/":       98.0,
    "ASR/":         95.0,
    "Audio/":       54.1,
    "FFI/":         100.0,
    "Security/":   100.0,
    "Archive/":    99.0,
}

# Skips above this stable artifact-gated baseline mean a live suite vanished
# from the run; the non-fast verdict fails instead of reading PASS.
SKIP_BASELINE = 8

# Changed-line gate: 100% coverage required on these paths (unless waived).
# Dir-anchored forms name the current homes; `*/` forms anchor on the
# basename anywhere, so relocating a risk file into a subdir cannot demote
# it. Matching is case-insensitive (case-insensitive filesystems).
RISK_PATTERNS = [
    "Mimidasu/Session/*", "*/Session/*",
    "Mimidasu/Archive/ArchiveDatabase*.swift", "*/ArchiveDatabase*.swift",
    "Mimidasu/Archive/ArchiveTranslationJob*.swift", "*/ArchiveTranslationJob*.swift",
    "Mimidasu/ASR/ASREngineFactory*.swift", "*/ASREngineFactory*.swift",
    "Mimidasu/Security/*", "*/Security/*",
    "Mimidasu/Model/ModelVerifier*.swift", "*/ModelVerifier*.swift",
    "Mimidasu/Dictionary/JMDictFTSIndex*.swift", "*/JMDictFTSIndex*.swift",
    "Mimidasu/Dictionary/SQLiteDatabase*.swift", "*/SQLiteDatabase*.swift",
    "Mimidasu/Translation/TransientRetryLadder*.swift", "*/TransientRetryLadder*.swift",
    "Mimidasu/Audio/AudioCaptureHAL.swift", "*/AudioCaptureHAL.swift",
]

if failures:
    print("\nfailing tests:")
    for failure in failures:
        name = (failure.get("testName")
                or failure.get("testIdentifierString") or "<unknown>")
        print(f"  ✗ {name}")
        text = " ".join((failure.get("failureText") or "").split())
        if text:
            if len(text) > 120:
                text = text[:117] + "..."
            print(f"      {text}")
if tests:
    n_tests = tests.get("totalTestCount") or 0
    n_failed = tests.get("failedTests") or 0
    # Skips are counted in the denominator but were never named, so a suite
    # gated on a runtime artifact (the dictionary dylib, the tokenizer) could
    # vanish from the run and the summary would still read PASS. Named, not
    # failed: a suite disabled by an unavailable runtime is the script's own
    # precondition reporting itself unmet, not a broken test. The numerator
    # counts executed tests only — a skip is neither a pass nor a failure.
    n_skipped = tests.get("skippedTests") or 0
    skip_failed = (not fast) and n_skipped > SKIP_BASELINE
    zero_tests = n_tests == 0
    verdict = "FAIL" if (n_failed or build_status or skip_failed or zero_tests) else "PASS"
    skipped = f", {n_skipped} skipped" if n_skipped else ""
    print(f"tests: {n_tests - n_failed - n_skipped}/{n_tests}{skipped} {verdict}")
    if skip_failed:
        print(f"  ✗ skipped {n_skipped} > baseline {SKIP_BASELINE} — a suite vanished; "
              "see build/test-results.json")
    if zero_tests:
        print("  ✗ zero tests ran — summary present but empty (see build/test-results.json)")
else:
    print(f"tests: unknown ({'FAIL' if build_status else 'no summary'})")
if fast:
    records = []
else:
    # Per-line data: summary, gates, build/lcov.info + uncovered report; full
    # detail in artifacts. One `xccov view` over the whole archive: the old
    # per-file loop re-opened the 96MB result bundle 140+ times (~19s); a
    # single pass returns identical per-line data in under a second.
    try:
        xccov = subprocess.run(["xcrun", "--find", "xccov"],
                               capture_output=True, text=True, check=True).stdout.strip()
        doc = json.loads(subprocess.run(
            [xccov, "view", "--archive", "--json", "build/cov.xcresult"],
            capture_output=True, text=True, check=True).stdout)
        records = [
            (os.path.relpath(path, os.getcwd()),
             sorted((e["line"], e.get("executionCount", 0))
                     for e in lines if e.get("isExecutable")))
            for path, lines in doc.items()
            if "/Mimidasu/" in path and "/MimidasuTests/" not in path
        ]
    except (OSError, subprocess.CalledProcessError, ValueError) as e:
        print(f"coverage: could not read per-line coverage data ({e})")
        print("RESULT: FAIL")
        sys.exit(1)

agg = {label: [0, 0] for label, _ in prefixes}
overall = [0, 0]
for rel, da in records:
    lines = len(da)
    covered = sum(1 for _, c in da if c)
    overall[0] += lines
    overall[1] += covered
    for label, prefix in prefixes:
        if prefix in rel:
            agg[label][0] += lines
            agg[label][1] += covered
            break

failed_gates = []
passed = 0
total_lines, covered_lines = overall
overall_pct = (covered_lines / total_lines * 100) if total_lines else float("nan")
if not fast:
    for label, _ in prefixes:
        floor = floors.get(label)
        if floor is None:
            continue
        total, covered = agg[label]
        pct = (covered / total * 100) if total else float("nan")
        if pct >= floor:
            passed += 1
        else:
            failed_gates.append((label, pct, floor))

if fast:
    print("coverage: skipped (--fast)")
else:
    print(f"coverage: {overall_pct:.1f}% ({covered_lines}/{total_lines} lines) "
          f"· gates {passed}/{len(floors)} PASS")
    for label, pct, floor in failed_gates:
        print(f"  ✗ {label:<14}{pct:>6.1f}% < {floor:g}%")
    ungated = [(label, agg[label]) for label, _ in prefixes
               if label not in floors and agg[label][0] > 0]
    if ungated:
        print("ungated: " + " · ".join(
            f"{label} {covered / total * 100:.1f}%" for label, (total, covered) in ungated))

# Changed-line gate (non-fast only): added executable lines vs HEAD must be
# ≥85% covered overall and 100% on risk files. Waivers live in
# scripts/coverage-waivers.txt ("path:lines R-id reason YYYY-MM-DD"); an
# expired or malformed waiver fails the run. Untracked files under
# Mimidasu/ count every executable line as added. A risk-pattern .swift
# file with changed lines but no coverage record fails (not instrumented
# must not read green).
changed_failed = False
if not fast:
    def load_waivers():
        waivers, errors = [], []
        try:
            raw_lines = open("scripts/coverage-waivers.txt").read().splitlines()
        except (OSError, UnicodeDecodeError) as e:
            errors.append(f"coverage-waivers.txt unreadable ({e})")
            return waivers, errors
        today = date.today()
        for raw in raw_lines:
            s = raw.strip()
            if not s or s.startswith("#"):
                continue
            toks = s.split()
            path = spec = None
            expiry = None
            lns = set()
            ok = len(toks) >= 4 and re.fullmatch(r"R([1-9]|1[0-9]|2[0-4])", toks[1]) is not None
            if ok and ":" in toks[0]:
                path, spec = toks[0].split(":", 1)
                if not path.startswith("Mimidasu/"):
                    ok = False
                try:
                    expiry = date.fromisoformat(toks[-1])
                except ValueError:
                    ok = False
            elif ok:
                ok = False
            if ok:
                try:
                    for part in spec.split(","):
                        if "-" in part:
                            a, b = part.split("-", 1)
                            lo, hi = int(a), int(b)
                            if hi < lo or hi - lo > 10000:
                                raise ValueError
                            lns.update(range(lo, hi + 1))
                        elif part:
                            lns.add(int(part))
                        else:
                            ok = False
                except ValueError:
                    ok = False
            if not ok:
                errors.append(f"malformed waiver (want 'path:lines R-id reason YYYY-MM-DD'): {s}")
            elif expiry < today:
                errors.append(f"expired waiver (expired {expiry}, renew with a fresh R-id or remove): {s}")
            else:
                waivers.append((path, lns))
        return waivers, errors

    def is_risk(path):
        lowered = path.lower()
        return any(fnmatch.fnmatchcase(lowered, pat.lower()) for pat in RISK_PATTERNS)

    def waived(path, line, waivers):
        return any(line in lns and (path == wpath or path.endswith("/" + wpath))
                   for wpath, lns in waivers)

    waivers, gate_errors = load_waivers()
    rec_by_path = {rel: dict(da) for rel, da in records}

    def record_for(gitpath):
        if gitpath in rec_by_path:
            return rec_by_path[gitpath]
        for rel, d in rec_by_path.items():
            if rel.endswith("/" + gitpath):
                return d
        return None

    try:
        # Pin the diff format on the command line: a contributor's gitconfig
        # (diff.mnemonicPrefix / diff.noprefix / core.quotePath / external
        # diff / textconv) must not be able to make the parser below blind.
        diff = subprocess.run(
            ["git", "-c", "diff.mnemonicPrefix=false", "-c", "diff.noprefix=false",
             "-c", "core.quotePath=false",
             "diff", "HEAD", "--unified=0", "--no-color", "--no-ext-diff",
             "--no-textconv", "--src-prefix=a/", "--dst-prefix=b/",
             "--", "Mimidasu/"],
            capture_output=True, text=True, check=True).stdout
    except (OSError, subprocess.CalledProcessError) as e:
        diff = None
        gate_errors.append(f"changed-line gate could not run git diff HEAD: {e}")
    if diff is not None:
        added = {}
        cur = None
        new_line = 0
        unparsed_headers = 0
        for raw in diff.splitlines():
            if raw.startswith("+++ "):
                target = raw[4:]
                cur = target[2:] if target.startswith("b/") else None
                if cur is None and target != "/dev/null":
                    unparsed_headers += 1
            elif raw.startswith("@@ "):
                m = re.search(r"\+(\d+)", raw)
                new_line = int(m.group(1)) if m else 0
            elif cur is None or raw.startswith("\\") or raw.startswith("--- "):
                continue
            elif raw.startswith("+"):
                added.setdefault(cur, set()).add(new_line)
                new_line += 1
            elif raw.startswith("-"):
                pass
            else:
                new_line += 1
        if unparsed_headers:
            gate_errors.append(
                f"changed-line gate could not parse {unparsed_headers} diff header(s) "
                "(unexpected diff format)")
        try:
            untracked = [p for p in subprocess.run(
                ["git", "ls-files", "--others", "--exclude-standard", "-z", "--", "Mimidasu/"],
                capture_output=True, text=True, check=True).stdout.split("\0") if p]
        except (OSError, subprocess.CalledProcessError) as e:
            untracked = []
            gate_errors.append(f"changed-line gate could not list untracked files: {e}")
        no_record_risk = []
        for p in untracked:
            rec = record_for(p)
            if rec is None:
                if p.lower().endswith(".swift") and is_risk(p):
                    no_record_risk.append(p)
                continue
            added.setdefault(p, set()).update(rec.keys())
        changed_total = changed_covered = 0
        risk_uncovered = []
        uncovered_rest = []
        for path, lines in added.items():
            rec = record_for(path)
            if rec is None:
                if path.lower().endswith(".swift") and is_risk(path):
                    no_record_risk.append(path)
                continue
            for ln in sorted(lines):
                if ln not in rec:
                    continue  # added but not executable (comment, brace, blank)
                changed_total += 1
                if rec[ln]:
                    changed_covered += 1
                elif is_risk(path) and not waived(path, ln, waivers):
                    risk_uncovered.append((path, ln))
                else:
                    uncovered_rest.append((path, ln))
        pct = (changed_covered / changed_total * 100) if changed_total else 100.0
        overall_ok = pct >= 85.0
        changed_failed = bool(gate_errors or no_record_risk or risk_uncovered or not overall_ok)
        if changed_total:
            print(f"changed-line coverage: {pct:.1f}% ({changed_covered}/{changed_total})"
                  f" · risk files: {'OK' if not risk_uncovered and not no_record_risk else 'FAIL'}")
        elif no_record_risk:
            print("changed-line coverage: n/a · risk files: FAIL")
        else:
            print("changed-line coverage: n/a (no executable lines changed)")
        report = [f"  ✗ {e}" for e in gate_errors]
        report += [f"  ✗ {p}: risk file has no coverage record (not instrumented?)"
                   for p in no_record_risk]
        if risk_uncovered:
            report.append("  ✗ risk-file changed lines uncovered (100% required):")
            report += [f"      {p}:{ln}" for p, ln in risk_uncovered]
        if uncovered_rest and (not overall_ok or risk_uncovered):
            if not overall_ok:
                report.append(f"  ✗ changed-line coverage {pct:.1f}% < 85% — uncovered changed lines:")
            else:
                report.append("  ✗ other uncovered changed lines:")
            report += [f"      {p}:{ln}" for p, ln in uncovered_rest]
        for line in report[:50]:
            print(line)
        if len(report) > 50:
            print(f"  … and {len(report) - 50} more changed-line failures "
                  "(grep the changed files in build/lcov.info)")
    if diff is None:
        # git itself failed: the gate could not verify anything, so it must
        # fail loudly rather than read green.
        changed_failed = True
        for e in gate_errors:
            print(f"  ✗ {e}")

with open("build/lcov.info", "w") as f:
    for rel, da in records:
        f.write(f"SF:{rel}\n")
        for line, count in da:
            f.write(f"DA:{line},{count}\n")
        f.write(f"LF:{len(da)}\nLH:{sum(1 for _, c in da if c)}\nend_of_record\n")

if failed_gates:
    prefix_of = dict(prefixes)
    failed_prefixes = [prefix_of[label] for label, _, _ in failed_gates]
    uncovered = []
    for rel, da in records:
        if not any(rel.startswith(p) for p in failed_prefixes):
            continue
        misses = [line for line, count in da if count == 0]
        if misses:
            ranges = []
            start = prev = misses[0]
            for line in misses[1:]:
                if line == prev + 1:
                    prev = line
                else:
                    ranges.append((start, prev))
                    start = prev = line
            ranges.append((start, prev))
            uncovered.append((rel, len(misses), ranges))
    if uncovered:
        print("\nuncovered in failed gates:")
        shown_files = 0
        shown_lines = 0
        total_uncovered_lines = sum(c for _, c, _ in uncovered)
        for rel, count, ranges in sorted(uncovered, key=lambda r: (-r[1], r[0])):
            if shown_files >= 20 or shown_lines >= 200:
                break
            budget = 200 - shown_lines
            kept = []
            used = 0
            for a, b in ranges:
                if used >= budget:
                    break
                take_end = min(b, a + (budget - used) - 1)
                kept.append((a, take_end))
                used += take_end - a + 1
            span = ", ".join(f"{a}" if a == b else f"{a}-{b}" for a, b in kept)
            print(f"  {rel:<44} {count:>3}  lines: {span}")
            shown_files += 1
            shown_lines += used
        hidden_files = len(uncovered) - shown_files
        hidden_lines = total_uncovered_lines - shown_lines
        if hidden_files > 0 or hidden_lines > 0:
            bits = []
            if hidden_files > 0:
                bits.append(f"{hidden_files} more files")
            if hidden_lines > 0:
                bits.append("more lines")
            print(f"  … printer capped (top 20 files / 200 lines); {', '.join(bits)} "
                  "in build/lcov.info")

t_write = time.time()
detail = ""
if fast:
    shutil.rmtree("build/cov-html", ignore_errors=True)
    detail = "coverage artifacts skipped (--fast)"
else:
    shutil.rmtree("build/cov-html", ignore_errors=True)
    gen = subprocess.run(["genhtml", "build/lcov.info", "-o", "build/cov-html", "--quiet"],
                         capture_output=True, text=True)
    if gen.returncode == 0:
        detail = "build/cov-html/index.html · build/lcov.info"
    else:
        print(gen.stderr or gen.stdout, end="")
        detail = "build/lcov.info (genhtml failed)"
if build_status:
    detail += " · build/xcodebuild.log"
now = time.time()
print(f"time: tests {float(os.environ['T_COV']) - float(os.environ['T_START']):.1f}s + "
      f"res parse {t_parse - float(os.environ['T_COV']):.1f}s + "
      f"cov parse {t_write - t_parse:.1f}s + "
      f"cov write {now - t_write:.1f}s = "
      f"{now - float(os.environ['T_START']):.1f}s total")
print(f"detail: {detail}")
failed = (bool(failures) or bool(failed_gates) or build_status != 0
          or skip_failed or changed_failed or not tests or zero_tests)
print("RESULT: FAIL" if failed else "RESULT: PASS")
if failed:
    sys.exit(1)
PY
