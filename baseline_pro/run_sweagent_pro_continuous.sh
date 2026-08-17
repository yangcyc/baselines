#!/bin/bash
# SWE-agent + GPT-5.4 on all 731 SWE-bench Pro instances: one continuous agent
# pass, then grading.
#
# WHY NOT BATCHES (what this replaces)
# ------------------------------------
# The batched runners here interleave agent and grading 100 instances at a time,
# with `docker system prune -a` between batches to reclaim the ~2GB-per-instance
# images. That cost far more than it looked:
#
#   * a batch cannot finish until its SLOWEST instance does, so the tail runs
#     with most workers idle -- one batch spent its last stretch with 4 of 40
#     workers busy;
#   * the prune then guarantees every batch restarts cold, and 40 concurrent 2GB
#     pulls stall the start for ~12 minutes. Eight times over.
#
# configs/pro_sweagent_gpt54.yaml sets SWE-ReX's `remove_images: true`, which
# deletes each instance's image the moment its container stops. Disk is then
# bounded by however many instances are in flight (~40 x 2GB), not by a batch,
# so the agent phase needs no barrier and no prune at all: one pass, 731
# instances, workers always busy. Verified on three instances -- images went to
# zero and disk was fully reclaimed as they finished.
#
# The trade: grading has to re-pull each image, because it is no longer on disk.
# That is the point of the second phase below, which keeps the batching (and the
# prune) since grading genuinely does need the image resident.
#
#   ./run_sweagent_pro_continuous.sh              # agent pass, then grade
#   PHASE=agent ./run_sweagent_pro_continuous.sh  # agent pass only
#   PHASE=grade ./run_sweagent_pro_continuous.sh  # grade whatever is on disk
#
# Resumable: SWE-agent skips instances that already have a complete trajectory,
# and the evaluator skips instances that already have a test output json.
set -uo pipefail
cd "$(dirname "$0")"
ROOT="$(pwd -P)"

NAME="${NAME:-swe-agent__gpt-5.4}"
PREFIX="${PREFIX:-sweagpt54}"
CONFIG="${CONFIG:-/work/configs/pro_sweagent_gpt54.yaml}"
WORKERS="${WORKERS:-40}"
EVAL_WORKERS="${EVAL_WORKERS:-12}"
GRADE_BATCH="${GRADE_BATCH:-100}"
TOTAL="${TOTAL:-731}"
PHASE="${PHASE:-all}"
MIN_FREE_GB="${MIN_FREE_GB:-120}"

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
    docker image inspect swe-agent-pro-mantle:local >/dev/null 2>&1 \
        && docker image inspect swebench-pro-eval:local >/dev/null 2>&1 && return
    docker load -i "$IMAGES_TAR" >/dev/null
}
free_gb() { df -BG --output=avail "$ROOT" | tail -1 | tr -dc '0-9'; }

COOKIE="$HOME/.midway/cookie"
age_h=$(( ($(date +%s) - $(stat -c %Y "$COOKIE")) / 3600 ))
log "midway cookie ${age_h}h old"
[ "$age_h" -ge 19 ] && { echo "ERROR: cookie about to expire; run mwinit" >&2; exit 1; }
../setup_bedrock.sh --rotate >/dev/null 2>&1 || log "WARNING: credential refresh failed"
restore_images

# ---------------------------------------------------------------- agent phase
if [ "$PHASE" = "all" ] || [ "$PHASE" = "agent" ]; then
    log "=== $NAME: agent pass over $TOTAL instances, $WORKERS workers, no batching ==="
    docker rm -f "sweagent-${PREFIX}" >/dev/null 2>&1
    docker run --rm --name "sweagent-${PREFIX}" --network host \
        --user "$(id -u):$(id -g)" --group-add "$DOCKER_GID" \
        -v /var/run/docker.sock:/var/run/docker.sock \
        -v "$ROOT:/work" -v "$ROOT/cache:/cache" -v "$HOME/.aws:/aws:ro" \
        -v "$HOME/.docker/config.json:/tmp/.docker/config.json:ro" \
        -e AWS_SHARED_CREDENTIALS_FILE=/aws/credentials -e AWS_REGION=us-east-2 \
        -e HOME=/tmp -e LITELLM_LOG=ERROR -e TOKEN_REFRESH_INTERVAL=120 \
        --entrypoint python swe-agent-pro-mantle:local \
        /usr/local/bin/sweagent_with_refresh.py run-batch \
            --config "$CONFIG" \
            --instances.slice="0:$TOTAL" \
            --num_workers="$WORKERS" \
            --output_dir="/work/$NAME/trajs" \
        >> "$LOGS/agent.log" 2>&1
    rc=$?
    [ $rc -eq 0 ] || log "WARNING: agent pass exited rc=$rc (see $LOGS/agent.log)"
    log "agent pass done: $(ls "$TRAJS"/*/*.pred 2>/dev/null | wc -l) patches, $(free_gb)G free"
fi

# ---------------------------------------------------------------- grade phase
# Still batched, and still pruning: grading runs the instance's own image, so it
# has to pull each one back. Bounding a pass to GRADE_BATCH instances keeps peak
# disk at roughly that many images.
if [ "$PHASE" = "all" ] || [ "$PHASE" = "grade" ]; then
    for (( start=0; start<TOTAL; start+=GRADE_BATCH )); do
        end=$(( start + GRADE_BATCH )); [ "$end" -gt "$TOTAL" ] && end=$TOTAL
        b=$(( start / GRADE_BATCH + 1 ))
        ids_file="$EVAL/grade_${b}_ids.txt"; patches="$EVAL/grade_${b}_patches.json"
        restore_images
        log "--- grading [$start:$end), $(free_gb)G free ---"

        harness_py -c "
import yaml
ids = [i['instance_id'] for i in yaml.safe_load(open('$ROOT/data/instances.yaml'))][$start:$end]
open('$ids_file','w').write('\n'.join(ids) + '\n')
" >> "$LOGS/eval_${b}.log" 2>&1

        harness_py helper_code/gather_patches.py --directory "$TRAJS" \
            --prefix "$PREFIX" --output "$patches" >> "$LOGS/eval_${b}.log" 2>&1

        harness_py -c "
import json
ids = {l.strip() for l in open('$ids_file') if l.strip()}
patches = json.load(open('$patches'))
kept = [p for p in patches if p['instance_id'] in ids]
json.dump(kept, open('$patches','w'))
print(f'grading {len(kept)} of {len(patches)} patches on disk')
" >> "$LOGS/eval_${b}.log" 2>&1

        # Pre-pull with the CLI: the evaluator's docker client uses the SDK's 60s
        # default timeout, and a cold 2GB pull never finishes inside it -- the
        # instance then yields no test output and is scored unresolved without
        # having run.
        harness_py -c "
import os, yaml
ids = [l.strip() for l in open('$ids_file') if l.strip()]
inst = {i['instance_id']: i['image_name'] for i in yaml.safe_load(open('$ROOT/data/instances.yaml'))}
need = [inst[i] for i in ids if i in inst and not os.path.exists('$EVAL/'+i+'/${PREFIX}_output.json')]
open('$EVAL/grade_${b}_images.txt','w').write('\n'.join(need) + ('\n' if need else ''))
" >> "$LOGS/eval_${b}.log" 2>&1
        if [ -s "$EVAL/grade_${b}_images.txt" ]; then
            log "pre-pulling $(wc -l < "$EVAL/grade_${b}_images.txt") images"
            xargs -P 4 -n 1 docker pull < "$EVAL/grade_${b}_images.txt" >> "$LOGS/eval_${b}.log" 2>&1
        fi

        harness_py swe_bench_pro_eval.py \
            --raw_sample_path "$ROOT/data/swe_bench_pro_full.csv" --patch_path "$patches" \
            --output_dir "$EVAL" --scripts_dir run_scripts --num_workers "$EVAL_WORKERS" \
            --dockerhub_username jefzda --use_local_docker >> "$LOGS/eval_${b}.log" 2>&1

        harness_py -c "
import json, os
bf='$EVAL/eval_results.json'; af='$EVAL/results_all.json'
if os.path.exists(bf):
    m = json.load(open(af)) if os.path.exists(af) else {}
    m.update(json.load(open(bf))); json.dump(m, open(af,'w'))
    print(f'cumulative: {sum(m.values())} resolved / {len(m)} graded')
" >> "$LOGS/eval_${b}.log" 2>&1
        if [ -f "$EVAL/results_all.json" ]; then
            log "graded [$start:$end): $(grep -o ': true' "$EVAL/results_all.json" | wc -l) resolved /"\
" $(grep -oE ': (true|false)' "$EVAL/results_all.json" | wc -l) total"
        fi

        before=$(free_gb); docker system prune -af >/dev/null; restore_images
        log "pruned: ${before}G -> $(free_gb)G free"
    done
fi
log "=== $NAME done ==="
