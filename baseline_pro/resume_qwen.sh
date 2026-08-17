#!/bin/bash
# Resume the paused Qwen3-coder-next SWE-bench Pro sweep.
#
# Paused 2026-08-16 08:00 because the Bedrock Mantle endpoint was serving almost
# no capacity: 10 workers, 1 container actually running, 2 instances finished in
# 50 minutes, and a steady trickle of 503 "Exceeded on-demand capacity" and 429s.
# The remaining ~574 instances would have taken about a week at that rate. The
# other three baselines were unaffected and are complete.
#
# Nothing is lost by pausing: completed trajectories are skipped on resume, and
# instances that were mid-flight simply re-run.
#
#   ./resume_qwen.sh              # 10 workers (this endpoint's measured optimum)
#   WORKERS=15 ./resume_qwen.sh
#
# Before resuming, check two things:
#   1. mwinit is fresh -- a sweep started with less cookie life than its own
#      duration will hit expired credentials partway through.
#   2. The endpoint has capacity. The probe below takes ~30s and tells you
#      whether it is worth starting at all:
#
#      KEY=$(python3 -c "import re;print(re.search(r'AWS_BEARER_TOKEN_BEDROCK=(\S+)', open('../.env').read()).group(1))")
#      time curl -s -o /dev/null -w '%{http_code}\n' -X POST \
#        -H "Authorization: Bearer $KEY" -H 'content-type: application/json' \
#        https://bedrock-mantle.us-east-2.api.aws/v1/chat/completions \
#        -d '{"model":"qwen.qwen3-coder-next","messages":[{"role":"user","content":"hi"}],"max_tokens":4}'
#
#      A prompt 200 in a second or two means go; 503s or multi-second latency
#      means the endpoint is still saturated and the sweep will crawl again.
set -uo pipefail
cd "$(dirname "$0")"

../setup_bedrock.sh --rotate >/dev/null 2>&1 || echo "WARNING: credential refresh failed; run mwinit"

NAME=mini-swe-agent__qwen3-coder-next PREFIX=qwen \
CONFIG=/work/configs/pro_mini_qwen.yaml \
TOKEN_REFRESH=1 AWS_REGION_ARG=us-east-2 MSWEA_COST_TRACKING=ignore_errors \
WORKERS="${WORKERS:-10}" EVAL_WORKERS="${EVAL_WORKERS:-12}" MIN_FREE_GB=150 \
    ./run_pro_baseline.sh >> sweep_qwen.log 2>&1
