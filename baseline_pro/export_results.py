#!/usr/bin/env python3
"""Export SWE-bench Pro baseline results to CSV.

  python export_results.py                    # every <agent>__<model>/ run found
  python export_results.py mini-swe-agent__opus-4.6

Writes, next to this script:
  results_instances.csv   one row per (run, instance)
  results_summary.csv     one row per run, plus per-language breakdowns

Resolution is recomputed here from the evaluator's own per-instance output json
using the official criterion (every FAIL_TO_PASS and PASS_TO_PASS must be
PASSED), rather than read from eval_results.json. That matters: the evaluator
writes `false` both for a patch that genuinely failed its tests and for an
instance whose container never ran -- an image pull that timed out, a disk that
filled. Those two are not the same result, so they are separate `status` values
here and the summary reports the resolve rate over *tested* instances.
"""

import csv
import glob
import json
import os
import sys
from collections import Counter, defaultdict

import pandas as pd
import yaml

HERE = os.path.dirname(os.path.abspath(__file__))

FIELDS = [
    "run", "instance_id", "repo", "repo_language", "status", "resolved",
    "exit_status", "api_calls", "instance_cost_usd",
    "tests_required", "tests_passed", "patch_chars",
]


def load_runs(argv):
    if len(argv) > 1:
        return argv[1:]
    return sorted(
        os.path.basename(d) for d in glob.glob(os.path.join(HERE, "*__*"))
        if os.path.isdir(os.path.join(d, "trajs"))
    )


def prefix_for(run_dir):
    """The <prefix> the evaluator wrote its files with, taken from disk."""
    found = glob.glob(os.path.join(run_dir, "eval", "instance_*", "*_output.json"))
    if found:
        return os.path.basename(found[0]).rsplit("_output.json", 1)[0]
    return "opus46"


def main() -> None:
    ds = pd.read_csv(os.path.join(HERE, "data", "swe_bench_pro_full.csv")).fillna("")
    ds = ds.set_index("instance_id", drop=False)
    all_ids = [i["instance_id"] for i in
               yaml.safe_load(open(os.path.join(HERE, "data", "instances.yaml")))]

    rows, summary = [], []
    for run in load_runs(sys.argv):
        run_dir = os.path.join(HERE, run)
        prefix = prefix_for(run_dir)
        per_lang = defaultdict(lambda: [0, 0])  # language -> [resolved, tested]
        counts = Counter()

        for iid in all_ids:
            if iid not in ds.index:
                continue
            sample = ds.loc[iid]
            traj_path = os.path.join(run_dir, "trajs", iid, f"{iid}.traj.json")
            out_path = os.path.join(run_dir, "eval", iid, f"{prefix}_output.json")

            exit_status, api_calls, cost, patch_chars = "", "", "", ""
            if os.path.exists(traj_path):
                try:
                    info = json.load(open(traj_path)).get("info", {})
                    exit_status = info.get("exit_status", "")
                    stats = info.get("model_stats", {}) or {}
                    api_calls = stats.get("api_calls", "")
                    cost = round(stats.get("instance_cost", 0) or 0, 4)
                    patch_chars = len(info.get("submission") or "")
                except Exception:
                    exit_status = "unreadable_trajectory"

            resolved, n_req, n_pass = "", "", ""
            if os.path.exists(out_path):
                try:
                    tests = json.load(open(out_path))["tests"]
                    passed = {t["name"] for t in tests if t["status"] == "PASSED"}
                    required = (set(eval(sample["fail_to_pass"]))
                                | set(eval(sample["pass_to_pass"])))
                    resolved = required <= passed
                    n_req, n_pass = len(required), len(required & passed)
                    status = "tested"
                    per_lang[sample["repo_language"]][1] += 1
                    per_lang[sample["repo_language"]][0] += int(resolved)
                except Exception:
                    status = "unreadable_test_output"
            elif os.path.exists(traj_path):
                # Patch exists but its tests never ran to completion.
                status = "no_test_output"
            else:
                status = "no_trajectory"

            counts[status] += 1
            if status == "tested":
                counts["resolved" if resolved else "unresolved"] += 1

            rows.append({
                "run": run, "instance_id": iid, "repo": sample["repo"],
                "repo_language": sample["repo_language"], "status": status,
                "resolved": resolved, "exit_status": exit_status,
                "api_calls": api_calls, "instance_cost_usd": cost,
                "tests_required": n_req, "tests_passed": n_pass,
                "patch_chars": patch_chars,
            })

        tested = counts["tested"]
        summary.append({
            "run": run, "scope": "ALL", "instances": len(all_ids), "tested": tested,
            "resolved": counts["resolved"],
            "resolve_rate_of_tested": round(counts["resolved"] / tested, 4) if tested else "",
            "resolve_rate_of_all": round(counts["resolved"] / len(all_ids), 4),
            "no_test_output": counts["no_test_output"],
            "no_trajectory": counts["no_trajectory"],
        })
        for lang, (res, tot) in sorted(per_lang.items()):
            summary.append({
                "run": run, "scope": lang, "instances": tot, "tested": tot,
                "resolved": res,
                "resolve_rate_of_tested": round(res / tot, 4) if tot else "",
                "resolve_rate_of_all": "", "no_test_output": "", "no_trajectory": "",
            })

    inst_csv = os.path.join(HERE, "results_instances.csv")
    with open(inst_csv, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=FIELDS)
        w.writeheader()
        w.writerows(rows)

    sum_csv = os.path.join(HERE, "results_summary.csv")
    with open(sum_csv, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(summary[0]))
        w.writeheader()
        w.writerows(summary)

    print(f"wrote {inst_csv}  ({len(rows)} rows)")
    print(f"wrote {sum_csv}\n")
    for s in summary:
        if s["scope"] != "ALL":
            continue
        rate = s["resolve_rate_of_tested"]
        rate = f"{rate:.1%}" if isinstance(rate, float) else "n/a"
        print(f"{s['run']}: {s['resolved']}/{s['tested']} tested resolved ({rate}), "
              f"{s['no_test_output']} untested, {s['no_trajectory']} without trajectory")


if __name__ == "__main__":
    main()
