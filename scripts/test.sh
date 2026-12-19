#!/bin/zsh
#   scripts/test.sh          run tests with coverage, print compact summary
#   scripts/test.sh --fast   skip coverage (no instrumentation, no cov parse)
#   scripts/test.sh --tier 0|1|2|3   tier selection (see scripts/test-tiers.tsv):
#     0 smoke picks · 1 affected (codegraph -d 2 ∩ manifest + risk overlay, cap 8)
#     · 2 full-minus-live (coverage gates; --fast allowed mid-work)
#     · 3 full incl. live suites. No flag = tier 3 (legacy behavior).
#     Tiers 0/1 always skip coverage+gates (selection runs). No --tier value is
#     combined with explicit -only-testing: args (explicit selection wins).
#   scripts/test.sh --audit-tiers   validate scripts/test-tiers.tsv only, exit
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
TEST_TIERS_OUT="build/.tier-audit.json" python3 - <<'PY'
import collections, glob, json, os, re, sys

def strip_strings_comments(lines):
    out, in_block, in_multi = [], False, False
    for ln in lines:
        s, i = "", 0
        while i < len(ln):
            if in_multi:
                j = ln.find('"""', i)
                if j < 0: i = len(ln); break
                in_multi, i = False, j + 3; continue
            if in_block:
                j = ln.find("*/", i)
                if j < 0: i = len(ln); break
                in_block, i = False, j + 2; continue
            if ln.startswith('"""', i): in_multi, i = True, i + 3; continue
            if ln.startswith("/*", i): in_block, i = True, i + 2; continue
            if ln.startswith("//", i): break
            c = ln[i]
            if c == '"':
                i += 1
                while i < len(ln):
                    if ln[i] == "\\": i += 2; continue
                    if ln[i] == '"': i += 1; break
                    i += 1
                s += '""'; continue
            s += c; i += 1
        out.append(s)
    return out

TYPE_RE = re.compile(r'^\s*(?:final\s+|public\s+|internal\s+|private\s+|fileprivate\s+)*?(struct|class|actor|enum)\s+([A-Za-z_][A-Za-z0-9_]*)')
EXT_RE = re.compile(r'^\s*(?:private\s+|public\s+|internal\s+|fileprivate\s+)*extension\s+([A-Za-z_][A-Za-z0-9_]*)')
ATTR_RE = re.compile(r'^\s*@([A-Za-z_][A-Za-z0-9_]*)')
FUNC_RE = re.compile(r'^\s*(?:[A-Za-z_][A-Za-z0-9_.<>\[\] ]*?\s+)?func\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(([^)]*)\)')
FUNC_HEAD_RE = re.compile(r'\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^>]*>)?\s*\(')

def scan_sig(sln, attr_text, idx):
    """Scan a func signature starting on sln. Returns ("record", name, inner, idx, attr)
    when the parameter list closes on this line, ("collect", state) when it spans
    lines (state = [name, paren_depth, inner_text, idx, attr]), else None."""
    hm = FUNC_HEAD_RE.search(sln)
    if not hm:
        return None
    depth, inner, seen = 0, "", False
    for ch in sln[hm.start():]:
        if ch == "(":
            depth += 1
            seen = True
            if depth > 1:
                inner += ch
        elif ch == ")":
            depth -= 1
            if depth >= 1:
                inner += ch
        elif seen and depth >= 1:
            inner += ch
    if seen and depth <= 0:
        return ("record", hm.group(1), inner, idx, attr_text)
    return ("collect", [hm.group(1), depth, inner, idx, attr_text])

files = sorted(glob.glob("MimidasuTests/**/*.swift", recursive=True))
recs, unattributed = [], []
for f in files:
    raw = open(f, encoding="utf-8", errors="replace").read().splitlines()
    lines = strip_strings_comments(raw)
    depth, stack, file_types = 0, [], {}
    pending, pending_open, sig = [], 0, None
    for idx, (ln, sln) in enumerate(zip(raw, lines), 1):
        am, tm = ATTR_RE.match(sln), TYPE_RE.match(sln)
        em = None if tm else EXT_RE.match(sln)
        fm = FUNC_RE.match(sln) if not tm and not em else None
        if sig is not None:
            for ch in sln:
                if ch == "(":
                    sig[1] += 1
                    if sig[1] > 1:
                        sig[2] += ch
                elif ch == ")":
                    sig[1] -= 1
                    if sig[1] >= 1:
                        sig[2] += ch
                elif sig[1] >= 1:
                    sig[2] += ch
            if sig[1] <= 0:
                if stack:
                    stack[-1]["tests"].append((sig[0], sig[3], bool(sig[2].strip()), sig[4]))
                else:
                    unattributed.append((f, sig[3], sig[0]))
                sig = None
                pending, pending_open = [], 0
        elif am and not tm and not em:
            pending.append((am.group(1), sln.strip()))
            pending_open = max(0, pending_open + sln.count("(") - sln.count(")"))
            if any(a == "Test" for a, _ in pending):
                res = scan_sig(sln, " ".join(t for _, t in pending), idx)
                if res and res[0] == "record":
                    if stack:
                        stack[-1]["tests"].append((res[1], res[3], bool(res[2].strip()), res[4]))
                    else:
                        unattributed.append((f, res[3], res[1]))
                    pending, pending_open = [], 0
                elif res:
                    sig = res[1]
        elif tm:
            if sig is not None:
                unattributed.append((f, sig[3], sig[0] + " (signature interrupted by declaration)"))
                sig = None
            elif any(a == "Test" for a, _ in pending):
                unattributed.append((f, idx, "<@Test without func>"))
            name = tm.group(2)
            attrtext = " ".join(t for _, t in pending)
            rec = {"name": name, "file": f, "line": idx, "depth": depth,
                   "has_suite": any(a == "Suite" for a, _ in pending),
                   "attr": attrtext,
                   "serialized": ".serialized" in attrtext, "tests": [],
                   "external_ext": False}
            recs.append(rec); file_types[name] = rec; stack.append(rec)
            pending, pending_open = [], 0
        elif em:
            if sig is not None:
                unattributed.append((f, sig[3], sig[0] + " (signature interrupted by declaration)"))
                sig = None
            elif any(a == "Test" for a, _ in pending):
                unattributed.append((f, idx, "<@Test without func>"))
            name = em.group(1)
            if name in file_types:
                stack.append(file_types[name])
            else:
                rec = {"name": name, "file": f, "line": idx, "depth": depth,
                       "has_suite": False, "serialized": False, "tests": [],
                       "external_ext": True}
                recs.append(rec); stack.append(rec)
            pending, pending_open = [], 0
        elif fm and any(a == "Test" for a, _ in pending):
            if stack:
                stack[-1]["tests"].append((fm.group(1), idx, bool(fm.group(2).strip()),
                                           " ".join(t for _, t in pending)))
            else:
                unattributed.append((f, idx, fm.group(1)))
            pending, pending_open = [], 0
        elif any(a == "Test" for a, _ in pending) and FUNC_HEAD_RE.search(sln):
            res = scan_sig(sln, " ".join(t for _, t in pending), idx)
            if res and res[0] == "record":
                if stack:
                    stack[-1]["tests"].append((res[1], res[3], bool(res[2].strip()), res[4]))
                else:
                    unattributed.append((f, res[3], res[1]))
                pending, pending_open = [], 0
            elif res:
                sig = res[1]
        elif sln.strip() and pending_open == 0 and not am:
            if any(a == "Test" for a, _ in pending):
                unattributed.append((f, idx, "<@Test without func>"))
            pending = []
        elif sln.strip() and pending_open > 0:
            if pending:
                k, t = pending[-1]
                pending[-1] = (k, t + " " + sln.strip())
            pending_open = max(0, pending_open + sln.count("(") - sln.count(")"))
        depth += sln.count("{") - sln.count("}")
        while stack and depth <= stack[-1]["depth"]:
            stack.pop()
    if sig is not None:
        unattributed.append((f, sig[3], sig[0] + " (unterminated signature)"))
    elif any(a == "Test" for a, _ in pending):
        unattributed.append((f, len(raw), "<@Test without func>"))
primaries, merged_extra = {}, collections.defaultdict(list)
for r in recs:
    if r["external_ext"]:
        merged_extra[r["name"]].extend(r["tests"])
    else:
        primaries.setdefault(r["name"], []).append(r)
for name, tests in merged_extra.items():
    if name in primaries:
        target = next((r for r in primaries[name] if r["has_suite"] or r["tests"]), primaries[name][0])
        target["tests"].extend(tests)
errors = []
suite_set = {}
for name, lst in primaries.items():
    like = [r for r in lst if r["has_suite"] or r["tests"]]
    if not like:
        continue
    if len(lst) > 1:
        errors.append(f"ambiguous suite name {name} ({len(lst)} types declare it; -only-testing: cannot tell them apart)")
    suite_set[name] = like[0]
for name, rec in suite_set.items():
    if rec["depth"] > 0:
        errors.append(f"{name}: suite type nested at depth {rec['depth']} in {rec['file']} — bare-name -only-testing: cannot address it; flatten the suite")
if unattributed:
    errors.append(f"{len(unattributed)} @Test func(s) outside any suite type (first: {unattributed[0][0]}:{unattributed[0][1]} {unattributed[0][2]})")
try:
    raw = open("scripts/test-tiers.tsv", encoding="utf-8").read().splitlines()
except (OSError, UnicodeDecodeError) as e:
    print(f"tier audit: FAIL — scripts/test-tiers.tsv unreadable ({e})")
    sys.exit(1)
suite_rows, test_rows = {}, []
for ln, rawline in enumerate(raw, 1):
    s = rawline.strip()
    if not s or s.startswith("#"):
        continue
    parts = rawline.split("\t")
    if len(parts) != 4:
        errors.append(f"line {ln}: want 4 tab-separated fields (kind, id, tier, area): {rawline[:80]}")
        continue
    kind, tid, tier_s, area = parts
    if kind not in ("suite", "test") or tier_s not in ("0", "1", "2", "3"):
        errors.append(f"line {ln}: bad kind/tier: {rawline[:80]}")
        continue
    tier = int(tier_s)
    if kind == "suite":
        if tier == 0:
            errors.append(f"line {ln}: suite rows carry tier 1-3 (tier0 is test rows only): {tid}")
        if tid in suite_rows:
            errors.append(f"line {ln}: suite {tid} classified twice")
        suite_rows[tid] = (tier, area)
    else:
        if tier != 0:
            errors.append(f"line {ln}: test rows carry tier 0 only: {tid}")
        if tid in test_rows:
            errors.append(f"line {ln}: tier0 test {tid} listed twice")
        test_rows.append(tid)
def capped(names):
    return ", ".join(names[:20]) + (" …" if len(names) > 20 else "")
missing = sorted(set(suite_set) - set(suite_rows))
unknown = sorted(set(suite_rows) - set(suite_set))
if missing:
    errors.append(f"{len(missing)} suite(s) unclassified in scripts/test-tiers.tsv: {capped(missing)}")
if unknown:
    errors.append(f"{len(unknown)} manifest suite row(s) with no matching suite in source: {capped(unknown)}")
for name, (tier, area) in suite_rows.items():
    rec = suite_set.get(name)
    if rec and area != rec["file"].split("/")[1]:
        errors.append(f"{name}: manifest area {area} != source area {rec['file'].split('/')[1]} ({rec['file']})")
for tid in test_rows:
    if "/" not in tid:
        errors.append(f"tier0 row {tid}: want SuiteType/testFunction")
        continue
    suite, func = tid.split("/", 1)
    rec = suite_set.get(suite)
    if rec is None:
        errors.append(f"tier0 row {tid}: suite not in source")
        continue
    if suite in suite_rows and suite_rows[suite][0] == 3:
        errors.append(f"tier0 row {tid}: points into a tier3 (live) suite")
        continue
    matches = [t for t in rec["tests"] if t[0] == func]
    if len(matches) != 1:
        errors.append(f"tier0 row {tid}: {len(matches)} matching test(s) in {suite} (want exactly 1)")
    elif matches[0][2]:
        errors.append(f"tier0 row {tid}: parameterized tests cannot be smoke rows")
    elif "Tier0Trait(" not in matches[0][3]:
        errors.append(f"tier0 row {tid}: @Test lacks Tier0Trait() (manifest and traits must agree)")
trait0_sites = {(name, t[0]) for name, rec in suite_set.items() for t in rec["tests"]
                if len(t) > 3 and "Tier0Trait(" in t[3]}
row0_sites = {(tid.split("/", 1)[0], tid.split("/", 1)[1]) for tid in test_rows if "/" in tid}
for suite, func in sorted(trait0_sites - row0_sites):
    errors.append(f"{suite}/{func}: @Test carries Tier0Trait() but has no tier0 manifest row")
for name, (tier, area) in suite_rows.items():
    rec = suite_set.get(name)
    if rec is None:
        continue
    attr = rec.get("attr", "")
    expected = f"Tier{tier}Trait("
    if expected not in attr:
        errors.append(f"{name}: @Suite lacks {expected} (manifest tier {tier}; traits and manifest must agree)")
    for other in range(4):
        if other != tier and f"Tier{other}Trait(" in attr:
            errors.append(f"{name}: @Suite carries Tier{other}Trait( but manifest tier is {tier}")
    if rec["serialized"] and ".timeLimit(.minutes(2))" not in attr:
        errors.append(f"{name}: serialized suite lacks .timeLimit(.minutes(2))")
files_map = collections.defaultdict(list)
for name, rec in suite_set.items():
    files_map[rec["file"]].append(name)
with open(os.environ["TEST_TIERS_OUT"], "w") as fh:
    json.dump({"suites": {n: {"file": r["file"], "area": r["file"].split("/")[1],
                               "tests": r["tests"], "serialized": r["serialized"]}
                          for n, r in suite_set.items()},
               "files": dict(files_map)}, fh)
if errors:
    print("tier audit: FAIL")
    for e in errors[:30]:
        print(f"  ✗ {e}")
    if len(errors) > 30:
        print(f"  … and {len(errors) - 30} more tier-audit errors")
    sys.exit(1)
c = collections.Counter(t for t, _ in suite_rows.values())
print(f"tier audit: OK — {len(suite_set)} suites (tier1={c[1]} tier2={c[2]} tier3={c[3]}), {len(test_rows)} tier0 tests")
PY
if [[ "$AUDIT_ONLY" -eq 1 ]]; then
  exit 0
fi

# Tier selection: build -only-testing: / -skip-testing: args from the manifest.
# An explicit -only-testing: in the passthrough args always wins (targeted runs).
EXPLICIT_ONLY=0
for a in ${args[@]+"${args[@]}"}; do
  case "$a" in -only-testing:*|-only-testing) EXPLICIT_ONLY=1 ;; esac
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
  TIER="$TIER" python3 - <<'PY'
import json, os, subprocess, sys
tier = int(os.environ["TIER"])
suite_tier, test_rows = {}, []
for rawline in open("scripts/test-tiers.tsv", encoding="utf-8"):
    parts = rawline.rstrip("\n").split("\t")
    if len(parts) != 4 or parts[0].startswith("#"):
        continue
    if parts[0] == "suite":
        suite_tier[parts[1]] = int(parts[2])
    elif parts[0] == "test":
        test_rows.append(parts[1])
audit = json.load(open("build/.tier-audit.json"))
args = []
if tier == 0:
    if not test_rows:
        print("error: tier 0 selected no tests (manifest has no test rows)", file=sys.stderr)
        sys.exit(2)
    args = [f"-only-testing:MimidasuTests/{r}()" for r in test_rows]
    print(f"==> tier 0 smoke: {len(test_rows)} tests (scripts/test-tiers.tsv)")
elif tier == 2:
    t3 = sorted(n for n, t in suite_tier.items() if t == 3)
    args = [f"-skip-testing:MimidasuTests/{n}" for n in t3]
    print(f"==> tier 2 full-minus-live: excluding {len(t3)} tier3 suite(s)")
elif tier == 1:
    OVERLAY = {"Session", "Archive", "Translation", "ASR", "Security", "Model", "State"}
    def git_changed(cmd):
        r = subprocess.run(cmd, capture_output=True, text=True)
        if r.returncode:
            print(f"error: {' '.join(cmd)} failed: {r.stderr.strip()[:300]}", file=sys.stderr)
            sys.exit(2)
        return [p for p in r.stdout.split("\0") if p]
    changed = (git_changed(["git", "-c", "core.quotePath=false", "diff", "HEAD", "--name-only", "-z"])
               + git_changed(["git", "-c", "core.quotePath=false", "ls-files", "--others", "--exclude-standard", "-z"]))
    prod = [p for p in changed if p.startswith("Mimidasu/") and p.endswith(".swift")]
    changed_tests = [p for p in changed if p.startswith("MimidasuTests/") and p.endswith(".swift")]
    support_changed = [p for p in changed_tests if p.startswith("MimidasuTests/TestSupport/")]
    if support_changed:
        shown = ", ".join(support_changed[:3]) + (" …" if len(support_changed) > 3 else "")
        print(f"error: tier 1 cannot select the consumers of changed TestSupport file(s) ({shown}) — "
              "shared fakes are invisible to the affected graph. Use --tier 2.", file=sys.stderr)
        sys.exit(2)
    files_map = audit["files"]
    group_a = []
    for p in changed_tests:
        group_a.extend(sorted(files_map.get(p, [])))
    areas = sorted({p.split("/")[1] for p in prod if len(p.split("/")) > 2} & OVERLAY)
    overlay = sorted(n for n, t in suite_tier.items()
                     if t == 1 and audit["suites"][n]["area"] in areas)
    group_b = []
    if prod:
        try:
            r = subprocess.run(["codegraph", "affected", "-d", "2", "-q"] + prod,
                               capture_output=True, text=True)
        except OSError as e:
            print(f"error: codegraph affected could not run (tier1 selection is fail-closed): {e}", file=sys.stderr)
            sys.exit(2)
        if r.returncode != 0:
            print(f"error: codegraph affected failed (tier1 selection is fail-closed): {(r.stderr or r.stdout).strip()[:400]}", file=sys.stderr)
            sys.exit(2)
        for line in r.stdout.splitlines():
            names = files_map.get(line.strip())
            if names:
                group_b.extend(sorted(n for n in names if suite_tier.get(n) != 3))
    selected_all = []
    for n in group_a + overlay + group_b:
        if suite_tier.get(n) == 3 and n not in group_a:
            continue
        if n not in selected_all:
            selected_all.append(n)
    selected, trimmed = selected_all[:8], selected_all[8:]
    if not selected:
        print("error: tier 1 selected no suites (no changed files vs HEAD and no overlay trigger). "
              "Use --tier 2 for a full run or pass -only-testing: explicitly.", file=sys.stderr)
        sys.exit(2)
    print(f"==> tier 1 affected: {len(selected)} suite(s) (changed vs HEAD; overlay areas: {', '.join(areas) or 'none'})")
    for n in selected:
        print(f"    {n}")
    if trimmed:
        shown = ", ".join(trimmed[:12]) + (f" … and {len(trimmed) - 12} more" if len(trimmed) > 12 else "")
        print(f"    trimmed by cap 8: {shown}")
    args = [f"-only-testing:MimidasuTests/{n}" for n in selected]
with open("build/.tier-args.txt", "w") as f:
    f.write("".join(a + "\n" for a in args))
PY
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
# Parallel testing clones destinations and races artifact seeding; never run a
# live (tier3) suite under clones. Decide from the resolved selection, not the
# tier label: an explicit -only-testing can pull a live suite into any tier,
# tier1's changed-test group can include one, and a default tier3 full run
# always includes them.
if [[ "${MIMIDASU_PARALLEL_TESTING:-0}" == "1" ]]; then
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
    echo "error: parallel testing would run live (tier3) suite(s) under cloned destinations (hangs on this stack; races artifact seeding). Unset MIMIDASU_PARALLEL_TESTING, use --tier 2, or target a non-live suite." >&2
    exit 2
  fi
fi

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
  TIER="$TIER" \
  EXPLICIT_ONLY="$EXPLICIT_ONLY" \
  python3 - <<'PY'
import json, os, shutil, subprocess, sys, time
import fnmatch, re
from datetime import date

fast = os.environ.get("FAST") == "1"
tier = int(os.environ.get("TIER") or 3)
explicit_only = os.environ.get("EXPLICIT_ONLY") == "1"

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
    if tier == 3 and n_skipped and not explicit_only:
        print(f"  Tier3 skips reported: {n_skipped} (live suites — reported, never silently green; "
              "see build/test-results.json)")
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
floor_notes = []  # below-ratchet folders on tier2 scope (informational there)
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
        elif tier >= 3:
            failed_gates.append((label, pct, floor))
        else:
            # Tier2 scope excludes the live suites some folders' coverage
            # depends on (e.g. ASR's CrispASRLibrary via the live runtime), so
            # ratchet floors measured on the full scope cannot gate Tier2;
            # they still enforce on tier3/default full runs. The changed-line
            # gate below is Tier2's primary gate.
            floor_notes.append((label, pct, floor))

if fast:
    print("coverage: skipped (--fast)")
else:
    gates_note = "PASS" if tier >= 3 else "informational on tier2 (ratchets enforce on tier3)"
    print(f"coverage: {overall_pct:.1f}% ({covered_lines}/{total_lines} lines) "
          f"· gates {passed}/{len(floors)} {gates_note}")
    for label, pct, floor in failed_gates:
        print(f"  ✗ {label:<14}{pct:>6.1f}% < {floor:g}%")
    for label, pct, floor in floor_notes:
        print(f"  ~ {label:<14}{pct:>6.1f}% < {floor:g}% (below ratchet; tier2 scope excludes live suites)")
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
