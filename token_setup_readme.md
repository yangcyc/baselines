# Bedrock bearer-token rotation — portable drop-in

One file, no package imports: **`bedrock_token.py`**. Copy it into any project and use it.

Extracted from `guard/online/bedrock_token.py` + `guard/online/rotate_env_token.py`, merged and
made standalone. The originals are unchanged and still work — this is an additional copy for
reuse elsewhere.

## Install

```bash
pip install aws-bedrock-token-generator
mwinit                     # once per login session (Amazon-internal auth)
```

## The one thing to understand

`AWS_BEARER_TOKEN_BEDROCK` is short-lived, and the **STS credentials underneath it expire sooner
than the token does**. The token generator will happily sign a *dead* token from expired
credentials — you get a valid-looking string that 403s. So rotation is always two ordered steps:

1. refresh the STS credentials
2. mint a fresh bearer token

Both run under **one cross-process file lock**. That is not incidental: with N workers starting
simultaneously, an `ada` credential write concurrent with another process's mint corrupts the
mint and the whole fleet fails to authenticate at startup. One lock spanning both steps fixes it.

## Pick your usage

### A. Long-running job in one process — recommended for batch runs

```python
from bedrock_token import refresh_bedrock_token, start_background_refresher

refresh_bedrock_token()        # before the first API call
start_background_refresher()   # daemon thread, keeps it fresh for the whole run
```

Survives multi-hour runs without touching any file.

### B. Rotate a `.env` so newly spawned processes pick it up

```bash
python bedrock_token.py env
python bedrock_token.py env --env-file ../.env
```

Use when child processes source `.env` themselves and you cannot inject env vars.

### C. Smoke test

```bash
python bedrock_token.py once
```

### D. Standalone rotation daemon

```bash
python bedrock_token.py daemon --interval 900
```

## Configuration — env vars only, no code edits

| variable | default | meaning |
|---|---|---|
| `AWS_REGION` / `AWS_DEFAULT_REGION` | `us-east-2` | region to mint for |
| `ADA_ACCOUNT` | `291956029515` | account id to assume |
| `ADA_ROLE` | `Bedrock` | role name |
| `ADA_PROVIDER` | `isengard` | credential provider |
| `ADA_REFRESH_INTERVAL` | `480` (8 min) | seconds between credential refreshes |

**Do not raise `ADA_REFRESH_INTERVAL` above ~15 min.** The STS credentials for this role expire in
roughly 25 minutes; refreshing well inside that window is what stops an in-process mint from
signing a near-dead token. Likewise the background thread defaults to **240 s**, deliberately
shorter than the credential interval so every mint sits on fresh credentials.

## Porting off `ada` (SSO, static keys, instance role)

`ada` is the only Amazon-internal piece. Replace exactly one function:

```python
def _refresh_sts_credentials(quiet: bool = True) -> bool:
    ...  # run `aws sso login`, assume a role, etc. Return True on success.
         # If credentials are ambient and self-renewing (EC2/ECS instance role): return True
```

Locking, staleness stamping, the background thread and `.env` rewriting all keep working unchanged.

## Behaviour guarantees

- **Never raises** from `refresh_bedrock_token()` — falls back to the existing
  `AWS_BEARER_TOKEN_BEDROCK` if credentials cannot be resolved, so it is always safe to call.
- **Never prints the token** — only its length and region.
- **`.env` rewrite is in place** — the token line is replaced, every other line preserved, and
  `export ` prefixes are kept as they were.
- **`OPENAI_API_KEY` is only overwritten** when it already holds a `bedrock-api-key-…` value, so
  a real OpenAI key is never clobbered.

## Gotcha this was built to solve

If a long batch dies partway with auth errors that look like throttling or a bad key, it is
almost always an expired token, not the service. Calling `refresh_bedrock_token()` at startup
*and* running `start_background_refresher()` is what makes multi-hour runs complete.
