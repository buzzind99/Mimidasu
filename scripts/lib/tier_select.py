# Tier selection: reads scripts/test-tiers.tsv + the audit JSON and prints
# -only-testing:/-skip-testing: args for $TIER (0 smoke, 1 affected+overlay,
# 2 full-minus-live). Extracted verbatim from test.sh (was a heredoc).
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
