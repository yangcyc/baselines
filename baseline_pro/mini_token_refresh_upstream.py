"""Run mini-extra with a live-rotating Bedrock bearer token.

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
INTERVAL = float(os.environ.get("TOKEN_REFRESH_INTERVAL", "240"))


def _mint(quiet: bool = True) -> bool:
    try:
        os.environ["OPENAI_API_KEY"] = provide_token(region=REGION)
        if not quiet:
            print(f"[token] minted for {REGION}", flush=True)
        return True
    except Exception as e:
        # Never raise: an existing token is probably still valid, and killing a
        # multi-hour sweep over one transient mint failure is far worse.
        print(f"[token] refresh FAILED ({type(e).__name__}: {e}) - keeping current token",
              file=sys.stderr, flush=True)
        return False


def _loop():
    while True:
        time.sleep(INTERVAL)
        _mint()


if not _mint(quiet=False):
    print("[token] could not mint an initial token; is ~/.aws mounted?", file=sys.stderr)
    sys.exit(1)

threading.Thread(target=_loop, daemon=True).start()

from minisweagent.run.utilities.mini_extra import main  # noqa: E402

sys.argv[0] = "mini-extra"
sys.exit(main())
