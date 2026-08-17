"""Self-contained AWS Bedrock bearer-token rotation. Drop this ONE file into any project.

WHY THIS EXISTS
---------------
`AWS_BEARER_TOKEN_BEDROCK` is short-lived. Worse, the *underlying* STS credentials expire long
before the token's nominal lifetime, and the token generator will happily sign a DEAD token from
expired credentials — you get a token-shaped string that 403s. Long batches then die mid-run with
auth errors that look like throttling or a bad key.

So rotation is two steps, in this order, every time:
    1. refresh the STS credentials  (`ada credentials update ...`)
    2. mint a fresh bearer token    (`aws_bedrock_token_generator.provide_token`)

Both steps run under ONE cross-process file lock. That matters: when N worker processes start at
once, an `ada` credential write concurrent with another process's mint corrupts the mint and the
whole fleet auth-fails at startup. One lock across both steps removes the race.

INSTALL
-------
    pip install aws-bedrock-token-generator

Once per login session (Amazon-internal auth; skip if you use SSO/instance roles — see PORTING):
    mwinit

USAGE — pick whichever fits
---------------------------
A) In-process, for a long-running job (RECOMMENDED for batch runs):

       from bedrock_token import refresh_bedrock_token, start_background_refresher
       refresh_bedrock_token()          # mint before the first API call
       start_background_refresher()     # daemon thread keeps it fresh for the whole run

   This is what a multi-hour agent batch needs: the token stays valid across the entire run
   without touching any file.

B) Rotate the token inside a .env file, so every NEWLY spawned process picks it up:

       python bedrock_token.py env                    # rotate once
       python bedrock_token.py env --env-file ../.env # explicit path

   Use this when subprocesses source .env themselves and you cannot inject env vars.

C) One-off / smoke test:

       python bedrock_token.py once                   # mint and print status (no secret printed)

D) Standalone daemon, rotating a .env on a schedule:

       python bedrock_token.py daemon --interval 900  # every 15 min until killed

CONFIGURATION (all via environment variables, no code edits needed)
-------------------------------------------------------------------
    AWS_REGION / AWS_DEFAULT_REGION   region to mint for        (default us-east-2)
    ADA_ACCOUNT                       account id to assume      (default below)
    ADA_ROLE                          role name                 (default "Bedrock")
    ADA_PROVIDER                      credential provider       (default "isengard")
    ADA_REFRESH_INTERVAL              seconds between ada calls (default 480 = 8 min)

WHY 8 MINUTES: the STS creds for this role expire in ~25 min. Refreshing well inside that window
means an in-process mint never signs a near-dead token. Do not raise it past ~15 min.

WHY 4 MINUTES for the background thread: it must be shorter than ADA_REFRESH_INTERVAL so that a
mint always happens on freshly-refreshed credentials.

PORTING TO A NON-`ada` ENVIRONMENT
----------------------------------
`ada` is an Amazon-internal credential tool. Everything else here is generic. To use this with
SSO, static keys, or an instance role, replace ONE function — `_refresh_sts_credentials()` — with
whatever refreshes your credentials (or make it `return True` if your credentials are ambient and
self-renewing, e.g. an EC2/ECS instance role). The locking, staleness-stamping, background thread
and .env rewriting all keep working unchanged.

SAFETY
------
* Never raises on failure: if credentials cannot be resolved it logs (when quiet=False) and falls
  back to whatever `AWS_BEARER_TOKEN_BEDROCK` is already set, so it is always safe to call.
* Never prints the token. Only its length and region.
* The .env rewriter replaces the token line in place and preserves every other line.
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import threading
import time
from pathlib import Path

# ----------------------------------------------------------------- configuration
DEFAULT_REGION = (os.environ.get("AWS_DEFAULT_REGION")
                  or os.environ.get("AWS_REGION")
                  or "us-east-2")

ADA_ACCOUNT = os.environ.get("ADA_ACCOUNT", "291956029515")
ADA_ROLE = os.environ.get("ADA_ROLE", "Bedrock")
ADA_PROVIDER = os.environ.get("ADA_PROVIDER", "isengard")
ADA_REFRESH_INTERVAL = float(os.environ.get("ADA_REFRESH_INTERVAL", "480"))   # 8 min

_TMP = Path(os.environ.get("TMPDIR", "/tmp"))
_LOCK = _TMP / "bedrock_token_refresh.lock"     # cross-process mutex
_STAMP = _TMP / "bedrock_token_refresh.stamp"   # last successful creds refresh

# Env var names that should receive the token. OPENAI_API_KEY is included because some
# LiteLLM/OpenAI-compatible setups alias it to the Bedrock bearer token.
TOKEN_ENV = "AWS_BEARER_TOKEN_BEDROCK"
ALIAS_ENV = "OPENAI_API_KEY"
ALIAS_PREFIX = "bedrock-api-key-"     # only overwrite the alias if it holds a bedrock token


# ----------------------------------------------------------------- credentials step
def _refresh_sts_credentials(quiet: bool = True) -> bool:
    """Refresh the underlying STS credentials. REPLACE THIS when porting off `ada`.

    Must return True on success. Anything that leaves valid credentials resolvable by botocore
    is fine here (aws sso login, aws configure export-credentials, assume-role, ...). If your
    credentials are ambient and self-renewing (instance role), just `return True`.
    """
    try:
        r = subprocess.run(
            ["ada", "credentials", "update", "--account", ADA_ACCOUNT,
             "--role", ADA_ROLE, "--provider", ADA_PROVIDER, "--once"],
            capture_output=True, text=True, timeout=90)
    except FileNotFoundError:
        if not quiet:
            print("[bedrock_token] `ada` not found — see PORTING in this file's docstring")
        return False
    except subprocess.TimeoutExpired:
        if not quiet:
            print("[bedrock_token] credential refresh timed out after 90s")
        return False
    if r.returncode == 0:
        _STAMP.write_text(str(time.time()))
        return True
    if not quiet:
        print(f"[bedrock_token] credential refresh failed: {(r.stderr or r.stdout)[-200:]}")
    return False


def _creds_are_fresh(min_interval: float) -> bool:
    return bool(min_interval
                and _STAMP.exists()
                and (time.time() - _STAMP.stat().st_mtime) < min_interval)


def refresh_aws_creds(min_interval: float = ADA_REFRESH_INTERVAL, quiet: bool = True) -> bool:
    """Refresh STS credentials, skipping if done within min_interval.

    Cross-process safe: N parallel workers starting together trigger exactly ONE refresh.
    """
    import fcntl
    try:
        with open(_LOCK, "w") as lf:
            fcntl.flock(lf, fcntl.LOCK_EX)
            if _creds_are_fresh(min_interval):
                return True
            return _refresh_sts_credentials(quiet)
    except Exception as e:
        if not quiet:
            print(f"[bedrock_token] credential refresh error: {type(e).__name__}: {e}")
        return False


# ----------------------------------------------------------------- mint step
def mint_token(region: str = DEFAULT_REGION, refresh_creds: bool = True,
               quiet: bool = True) -> str:
    """Return a fresh bearer token. Refreshes credentials first, all under one lock.

    Raises if the token cannot be minted — callers wanting the safe path use
    refresh_bedrock_token() instead.
    """
    import fcntl
    os.environ.setdefault("AWS_REGION", region)
    with open(_LOCK, "w") as lf:
        fcntl.flock(lf, fcntl.LOCK_EX)              # held across refresh AND mint
        if refresh_creds and not _creds_are_fresh(ADA_REFRESH_INTERVAL):
            _refresh_sts_credentials(quiet)
        from aws_bedrock_token_generator import provide_token
        return provide_token(region=region)


def refresh_bedrock_token(region: str = DEFAULT_REGION, quiet: bool = True,
                          refresh_creds: bool = True) -> bool:
    """Mint a fresh token into os.environ. Never raises; returns False if it fell back.

    Sets AWS_BEARER_TOKEN_BEDROCK, and OPENAI_API_KEY too when that alias currently holds a
    bedrock token. Safe to call from many processes at once.
    """
    try:
        token = mint_token(region=region, refresh_creds=refresh_creds, quiet=quiet)
        os.environ[TOKEN_ENV] = token
        if os.environ.get(ALIAS_ENV, "").startswith(ALIAS_PREFIX):
            os.environ[ALIAS_ENV] = token
        if not quiet:
            print(f"[bedrock_token] minted fresh token (region={region}, len={len(token)})")
        return True
    except Exception as e:
        if not quiet:
            print(f"[bedrock_token] could not mint ({type(e).__name__}: {e}); "
                  f"using existing {TOKEN_ENV}")
        return False


# ----------------------------------------------------------------- long-run helper
def start_background_refresher(interval: float = 240, region: str = DEFAULT_REGION):
    """Keep the in-process token fresh for the lifetime of a long run.

    interval MUST be shorter than ADA_REFRESH_INTERVAL so every mint sits on fresh credentials.
    Returns the daemon thread (already started); it dies with the process.
    """
    if interval >= ADA_REFRESH_INTERVAL:
        print(f"[bedrock_token] WARNING: refresh interval {interval}s >= credential interval "
              f"{ADA_REFRESH_INTERVAL}s — tokens may be signed with stale credentials")

    def _loop():
        while True:
            time.sleep(interval)
            try:
                refresh_bedrock_token(region=region, quiet=True)
            except Exception:
                pass                      # never let the refresher kill the run

    t = threading.Thread(target=_loop, daemon=True)
    t.start()
    return t


# ----------------------------------------------------------------- .env rewriting
def rotate_env_file(env_path: Path, region: str = DEFAULT_REGION, quiet: bool = False) -> bool:
    """Write a fresh token into `env_path` in place, preserving every other line.

    Use when child processes source .env themselves and you cannot inject env vars into them.
    """
    env_path = Path(env_path)
    if not env_path.exists():
        print(f"[bedrock_token] no such env file: {env_path}")
        return False
    try:
        token = mint_token(region=region, quiet=quiet)
    except Exception as e:
        print(f"[bedrock_token] FAILED to mint: {type(e).__name__}: {e}")
        print("  Fix: ensure AWS credentials are resolvable (see this file's docstring).")
        return False

    out, replaced = [], False
    for ln in env_path.read_text().splitlines():
        if re.match(rf"\s*(export\s+)?{TOKEN_ENV}\s*=", ln):
            prefix = "export " if ln.lstrip().startswith("export") else ""
            out.append(f"{prefix}{TOKEN_ENV}={token}")
            replaced = True
        elif (re.match(rf"\s*(export\s+)?{ALIAS_ENV}\s*=", ln)
              and ALIAS_PREFIX in ln and TOKEN_ENV not in ln):
            prefix = "export " if ln.lstrip().startswith("export") else ""
            out.append(f"{prefix}{ALIAS_ENV}={token}")
        else:
            out.append(ln)
    if not replaced:
        out.append(f"export {TOKEN_ENV}={token}")
    env_path.write_text("\n".join(out) + "\n")
    if not quiet:
        print(f"[bedrock_token] rotated {TOKEN_ENV} in {env_path} "
              f"(region={region}, len={len(token)})")
    return True


# ----------------------------------------------------------------- CLI
def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("mode", choices=["once", "env", "daemon"],
                    help="once = mint into this process; env = rewrite a .env; "
                         "daemon = rewrite a .env on a schedule")
    ap.add_argument("--env-file", default=".env", help="path to the .env for env/daemon modes")
    ap.add_argument("--region", default=DEFAULT_REGION)
    ap.add_argument("--interval", type=float, default=900,
                    help="daemon mode: seconds between rotations (default 900)")
    a = ap.parse_args(argv)

    if a.mode == "once":
        ok = refresh_bedrock_token(region=a.region, quiet=False)
        print("rotated" if ok else "fell back to existing token")
        return 0 if ok else 1
    if a.mode == "env":
        return 0 if rotate_env_file(Path(a.env_file), region=a.region) else 1
    print(f"[bedrock_token] daemon: rotating {a.env_file} every {a.interval}s (Ctrl-C to stop)")
    while True:
        rotate_env_file(Path(a.env_file), region=a.region)
        time.sleep(a.interval)


if __name__ == "__main__":
    sys.exit(main())
