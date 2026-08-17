"""Run SWE-agent with a live-rotating Bedrock Mantle bearer token.

Same problem and same fix as run_with_refresh.py (mini-swe-agent), but for the
full SWE-agent harness. See that file for the full rationale; the short version:
the bearer token is signed with STS credentials that die long before a 500-
instance sweep finishes, so a token injected once at `docker run` time goes dead
mid-batch. We re-mint it in-process from ~/.aws (kept fresh by host cron).

Two things make the in-process rotation actually reach the workers:

  1. run_batch parallelises with a ThreadPoolExecutor (run_batch.py:276), so all
     workers share this process's os.environ.
  2. SWE-agent resolves `api_key: $OPENAI_API_KEY` through
     GenericAPIModelConfig.choose_api_key() on *every* litellm.completion call
     (models.py:728 -> :164), not once at startup. So mutating os.environ
     rotates the key for in-flight instances with nothing to restart.

Must therefore run in the SAME process as the agent -- hence importing and
calling main() rather than spawning `sweagent` as a subprocess, which would
only inherit a frozen copy of the environment.
"""

import os
import sys
import threading
import time

from aws_bedrock_token_generator import provide_token

# Mantle serves Qwen from us-east-2. Note this differs from the Anthropic runs,
# which go through classic bedrock-runtime in us-east-1.
REGION = os.environ.get("AWS_REGION", "us-east-2")
INTERVAL = float(os.environ.get("TOKEN_REFRESH_INTERVAL", "240"))


def _mint(quiet: bool = True) -> bool:
    try:
        os.environ["OPENAI_API_KEY"] = provide_token(region=REGION)
        if not quiet:
            print(f"[token] minted for {REGION}", flush=True)
        return True
    except Exception as e:
        # Never raise: the existing token is probably still valid, and killing a
        # multi-hour sweep over one transient mint failure is far worse.
        print(
            f"[token] refresh FAILED ({type(e).__name__}: {e}) - keeping current token",
            file=sys.stderr,
            flush=True,
        )
        return False


def _make_auth_errors_retryable() -> None:
    """Let SWE-agent retry a transient AuthenticationError instead of dying on it.

    Mantle rejects a small fraction of perfectly good bearer tokens with
    "security token ... is expired" -- measured at roughly two calls per few
    hundred. It is not a token-lifetime problem: a minted token probes OK
    continuously for 8+ minutes, and freshly minted ones probe OK immediately,
    so there is nothing to fix on our side of the wire.

    The damage came from models.py:813, which lists AuthenticationError among the
    exceptions tenacity must NOT retry. Every other LM failure gets 20 attempts
    with exponential backoff; an auth blip got zero, so one unlucky call killed
    the instance (exit_error, empty patch) or truncated it into a partial
    autosubmit. In the first 30 minutes of the 10-worker run that hit 12 distinct
    instances -- about half of everything that finished.

    Patching here rather than in sweagent_src keeps the vendored tree matching
    upstream and keeps this workaround scoped to the Mantle runs; the Anthropic
    runs, which never see these blips, are untouched. Only AuthenticationError is
    made retryable -- litellm.exceptions.APIError is the base class of most
    fatal errors and is deliberately left alone.
    """
    import litellm

    from sweagent.agent import models as _models

    _orig = _models.retry_if_not_exception_type

    def _patched(exception_types):
        kept = tuple(t for t in exception_types if t is not litellm.exceptions.AuthenticationError)
        return _orig(kept)

    _models.retry_if_not_exception_type = _patched
    print("[patch] AuthenticationError is now retryable", flush=True)


def _loop():
    while True:
        time.sleep(INTERVAL)
        _mint()


if not _mint(quiet=False):
    print("[token] could not mint an initial token; is ~/.aws mounted?", file=sys.stderr)
    sys.exit(1)

threading.Thread(target=_loop, daemon=True).start()
_make_auth_errors_retryable()

from sweagent.run.run import main  # noqa: E402

sys.argv[0] = "sweagent"
sys.exit(main(sys.argv[1:]))
