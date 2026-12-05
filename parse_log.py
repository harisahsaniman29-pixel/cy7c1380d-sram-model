import re
import sys
from collections import Counter

c = Counter()
fails = []
in_no_contention = False

with open(sys.argv[1]) as f:
    for line in f:
        if "[TB] READ PASS" in line:
            c["read_pass"] += 1
        elif "[TB] READ FAIL" in line:
            c["read_fail"] += 1
            fails.append(line.strip())
        elif "[TB] CHECK PASS" in line:
            c["check_pass"] += 1
        elif "[TB] CHECK FAIL" in line:
            c["check_fail"] += 1
            fails.append(line.strip())
        elif "[TB] WRITE" in line:
            c["writes"] += 1

        m = re.search(r"\[TB\] INJECT (\w+)", line)
        if m:
            c["inj_" + m.group(1).lower()] += 1

        if "[TB] EXPECT_NO_CONTENTION BEGIN" in line:
            in_no_contention = True
        elif "[TB] EXPECT_NO_CONTENTION END" in line:
            in_no_contention = False

        if "[TIMING_VIOLATION]" in line:
            kind = "hold" if "Hold" in line else "setup"
            sig = "dq" if "DQ" in line else "ctrl"
            c[f"det_{kind}_{sig}"] += 1

        if "[CONTENTION]" in line:
            if in_no_contention:
                c["unexpected_contention"] += 1
                fails.append("Unexpected contention: " + line.strip())
            else:
                c["det_contention"] += 1

        if "[TB] RESULT" in line:
            c["result_" + line.split("RESULT")[1].strip().split()[0].lower()] += 1

print(f"Writes: {c['writes']}  Read pass: {c['read_pass']}  Read fail: {c['read_fail']}")
print(f"Directed checks: pass={c['check_pass']} fail={c['check_fail']}")
for kind in ("setup_ctrl", "setup_dq", "hold_ctrl", "hold_dq"):
    inj, det = c[f"inj_{kind}"], c[f"det_{kind}"]
    print(f"{kind:11s} injected={inj} detected={det} {'OK' if det >= inj else 'MISSED'}")
print(f"contention  injected={c['inj_contention']} detected-lines={c['det_contention']} "
      f"{'OK' if c['det_contention'] >= c['inj_contention'] else 'MISSED'}")
print(f"unexpected contention (should be 0): {c['unexpected_contention']}")
print(f"Testbench verdict: {'PASS' if c['result_pass'] else 'FAIL / missing'}")
for l in fails:
    print("FAIL:", l)
