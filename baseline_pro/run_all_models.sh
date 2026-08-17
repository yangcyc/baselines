#!/bin/bash
# Run the remaining SWE-bench Pro baselines back to back, after the in-flight one.
#
# Sequential on purpose: each sweep saturates the box (15 agent containers, then
# 15 grading containers, ~2GB of image per instance) and the between-batch prune
# would delete images another sweep was mid-run on.
#
#   ./run_all_models.sh            # wait for any running sweep, then gpt-5.4, then qwen
#   SKIP_WAIT=1 ./run_all_models.sh
set -uo pipefail
cd "$(dirname "$0")"

log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" | tee -a chain.log; }

if [ "${SKIP_WAIT:-0}" != "1" ]; then
    while pgrep -f "run_pro_baseline.sh" >/dev/null; do sleep 60; done
    log "no sweep running; starting the queue"
fi

# Both of these are Bedrock Mantle models, reached over the OpenAI-compatible
# endpoint with a bearer token, hence TOKEN_REFRESH=1 (the token is signed with
# ~25-minute STS credentials) and AWS_REGION_ARG=us-east-2 (Mantle's region).
# litellm prices neither, and mini-swe-agent turns a pricing lookup failure into
# a hard error mid-run, so cost tracking is told to ignore errors; the 250-step
# limit is what bounds these runs.
run_one() {
    local name="$1" prefix="$2" config="$3"
    log "=== starting $name ==="
    NAME="$name" PREFIX="$prefix" CONFIG="$config" \
        TOKEN_REFRESH=1 AWS_REGION_ARG=us-east-2 MSWEA_COST_TRACKING=ignore_errors \
        ./run_pro_baseline.sh >> "sweep_${prefix}.log" 2>&1
    log "=== finished $name (rc=$?) ==="
    if [ -f "$name/eval/eval_results.json" ]; then
        log "$name: $(grep -o ': true' "$name/eval/eval_results.json" | wc -l) resolved /"\
" $(grep -oE ': (true|false)' "$name/eval/eval_results.json" | wc -l) graded"
    fi
}

# GPT-5.4 is NOT queued: Bedrock Mantle serves it Responses-API-only ("The model
# 'openai.gpt-5.4' does not support the '/v1/chat/completions' API", verified),
# and Scale's mini-swe-agent fork ships no Responses-API model class -- only
# upstream mini-swe-agent does, and upstream takes the patch from the agent's
# final output rather than running `git add -A && git diff --cached` in /app the
# way the Pro fork does. Running it would mean a different scaffold, so it waits
# on a decision. configs/pro_mini_gpt54.yaml is ready either way.
run_one mini-swe-agent__qwen3-coder-next qwen  /work/configs/pro_mini_qwen.yaml

log "=== all queued sweeps done ==="
