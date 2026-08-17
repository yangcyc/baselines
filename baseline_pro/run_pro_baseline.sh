#!/bin/bash
# SWE-bench Pro baseline sweep: one agent/model, 731 instances, batch at a time.
#
# Every step is the upstream tool, run unmodified:
#   agent      mini-swe-agent `mini-extra run-batch` (AGENT=mini, the default) or
#              SWE-agent `run-batch` (AGENT=swe-agent)
#   gather     harness/helper_code/gather_patches.py
#   evaluate   harness/swe_bench_pro_eval.py --use_local_docker
# This script only sequences them and manages disk between batches.
#
# Per batch of $BATCH instances:
#   1. run the agent on that slice ($WORKERS instances in flight)
#   2. gather the .pred files into a patches json
#   3. evaluate them, BEFORE the prune -- agent and evaluator use the same sweap
#      image per instance, so grading now is a cache hit; grading after the prune
#      would re-pull ~2GB per instance
#   4. docker system prune -a, then reload the two harness images the prune took
#
# The prune is what makes batching necessary at all: sweap images are ~2GB each
# and nothing removes them, so an unbatched sweep runs the box out of disk around
# instance 150 and the failures read as agent errors.
#
# Layout, per agent_model:
#   baseline_pro/<NAME>/trajs/<instance_id>/{...traj,...pred,...}
#   baseline_pro/<NAME>/eval/<instance_id>/{<prefix>_output.json,<prefix>_stdout.log,...}
#   baseline_pro/<NAME>/eval/eval_results.json   instance_id -> resolved bool
#   baseline_pro/<NAME>/logs/{agent_b*.log,eval_b*.log}
#
# Resumable: SWE-agent skips instances that already have a trajectory, and
# swe_bench_pro_eval.py skips instances that already have an output json, so
# re-running continues the sweep instead of redoing it.
set -uo pipefail
cd "$(dirname "$0")"
ROOT="$(pwd -P)"

AGENT="${AGENT:-mini}"          # mini | swe-agent
NAME="${NAME:-mini-swe-agent__opus-4.6}"
PREFIX="${PREFIX:-opus46}"
CONFIG="${CONFIG:-/work/configs/pro_mini.yaml}"
BATCH="${BATCH:-100}"
WORKERS="${WORKERS:-15}"
EVAL_WORKERS="${EVAL_WORKERS:-15}"
TOTAL="${TOTAL:-731}"
START="${START:-0}"
MIN_FREE_GB="${MIN_FREE_GB:-120}"
AWS_REGION_ARG="${AWS_REGION_ARG:-us-east-1}"
# Mantle-hosted models (GPT-5.x, Qwen) authenticate with a bearer token that is
# signed with STS credentials living ~25 minutes, so it has to be re-minted
# inside the running agent process. TOKEN_REFRESH=1 swaps the entrypoint for
# mini_token_refresh.py, which rotates OPENAI_API_KEY on a timer and then hands
# off to the same mini-extra CLI. The Bedrock Opus run does not need it: litellm
# re-reads ~/.aws per call via aws_profile_name.
TOKEN_REFRESH="${TOKEN_REFRESH:-0}"
DOCKERHUB_USER="${DOCKERHUB_USER:-jefzda}"

OUT="$ROOT/$NAME"
TRAJS="$OUT/trajs"
EVAL="$OUT/eval"
LOGS="$OUT/logs"
IMAGES_TAR="$ROOT/cache/harness_images.tar"
DOCKER_GID="$(getent group yangcyc-alone-docker | cut -d: -f3)"

mkdir -p "$TRAJS" "$EVAL" "$LOGS" "$ROOT/cache"
log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" | tee -a "$LOGS/run.log"; }

# Runs one of the harness's own python scripts. $ROOT is mounted at its own
# absolute path (see Dockerfile.proeval) and the working directory is the
# harness root, which swe_bench_pro_eval.py requires: it reads
# dockerfiles/{base,instance}_dockerfile/<id>/Dockerfile by relative path.
harness_py() {
    docker run --rm \
        --user "$(id -u):$(id -g)" \
        --group-add "$DOCKER_GID" \
        -v /var/run/docker.sock:/var/run/docker.sock \
        -v "$ROOT:$ROOT" \
        -v "$ROOT/cache:/cache" \
        -v "$HOME/.docker/config.json:/tmp/.docker/config.json:ro" \
        -e HOME=/tmp \
        -w "$ROOT/harness" \
        swebench-pro-eval:local python "$@"
}

# ---------------------------------------------------------------- preflight
COOKIE="$HOME/.midway/cookie"
age_h=$(( ($(date +%s) - $(stat -c %Y "$COOKIE")) / 3600 ))
log "midway cookie ${age_h}h old (~$((20 - age_h))h left)"
if [ "$age_h" -ge 19 ]; then
    echo "ERROR: midway cookie about to expire. Run: mwinit" >&2
    exit 1
fi
# A cron re-mints ~/.aws/credentials every 10 minutes, which is what keeps a
# multi-hour batch authenticated against bedrock-runtime; this is belt and
# braces before the sweep starts.
../setup_bedrock.sh --rotate >/dev/null 2>&1 || log "WARNING: credential refresh failed"

# The two harness images are stashed so they can be reloaded after each prune
# rather than rebuilt (a rebuild re-downloads the base image and every dep).
if [ ! -f "$IMAGES_TAR" ]; then
    log "stashing harness images to $IMAGES_TAR"
    docker save -o "$IMAGES_TAR" mini-swe-agent:local swe-agent-pro:local swebench-pro-eval:local || {
        echo "ERROR: could not save harness images; are they built?" >&2; exit 1; }
fi
restore_harness_images() {
    docker image inspect mini-swe-agent:local >/dev/null 2>&1 \
        && docker image inspect swebench-pro-eval:local >/dev/null 2>&1 && return
    log "restoring harness images from tar"
    docker load -i "$IMAGES_TAR" >/dev/null
}

free_gb() { df -BG --output=avail "$ROOT" | tail -1 | tr -dc '0-9'; }

log "=== $NAME: instances $START..$TOTAL, batches of $BATCH, $WORKERS agent workers, $EVAL_WORKERS eval workers ==="

# ---------------------------------------------------------------- batch loop
for (( start=START; start<TOTAL; start+=BATCH )); do
    end=$(( start + BATCH )); [ "$end" -gt "$TOTAL" ] && end=$TOTAL
    b=$(( start / BATCH + 1 ))
    agent="pro-agent-${PREFIX}-b${b}"
    patches="$EVAL/batch_${b}_patches.json"
    ids_file="$EVAL/batch_${b}_ids.txt"

    restore_harness_images
    docker rm -f "$agent" >/dev/null 2>&1

    # The batch's instance ids, used to bound the eval pass below.
    harness_py -c "
import json
ids = [i['instance_id'] for i in __import__('yaml').safe_load(open('$ROOT/data/instances.yaml'))][$start:$end]
open('$ids_file', 'w').write('\\n'.join(ids) + '\\n')
" >/dev/null 2>&1

    log "--- batch $b: instances [$start:$end), $(free_gb)G free ---"
    if [ "$(free_gb)" -lt "$MIN_FREE_GB" ]; then
        log "only $(free_gb)G free (<${MIN_FREE_GB}G): pruning before starting"
        docker system prune -af >/dev/null
        restore_harness_images
        log "after prune: $(free_gb)G free"
    fi

    # ---- 1. agent ----
    # Both scaffolds drive the instance containers as siblings on the host
    # through the mounted docker socket, so the agent container needs the socket
    # and the docker group. --network host matters only for SWE-agent: SWE-ReX
    # publishes each instance container's runtime port into the HOST network
    # namespace and then polls http://localhost:<port>. mini-swe-agent uses
    # `docker exec` and needs no network path to the instance at all.
    log "batch $b: agent starting ($AGENT, $WORKERS workers)"
    if [ "$AGENT" = "mini" ]; then
        agent_image=mini-swe-agent:local
        if [ "$TOKEN_REFRESH" = "1" ]; then
            agent_entry=(--entrypoint python "$agent_image"
                /usr/local/bin/mini_token_refresh.py run-batch)
        else
            agent_entry=(--entrypoint mini-extra "$agent_image" run-batch)
        fi
        agent_entry+=(
            --config "$CONFIG"
            --source file
            --instances-path /work/data/instances.yaml
            --no-shuffle
            --slice "$start:$end"
            --workers "$WORKERS"
            --output "/work/$NAME/trajs")
    else
        agent_image=swe-agent-pro:local
        agent_entry=(--entrypoint sweagent "$agent_image" run-batch
            --config "$CONFIG"
            --instances.slice="$start:$end"
            --num_workers="$WORKERS"
            --output_dir="/work/$NAME/trajs")
    fi
    docker run --rm --name "$agent" \
        --network host \
        --user "$(id -u):$(id -g)" \
        --group-add "$DOCKER_GID" \
        -v /var/run/docker.sock:/var/run/docker.sock \
        -v "$ROOT:/work" \
        -v "$ROOT/cache:/cache" \
        -v "$HOME/.aws:/aws:ro" \
        -v "$HOME/.docker/config.json:/tmp/.docker/config.json:ro" \
        -e AWS_SHARED_CREDENTIALS_FILE=/aws/credentials \
        -e AWS_REGION="$AWS_REGION_ARG" \
        -e HOME=/tmp \
        -e LITELLM_LOG=ERROR \
        -e MSWEA_COST_TRACKING="${MSWEA_COST_TRACKING:-}" \
        -e TOKEN_REFRESH_INTERVAL="${TOKEN_REFRESH_INTERVAL:-120}" \
        "${agent_entry[@]}" \
        >> "$LOGS/agent_b${b}.log" 2>&1
    rc=$?
    [ $rc -eq 0 ] || log "WARNING: batch $b agent exited rc=$rc (see $LOGS/agent_b${b}.log)"
    log "batch $b: agent done, $(ls "$TRAJS" | grep -c '^instance_') trajectories on disk"

    # ---- 2. gather predictions (official helper) ----
    # Gathers every .pred under trajs/, i.e. earlier batches too. That is
    # harmless: the evaluator skips any instance that already has an output json.
    harness_py helper_code/gather_patches.py \
        --directory "$TRAJS" \
        --prefix "$PREFIX" \
        --output "$patches" \
        >> "$LOGS/eval_b${b}.log" 2>&1

    # Keep only THIS batch's instances. gather_patches.py collects every .pred
    # under trajs/, and the evaluator pulls a ~2GB image for each one it has not
    # already graded -- so by batch 8 an eval pass was reaching back for images
    # from every earlier batch and filled the disk, which silently turned 206
    # instances into "unresolved" with no test output at all. Bounding each pass
    # to its own slice keeps peak disk at roughly one batch of images.
    harness_py -c "
import json, sys
ids = {l.strip() for l in open('$ids_file') if l.strip()}
patches = json.load(open('$patches'))
kept = [p for p in patches if p['instance_id'] in ids]
json.dump(kept, open('$patches', 'w'))
print(f'batch-filtered patches: {len(kept)} of {len(patches)}')
" >> "$LOGS/eval_b${b}.log" 2>&1

    # ---- 2.5 pre-pull the images this batch still needs ----
    # swe_bench_pro_eval.py's local-docker path builds its docker SDK client with
    # the library default 60s timeout and then calls client.images.pull(). A cold
    # ~2GB sweap image does not finish in 60s, so the pull raises ReadTimeout, the
    # instance produces no output.json, and it is recorded as unresolved with no
    # test ever run. During a normal batch the agent has already pulled each image
    # so this never showed up; it only bites when re-grading after a prune, which
    # is exactly what silently failed 10 of 11 re-tests in the first regrade pass.
    # Pulling with the CLI first has no such timeout and leaves the harness's own
    # pull as a fast manifest check. Already-present images are a no-op.
    harness_py -c "
import os, yaml
ids = [l.strip() for l in open('$ids_file') if l.strip()]
inst = {i['instance_id']: i['image_name'] for i in yaml.safe_load(open('$ROOT/data/instances.yaml'))}
need = [inst[i] for i in ids
        if i in inst and not os.path.exists('$EVAL/' + i + '/${PREFIX}_output.json')]
open('$EVAL/batch_${b}_images.txt', 'w').write('\\n'.join(need) + ('\\n' if need else ''))
print(f'images to pre-pull: {len(need)}')
" >> "$LOGS/eval_b${b}.log" 2>&1
    if [ -s "$EVAL/batch_${b}_images.txt" ]; then
        log "batch $b: pre-pulling $(wc -l < "$EVAL/batch_${b}_images.txt") images"
        xargs -P 4 -n 1 docker pull < "$EVAL/batch_${b}_images.txt" \
            >> "$LOGS/eval_b${b}.log" 2>&1
    fi

    # ---- 3. evaluate (official harness, local docker) ----
    log "batch $b: evaluating ($EVAL_WORKERS workers)"
    harness_py swe_bench_pro_eval.py \
        --raw_sample_path "$ROOT/data/swe_bench_pro_full.csv" \
        --patch_path "$patches" \
        --output_dir "$EVAL" \
        --scripts_dir run_scripts \
        --num_workers "$EVAL_WORKERS" \
        --dockerhub_username "$DOCKERHUB_USER" \
        --use_local_docker \
        >> "$LOGS/eval_b${b}.log" 2>&1
    erc=$?
    [ $erc -eq 0 ] || log "WARNING: batch $b eval exited rc=$erc (see $LOGS/eval_b${b}.log)"

    # swe_bench_pro_eval.py writes eval_results.json for exactly the patches it
    # was handed, so with per-batch filtering each pass would otherwise clobber
    # the previous batches' verdicts. Merge into a cumulative file instead. The
    # per-instance <prefix>_output.json files remain the source of truth either
    # way -- results_all.json can be rebuilt from them at any time.
    harness_py -c "
import json, os
batch_f = '$EVAL/eval_results.json'
all_f   = '$EVAL/results_all.json'
if os.path.exists(batch_f):
    merged = json.load(open(all_f)) if os.path.exists(all_f) else {}
    merged.update(json.load(open(batch_f)))
    json.dump(merged, open(all_f, 'w'))
    print(f'cumulative: {sum(merged.values())} resolved / {len(merged)} graded')
" >> "$LOGS/eval_b${b}.log" 2>&1
    if [ -f "$EVAL/results_all.json" ]; then
        res=$(grep -o ': true' "$EVAL/results_all.json" | wc -l)
        tot=$(grep -oE ': (true|false)' "$EVAL/results_all.json" | wc -l)
        log "batch $b done: $res resolved / $tot graded (cumulative)"
    fi

    # ---- 4. reclaim disk for the next batch ----
    before=$(free_gb)
    docker system prune -af >/dev/null
    restore_harness_images
    log "pruned: ${before}G -> $(free_gb)G free"
done

log "=== sweep finished; see $EVAL/eval_results.json ==="
