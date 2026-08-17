"""Run mini-extra with a live-rotating Bedrock bearer token.

Copied verbatim from ../swebench/run_with_refresh.py, which was written for the
earlier mini-swe-agent sweeps, with one change: Scale's fork exposes the CLI at
`minisweagent.run.mini_extra` rather than `minisweagent.run.utilities.mini_extra`.
Used only for the Mantle-hosted models (GPT-5.x, Qwen); the Bedrock Opus run
needs no refresher because litellm re-reads ~/.aws per call via aws_profile_name.

WHY THIS EXISTS
---------------
A full SWE-bench Verified sweep runs for hours. The bearer token is signed with
STS credentials that expire long before the token's nominal 12h, so a token
injected once at `docker run` time goes dead mid-batch and every worker starts
failing auth.

The host cannot help us here: refreshing the STS credentials needs `ada` +
a midway cookie, neither of which exists in this container. But the host cron
(*/10) already keeps ~/.aws/credentials fresh, and we mount that read-only.
So we re-mint the *bearer token* in here from those always-fresh credentials.

This works because litellm resolves OPENAI_API_KEY from the environment on
every call (verified empirically), so mutating os.environ in a daemon thread
rotates the key for in-flight workers without restarting anything.

Must run in the SAME process as the agent: mini-extra parallelises with
threads, so os.environ is shared. Hence we import and call main() rather than
spawning a subprocess, which would only get a frozen copy of the environment.
"""

import os
import sys
import threading
import time

from aws_bedrock_token_generator import provide_token

REGION = os.environ.get("AWS_REGION", "us-east-2")
# Well inside the STS credential lifetime, so a mint never signs a dead token.
INTERVAL = float(os.environ.get("TOKEN_REFRESH_INTERVAL", "120"))
# Measured against the Mantle endpoint: a bearer token is still good at 8
# minutes and dead by 12, so it lives ~10. Minting every 2 minutes leaves ample
# margin even if the thread is delayed under load.
MIN_TOKEN_LEN = int(os.environ.get("MIN_TOKEN_LEN", "1200"))
MINT_TIMEOUT = float(os.environ.get("MINT_TIMEOUT", "60"))


def _mint(quiet: bool = True) -> bool:
    # Every mint is logged, not just the first. A silent refresher is
    # indistinguishable from a dead one, and that ambiguity cost hours of
    # diagnosis when instances started failing with expired tokens ~28 minutes
    # into a sweep: without per-mint lines there was no way to tell whether the
    # thread had stopped or the tokens themselves were bad.
    try:
        token = provide_token(region=REGION)
        # A mint from EXPIRED credentials does not raise -- it returns a
        # plausible-looking token that 403s (measured: ~496 chars against ~1800
        # for a good one). That silent failure is what killed a Qwen sweep: for
        # the hour the midway cookie was dead, this thread minted a dead token
        # every few minutes, logged nothing, and every instance that made a call
        # in that window was terminated, because mini-swe-agent's retry policy
        # explicitly excludes AuthenticationError. So refuse to install a token
        # that is obviously short, and say so loudly.
        if len(token) < MIN_TOKEN_LEN:
            print(f"[token] {time.strftime('%H:%M:%S')} REFUSING short token "
                  f"(len={len(token)} < {MIN_TOKEN_LEN}) -- credentials are probably "
                  f"expired; run mwinit. Keeping the previous token.",
                  file=sys.stderr, flush=True)
            return False
        os.environ["OPENAI_API_KEY"] = token
        print(f"[token] {time.strftime('%H:%M:%S')} minted for {REGION} "
              f"len={len(token)} tail={token[-8:]}", flush=True)
        return True
    except Exception as e:
        # Never raise: an existing token is probably still valid, and killing a
        # multi-hour sweep over one transient mint failure is far worse.
        print(f"[token] refresh FAILED ({type(e).__name__}: {e}) - keeping current token",
              file=sys.stderr, flush=True)
        return False


def _loop():
    # Each mint runs in its own short-lived thread and is only waited on for
    # MINT_TIMEOUT. provide_token() makes a network call with no timeout of its
    # own, and when one hung, this loop stopped minting entirely: the last token
    # aged past its ~10 minute lifetime and every in-flight instance was then
    # killed by an auth error. Observed directly -- mints every 4 minutes like
    # clockwork, then nothing for 12 minutes while instances died. A hung mint
    # must not be able to stop the ones after it.
    while True:
        time.sleep(INTERVAL)
        t = threading.Thread(target=_mint, daemon=True)
        t.start()
        t.join(MINT_TIMEOUT)
        if t.is_alive():
            print(f"[token] {time.strftime('%H:%M:%S')} mint still running after "
                  f"{MINT_TIMEOUT}s; continuing (next cycle will retry)",
                  file=sys.stderr, flush=True)


def _make_auth_errors_retryable() -> None:
    """Let mini-swe-agent retry a transient AuthenticationError instead of dying.

    This is the same fix ../swebench/sweagent_with_refresh.py applies to
    SWE-agent, for the same endpoint behaviour: Mantle rejects a small fraction
    of perfectly good bearer tokens with "security token ... is expired" -- about
    two calls in a few hundred. It is not a token-lifetime problem; a minted
    token probes fine for 8+ minutes and a fresh one probes fine immediately.

    What turns those blips into lost work is litellm_model.py, which lists
    AuthenticationError among the exceptions tenacity must NOT retry. Every other
    model failure gets several attempts with backoff; an auth blip gets zero, so
    one unlucky call ends an instance that may have been running for half an
    hour. On the SWE-bench Pro Qwen sweep that killed instances after 60+
    successful calls, with failures and successes interleaved minute by minute.

    mini applies its retry decorator at class-definition time, so tenacity's
    predicate is patched here BEFORE minisweagent is imported below. Only
    AuthenticationError is made retryable; litellm.exceptions.APIError is the
    base class of most genuinely fatal errors and is left alone.
    """
    import litellm
    import tenacity

    _orig = tenacity.retry_if_not_exception_type

    def _patched(exception_types=Exception):
        if isinstance(exception_types, tuple):
            exception_types = tuple(
                t for t in exception_types if t is not litellm.exceptions.AuthenticationError
            )
        return _orig(exception_types)

    tenacity.retry_if_not_exception_type = _patched
    print("[patch] AuthenticationError is now retryable", flush=True)


if not _mint(quiet=False):
    print("[token] could not mint an initial token; is ~/.aws mounted?", file=sys.stderr)
    sys.exit(1)

threading.Thread(target=_loop, daemon=True).start()

_make_auth_errors_retryable()

from minisweagent.run.mini_extra import main  # noqa: E402

sys.argv[0] = "mini-extra"
sys.exit(main())
