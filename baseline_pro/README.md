# baseline_pro — SWE-bench Pro baselines

Agent baselines on the 731 public [SWE-bench Pro](https://huggingface.co/datasets/ScaleAI/SWE-bench_Pro)
instances, one directory per agent_model.

```
baseline_pro/
  harness/                     scaleapi/SWE-bench_Pro-os, unmodified
  mini-swe-agent/              scaleapi/mini-swe-agent, unmodified
  data/instances.yaml          from harness/helper_code/generate_sweagent_instances.py
  data/swe_bench_pro_full.csv  the HF dataset dumped to CSV (input to the evaluator)
  configs/pro_mini.yaml        mini-swe-agent's own swebp.yaml + environment/model blocks
  configs/pro_tool_use.yaml    SWE-agent config (see "Why not SWE-agent" below)
  run_pro_baseline.sh          the sweep driver
  <agent_model>/
    trajs/<instance_id>/       trajectories, logs and .pred patches
    trajs/exit_statuses.yaml   instances grouped by how the agent finished
    eval/<instance_id>/        official evaluator output, logs and applied patch
    eval/eval_results.json     instance_id -> resolved (bool), cumulative
    logs/                      run.log, agent_b<N>.log, eval_b<N>.log
```

## Running

```bash
./run_pro_baseline.sh                                   # mini-swe-agent + Opus 4.6
AGENT=swe-agent NAME=... CONFIG=... ./run_pro_baseline.sh
```

Batches of `BATCH=100` instances, `WORKERS=15` in flight. Each batch runs the
agent, gathers `.pred` files, evaluates them, then `docker system prune -a`s
before the next batch. Evaluation deliberately happens *before* the prune: agent
and evaluator use the same ~2GB sweap image per instance, so grading then is a
cache hit. Measured: ~46 min agent + ~13 min grading per batch, and the prune
returns ~226GB.

Everything substantive is upstream code — `mini-extra run-batch`,
`helper_code/gather_patches.py`, `swe_bench_pro_eval.py --use_local_docker`. The
script only sequences them and manages disk.

Re-running continues where it left off: the agent skips instances that already
have a trajectory, the evaluator skips instances that already have an output
json.

## Credentials

Opus 4.6 is reached through classic bedrock-runtime in us-east-1, authenticated
by SigV4 from `~/.aws/credentials`, which a cron re-mints every 10 minutes. That
cron dies when the midway cookie expires (~20h), and the sweep starts failing
with auth errors a few minutes later. **Run `mwinit` before the cookie ages out**
— the script refuses to start a sweep with less than an hour left on it.

## Why mini-swe-agent and not SWE-agent

SWE-agent cannot run these images on local Docker, for a structural reason
rather than a configuration one: SWE-ReX brings its runtime up *inside* each
instance container, so the image must be able to host a Python >= 3.10. The
sweap images can't, in four different ways, and none of the escape hatches
covers all of them:

  * pipx (SWE-ReX's fallback) cannot create its venv — `python3.x-venv` is
    absent, so ensurepip is missing (NodeBB);
  * installing swe-rex directly needs Python >= 3.10, and many images ship 3.9
    (gravitational/teleport is Debian 11 + Python 3.9.2). This alone failed 15
    of the first 38 instances attempted;
  * SWE-agent's own `python_standalone_dir` default builds a standalone Python
    on bookworm (glibc 2.36), which then will not run on glibc 2.31 images, and
    its `apt-get` step fails outright on Alpine;
  * some images carry a pip index pointing at a private proxy that no longer
    answers (qutebrowser: `index-url=http://127.0.0.1:9876/`).

Measured on four representative images, SWE-agent's stock default started 1 of
4. This is why Scale's own Pro scaffold deploys SWE-agent to Modal, whose image
layer injects a portable Python.

mini-swe-agent has no such requirement: its docker environment starts the image
with `docker run … sleep` and runs each command with `docker exec`, installing
nothing inside it. All four image families work, and Scale publishes it for Pro
themselves ("Results are comparable to SWE-Agent for Sonnet 4.5", 10/28).

The one image quirk that still has to be configured, for either scaffold, is
`--entrypoint=`: every sweap image sets `ENTRYPOINT ["/bin/bash"]`
([scaleapi/SWE-bench_Pro-os#6](https://github.com/scaleapi/SWE-bench_Pro-os/issues/6)),
so the keep-alive `sleep` would arrive as `bash sleep 2h` and the container
would exit immediately.

`swe-agent__opus-4.6/` holds the 15 trajectories from the SWE-agent attempt
before the switch; going further with it would require Modal.

## Results

| batch | instances | resolved | cumulative |
|-------|-----------|----------|------------|
| 1     | 0:100     | 47       | 47/100 (47%) |
| 2     | 100:200   | 42       | 89/200 (44%) |
| 3     | 200:300   | 46       | 135/300 (45%) |

Two bugs cost a restart each; both were environment failures, not agent
failures, and both are fixed in `configs/pro_mini.yaml`:

  * **pull timeout.** mini-swe-agent times the `docker run` call (which
    includes the image pull) out at 120s. Cold-pulling 2GB sweap images 15 at a
    time right after a between-batch prune blows past that, killing instances
    before their first model call: batch 2 lost 97 of 100. `pull_timeout: 1800`.
    The 105 casualties are preserved under `_failed_pull_timeout/`.
  * **credential expiry.** The role's STS credentials live ~25 minutes while a
    batch runs an hour-plus, and litellm caches Bedrock credentials process-wide
    for ~59 minutes on the default auth path — so calls start failing with "The
    security token included in the request is expired" partway through (44 of
    100 lost). litellm explicitly does *not* cache the **profile** auth path, so
    `aws_profile_name: default` makes it rebuild the boto3 session per call and
    re-read the cron-refreshed credentials file. Verified by replacing the file
    mid-process: the next call failed immediately, proving per-call reads. The
    44 casualties are preserved under `_failed_auth_expiry/`.
