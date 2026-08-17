#!/bin/bash
# Idempotent bootstrap for Bedrock bearer-token rotation.
#
# Safe to re-run: each step is skipped if already done. The one thing this
# CANNOT do is `mwinit` — it needs a physical security-key touch, and every
# step below fails without a live cookie, so we check it first and stop
# loudly rather than emit confusing `ada` errors downstream.
#
#   ./setup_bedrock.sh            # bootstrap + rotate .env
#   ./setup_bedrock.sh --rotate   # rotate only (what cron should call)

set -euo pipefail

ENV_FILE="${ENV_FILE:-$(cd "$(dirname "$0")" && pwd)/.env}"
COOKIE="$HOME/.midway/cookie"
MAX_COOKIE_AGE=$((19 * 3600))   # cookies last ~20h; warn before the edge

export PATH="$HOME/.toolbox/bin:$PATH"

# ----------------------------------------------------------------- preconditions
if [ ! -f "$COOKIE" ]; then
    echo "ERROR: no midway cookie at $COOKIE" >&2
    echo "  Run: mwinit" >&2
    exit 1
fi

age=$(( $(date +%s) - $(stat -c %Y "$COOKIE") ))
if [ "$age" -gt "$MAX_COOKIE_AGE" ]; then
    echo "ERROR: midway cookie is $((age / 3600))h old and has likely expired" >&2
    echo "  Run: mwinit" >&2
    exit 1
fi

if [ "${1:-}" != "--rotate" ]; then
    # ------------------------------------------------------------- install ada
    if ! [ -e "$HOME/.toolbox/bin/ada" ]; then
        echo "[setup] installing ada"
        toolbox install ada
    else
        echo "[setup] ada already installed"
    fi

    # ------------------------------------------------- install token generator
    if ! python3 -c "import aws_bedrock_token_generator" 2>/dev/null; then
        echo "[setup] installing aws-bedrock-token-generator"
        # Pulls botocore 1.33.13 — the last release that supports this box's python3.7
        python3 -m pip install --user --quiet aws-bedrock-token-generator
    else
        echo "[setup] aws-bedrock-token-generator already installed"
    fi
fi

# ----------------------------------------------------------------- credentials
# bedrock_token.py calls `ada` itself under its file lock, but doing it here too
# means a bad credential fails with ada's own error instead of a mint traceback.
echo "[setup] refreshing STS credentials"
ada credentials update \
    --account "${ADA_ACCOUNT:-291956029515}" \
    --role "${ADA_ROLE:-Bedrock}" \
    --provider "${ADA_PROVIDER:-isengard}" \
    --once

# ----------------------------------------------------------------- mint
echo "[setup] rotating token in $ENV_FILE"
python3 "$(dirname "$0")/bedrock_token.py" env --env-file "$ENV_FILE"

echo "[setup] done"
