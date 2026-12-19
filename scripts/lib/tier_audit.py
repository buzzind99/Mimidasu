# Tier manifest audit: discovers @Suite/@Test sites in MimidasuTests,
# validates them against scripts/test-tiers.tsv, writes the audit JSON
# named by $TEST_TIERS_OUT. Extracted verbatim from test.sh (was a heredoc).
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
