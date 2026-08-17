#!/usr/bin/env python3
"""Write one CSV per model: per-instance resolution, steps and cost.

  python export_per_model_csv.py                       # every run found
  python export_per_model_csv.py mini-swe-agent__opus-4.6

Output goes to result_csv/<run>.csv, one row per instance:

  instance_id, repo, repo_language, resolved, status, exit_status,
  steps, cost_usd, patch_chars, tests_required, tests_passed

`resolved` is recomputed from the evaluator's own per-instance output json using
the official criterion (every FAIL_TO_PASS and PASS_TO_PASS must be PASSED),
rather than read from eval_results.json -- that file records `false` both for a
patch whose tests failed and for an instance whose container never ran, and this
sweep produced plenty of the latter. `status` keeps those apart:

  tested          the tests ran; `resolved` is a real verdict
  no_test_output  a patch exists but its tests never completed
  no_trajectory   the agent never produced a trajectory

`steps` is the model's api_calls -- the number of LM calls the agent made, which
is what both the fork and upstream record in info.model_stats.

`cost_usd` is 0 for the Mantle-hosted models (GPT-5.x, Qwen): litellm has no
price entry for those model ids, so cost tracking is disabled for them and the
step count is the only meaningful budget number.
"""

import csv
import glob
import json
import os
import sys

import pandas as pd
import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
OUT_DIR = os.path.join(HERE, "result_csv")
FIELDS = [
    "instance_id", "repo", "repo_language", "resolved", "status", "exit_status",
    "steps", "cost_usd", "patch_chars", "tests_required", "tests_passed",
]


def prefix_for(run_dir: str) -> str:
    found = glob.glob(os.path.join(run_dir, "eval", "instance_*", "*_output.json"))
    return os.path.basename(found[0]).rsplit("_output.json", 1)[0] if found else ""


def main() -> None:
    runs = sys.argv[1:] or sorted(
        os.path.basename(d) for d in glob.glob(os.path.join(HERE, "*__*"))
        if os.path.isdir(os.path.join(d, "trajs"))
    )
    os.makedirs(OUT_DIR, exist_ok=True)

    ds = pd.read_csv(os.path.join(HERE, "data", "swe_bench_pro_full.csv")).fillna("")
    ds = ds.set_index("instance_id", drop=False)
    all_ids = [i["instance_id"] for i in
               yaml.safe_load(open(os.path.join(HERE, "data", "instances.yaml")))]

    for run in runs:
        run_dir = os.path.join(HERE, run)
        prefix = prefix_for(run_dir)
        rows, n_res, n_tested = [], 0, 0

        for iid in all_ids:
            if iid not in ds.index:
                continue
            sample = ds.loc[iid]
            traj = os.path.join(run_dir, "trajs", iid, f"{iid}.traj.json")
            if not os.path.exists(traj):  # SWE-agent writes plain .traj
                alt = os.path.join(run_dir, "trajs", iid, f"{iid}.traj")
                traj = alt if os.path.exists(alt) else traj
            out = os.path.join(run_dir, "eval", iid, f"{prefix}_output.json")

            exit_status, steps, cost, patch_chars = "", "", "", ""
            if os.path.exists(traj):
                try:
                    info = json.load(open(traj)).get("info", {})
                    exit_status = info.get("exit_status", "")
                    stats = info.get("model_stats") or {}
                    steps = stats.get("api_calls", "")
                    cost = round(stats.get("instance_cost", 0) or 0, 4)
                    patch_chars = len(info.get("submission") or "")
                except Exception:
                    exit_status = "unreadable_trajectory"

            resolved, n_req, n_pass, status = "", "", "", "no_trajectory"
            if os.path.exists(out):
                try:
                    tests = json.load(open(out))["tests"]
                    passed = {t["name"] for t in tests if t["status"] == "PASSED"}
                    required = (set(eval(sample["fail_to_pass"]))
                                | set(eval(sample["pass_to_pass"])))
                    resolved = required <= passed
                    n_req, n_pass = len(required), len(required & passed)
                    status = "tested"
                    n_tested += 1
                    n_res += int(resolved)
                except Exception:
                    status = "unreadable_test_output"
            elif os.path.exists(traj):
                status = "no_test_output"

            rows.append({
                "instance_id": iid, "repo": sample["repo"],
                "repo_language": sample["repo_language"], "resolved": resolved,
                "status": status, "exit_status": exit_status, "steps": steps,
                "cost_usd": cost, "patch_chars": patch_chars,
                "tests_required": n_req, "tests_passed": n_pass,
            })

        path = os.path.join(OUT_DIR, f"{run}.csv")
        with open(path, "w", newline="") as f:
            w = csv.DictWriter(f, fieldnames=FIELDS)
            w.writeheader()
            w.writerows(rows)

        steps = [r["steps"] for r in rows if isinstance(r["steps"], int)]
        costs = [r["cost_usd"] for r in rows if isinstance(r["cost_usd"], float)]
        med = sorted(steps)[len(steps) // 2] if steps else 0
        print(f"{path}: {len(rows)} rows | {n_res}/{n_tested} tested resolved "
              f"| median steps {med} | total cost ${sum(costs):.2f}")


if __name__ == "__main__":
    main()
