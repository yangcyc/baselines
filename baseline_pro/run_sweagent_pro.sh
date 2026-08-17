#!/bin/bash
# GPT-5.4 on SWE-bench Pro with FULL SWE-agent -- the scaffold behind Scale's
# published leaderboard numbers, as opposed to the mini-swe-agent runs.
#
# What it took to make SWE-agent work on these images at all is documented in
# configs/pro_sweagent_gpt54.yaml; in short, an interpreter is mounted into each
# instance container because SWE-ReX needs Python >= 3.10 inside and the sweap
# images cannot supply one, and GPT-5.x is reached through the Responses API.
#
# The agent runs through sweagent_with_refresh.py, which re-mints the Mantle
# bearer token in-process (it is signed with ~25-minute STS credentials) and
# makes AuthenticationError retryable -- Mantle rejects a small fraction of good
# tokens and SWE-agent otherwise treats that as fatal, losing the whole instance.
#
# Everything after the agent step is the same official harness as the other runs:
# gather_patches.py, then swe_bench_pro_eval.py --use_local_docker, graded before
# the between-batch prune and bounded to the batch's own instances.
set -uo pipefail
cd "$(dirname "$0")"
ROOT="$(pwd -P)"

NAME="${NAME:-swe-agent__gpt-5.4}"
PREFIX="${PREFIX:-sweagpt54}"
BATCH="${BATCH:-100}"
WORKERS="${WORKERS:-40}"
EVAL_WORKERS="${EVAL_WORKERS:-12}"
TOTAL="${TOTAL:-731}"
START="${START:-0}"
MIN_FREE_GB="${MIN_FREE_GB:-150}"

OUT="$ROOT/$NAME"; TRAJS="$OUT/trajs"; EVAL="$OUT/eval"; LOGS="$OUT/logs"
IMAGES_TAR="$ROOT/cache/harness_images.tar"
DOCKER_GID="$(getent group yangcyc-alone-docker | cut -d: -f3)"
mkdir -p "$TRAJS" "$EVAL" "$LOGS" "$ROOT/cache"
log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" | tee -a "$LOGS/run.log"; }

harness_py() {
    docker run --rm --user "$(id -u):$(id -g)" --group-add "$DOCKER_GID" \
        -v /var/run/docker.sock:/var/run/docker.sock -v "$ROOT:$ROOT" \
        -v "$ROOT/cache:/cache" -v "$HOME/.docker/config.json:/tmp/.docker/config.json:ro" \
        -e HOME=/tmp -w "$ROOT/harness" swebench-pro-eval:local python "$@"
}
restore_images() {
    docker image inspect swebench-pro-eval:local >/dev/null 2>&1 || docker load -i "$IMAGES_TAR" >/dev/null
    docker image inspect swe-agent-pro-mantle:local >/dev/null 2>&1 || \
        docker build -f Dockerfile.sweagent-pro-mantle -t swe-agent-pro-mantle:local . >/dev/null 2>&1
}
free_gb() { df -BG --output=avail "$ROOT" | tail -1 | tr -dc '0-9'; }

COOKIE="$HOME/.midway/cookie"
age_h=$(( ($(date +%s) - $(stat -c %Y "$COOKIE")) / 3600 ))
log "midway cookie ${age_h}h old"
[ "$age_h" -ge 19 ] && { echo "ERROR: cookie about to expire; run mwinit" >&2; exit 1; }
../setup_bedrock.sh --rotate >/dev/null 2>&1 || log "WARNING: credential refresh failed"

log "=== $NAME: $START..$TOTAL, batches of $BATCH, $WORKERS workers (upstream scaffold) ==="
for (( start=START; start<TOTAL; start+=BATCH )); do
    end=$(( start + BATCH )); [ "$end" -gt "$TOTAL" ] && end=$TOTAL
    b=$(( start / BATCH + 1 ))
    ids_file="$EVAL/batch_${b}_ids.txt"; patches="$EVAL/batch_${b}_patches.json"
    restore_images
    log "--- batch $b: instances [$start:$end), $(free_gb)G free ---"
    [ "$(free_gb)" -lt "$MIN_FREE_GB" ] && { docker system prune -af >/dev/null; restore_images; }

    docker rm -f "sweagent-gpt54-b${b}" >/dev/null 2>&1
    log "batch $b: agent starting ($WORKERS workers)"
    docker run --rm --name "sweagent-gpt54-b${b}" --network host \
        --user "$(id -u):$(id -g)" --group-add "$DOCKER_GID" \
        -v /var/run/docker.sock:/var/run/docker.sock \
        -v "$ROOT:/work" -v "$ROOT/cache:/cache" -v "$HOME/.aws:/aws:ro" \
        -v "$HOME/.docker/config.json:/tmp/.docker/config.json:ro" \
        -e AWS_SHARED_CREDENTIALS_FILE=/aws/credentials -e AWS_REGION=us-east-2 \
        -e HOME=/tmp -e LITELLM_LOG=ERROR -e TOKEN_REFRESH_INTERVAL=120 \
        --entrypoint python swe-agent-pro-mantle:local \
        /usr/local/bin/sweagent_with_refresh.py run-batch \
            --config /work/configs/pro_sweagent_gpt54.yaml \
            --instances.slice="$start:$end" \
            --num_workers="$WORKERS" \
            --output_dir="/work/$NAME/trajs" \
        >> "$LOGS/agent_b${b}.log" 2>&1
    rc=$?; [ $rc -eq 0 ] || log "WARNING: batch $b agent rc=$rc"

    # SWE-agent writes per-instance .pred files, so the official gatherer works
    # directly (upstream mini-swe-agent needed a preds.json conversion instead).
    harness_py -c "
import yaml
ids = [i['instance_id'] for i in yaml.safe_load(open('$ROOT/data/instances.yaml'))][$start:$end]
open('$ids_file','w').write('\n'.join(ids) + '\n')
" >> "$LOGS/eval_b${b}.log" 2>&1

    harness_py helper_code/gather_patches.py --directory "$TRAJS" \
        --prefix "$PREFIX" --output "$patches" >> "$LOGS/eval_b${b}.log" 2>&1

    # Keep only this batch's instances: the gatherer collects every .pred on
    # disk, and the evaluator would then pull a ~2GB image for each ungraded one.
    harness_py -c "
import json
ids = {l.strip() for l in open('$ids_file') if l.strip()}
patches = json.load(open('$patches'))
kept = [p for p in patches if p['instance_id'] in ids]
json.dump(kept, open('$patches','w'))
print(f'batch-filtered patches: {len(kept)} of {len(patches)}')
" >> "$LOGS/eval_b${b}.log" 2>&1

    harness_py -c "
import os, yaml
ids = [l.strip() for l in open('$ids_file') if l.strip()]
inst = {i['instance_id']: i['image_name'] for i in yaml.safe_load(open('$ROOT/data/instances.yaml'))}
need = [inst[i] for i in ids if i in inst and not os.path.exists('$EVAL/'+i+'/${PREFIX}_output.json')]
open('$EVAL/batch_${b}_images.txt','w').write('\n'.join(need) + ('\n' if need else ''))
" >> "$LOGS/eval_b${b}.log" 2>&1
    if [ -s "$EVAL/batch_${b}_images.txt" ]; then
        log "batch $b: pre-pulling $(wc -l < "$EVAL/batch_${b}_images.txt") images"
        xargs -P 4 -n 1 docker pull < "$EVAL/batch_${b}_images.txt" >> "$LOGS/eval_b${b}.log" 2>&1
    fi

    log "batch $b: evaluating ($EVAL_WORKERS workers)"
    harness_py swe_bench_pro_eval.py \
        --raw_sample_path "$ROOT/data/swe_bench_pro_full.csv" --patch_path "$patches" \
        --output_dir "$EVAL" --scripts_dir run_scripts --num_workers "$EVAL_WORKERS" \
        --dockerhub_username jefzda --use_local_docker >> "$LOGS/eval_b${b}.log" 2>&1

    harness_py -c "
import json, os
bf='$EVAL/eval_results.json'; af='$EVAL/results_all.json'
if os.path.exists(bf):
    m = json.load(open(af)) if os.path.exists(af) else {}
    m.update(json.load(open(bf))); json.dump(m, open(af,'w'))
    print(f'cumulative: {sum(m.values())} resolved / {len(m)} graded')
" >> "$LOGS/eval_b${b}.log" 2>&1
    if [ -f "$EVAL/results_all.json" ]; then
        log "batch $b done: $(grep -o ': true' "$EVAL/results_all.json" | wc -l) resolved /"\
" $(grep -oE ': (true|false)' "$EVAL/results_all.json" | wc -l) graded (cumulative)"
    fi

    before=$(free_gb); docker system prune -af >/dev/null; restore_images
    log "pruned: ${before}G -> $(free_gb)G free"
done
log "=== $NAME sweep finished ==="
