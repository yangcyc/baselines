# Bedrock auth on a new machine — end-to-end runbook

Everything needed to get Bedrock models working on a fresh box and to keep them
working through multi-hour agent sweeps. Written from what actually broke on
this machine, so the failure modes are named alongside the fix.

Files referenced (copy all four to the new machine):

| file | what it is |
|---|---|
| `setup_bedrock.sh` | bootstrap + the thing cron calls every 10 minutes |
| `bedrock_token.py` | standalone token minter (no package imports; see `token_setup_readme.md` for its API) |
| `run_with_refresh.py` | in-process token rotator for mini-swe-agent runs |
| `sweagent_with_refresh.py` | same, for SWE-agent runs |

---

## 0. The one thing to understand first

There are **two different auth paths**, and which one you need is decided by the
model, not by preference:

| path | used by | credential | region |
|---|---|---|---|
| **classic bedrock-runtime, SigV4** | Anthropic models (Claude Opus/Sonnet) | `~/.aws/credentials` | `us-east-1` |
| **Bedrock Mantle, bearer token** | OpenAI-compatible models (Qwen, GPT-5.x) | `AWS_BEARER_TOKEN_BEDROCK` / `OPENAI_API_KEY` in `.env` | `us-east-2` |

Bedrock Mantle serves **no Anthropic models at all**, so Claude cannot use the
bearer-token path. Conversely GPT-5.x/Qwen are not on classic bedrock-runtime.

Both paths ultimately rest on the same STS credentials, and **those credentials
expire in ~25 minutes**. Everything below exists because of that number.

---

## 1. One-time setup on a new machine

```bash
mwinit                                   # security-key touch; needed by everything downstream
git clone <this repo> ~/experiments      # or copy the four files above
cd ~/experiments
./setup_bedrock.sh                       # installs ada + aws-bedrock-token-generator, then rotates
```

`setup_bedrock.sh` (no arguments) is idempotent and does:

1. checks for a live midway cookie and stops loudly if there isn't one
2. `toolbox install ada`
3. `pip install --user aws-bedrock-token-generator`
4. `ada credentials update --account 291956029515 --role Bedrock --provider isengard --once`
   → writes `~/.aws/credentials`
5. `python3 bedrock_token.py env --env-file .env`
   → writes `AWS_BEARER_TOKEN_BEDROCK` (and `OPENAI_API_KEY`) into `.env`

Account/role/provider are overridable with `ADA_ACCOUNT`, `ADA_ROLE`,
`ADA_PROVIDER`.

### Install the rotation cron

```bash
crontab -e
```

```cron
# Cron gets none of ~/.zshrc, so PATH must be explicit or `ada` is not found.
PATH=/home/<user>/.toolbox/bin:/usr/local/bin:/usr/bin:/bin
*/10 * * * * /home/<user>/experiments/setup_bedrock.sh --rotate >> /home/<user>/bedrock-rotate.log 2>&1
```

Every 10 minutes is not arbitrary: it must be comfortably inside the ~25-minute
credential lifetime, so a mint never signs near-dead credentials.

### Verify

```bash
./setup_bedrock.sh --rotate              # should end with "[setup] done"
tail -3 ~/bedrock-rotate.log

# Anthropic path (SigV4):
python3 - <<'PY'
import litellm
r = litellm.completion(model="bedrock/us.anthropic.claude-sonnet-4-5-20250929-v1:0",
                       messages=[{"role":"user","content":"say OK"}], max_tokens=8,
                       aws_profile_name="default", aws_region_name="us-east-1",
                       drop_params=True, temperature=0.0)
print(r.choices[0].message.content)
PY

# Mantle path (bearer token):
set -a; . ./.env; set +a
curl -s -H "Authorization: Bearer $AWS_BEARER_TOKEN_BEDROCK" \
     https://bedrock-mantle.us-east-2.api.aws/v1/chat/completions \
     -H 'content-type: application/json' \
     -d '{"model":"qwen.qwen3-coder-next","messages":[{"role":"user","content":"say OK"}],"max_tokens":8}'
```

---

## 2. Daily operation

**`mwinit` before the cookie hits ~19h.** The cookie lasts ~20h; when it dies the
cron cannot run `ada`, credentials go stale within ~25 minutes, and every model
call starts failing with:

```
The security token included in the request is expired
```

That error means "run mwinit", not "the service is down". Check with:

```bash
ls -l ~/.midway/cookie ~/.aws/credentials     # both should be recent
tail -5 ~/bedrock-rotate.log                  # says "Run: mwinit" when the cookie died
```

A long sweep started with <1h of cookie left will die partway through; the run
scripts here refuse to start inside that window for exactly that reason.

---

## 3. Keeping a MULTI-HOUR run authenticated

The cron keeps the *files* fresh. It does **not** keep a long-running process
fresh, because clients cache credentials in memory. This is the failure that
cost 44 instances on one sweep, so treat it as the main event.

### 3a. Anthropic / SigV4 — resolve credentials per call

litellm caches Bedrock credentials process-wide for ~59 minutes on its default
auth path, so a batch running longer than the 25-minute credential lifetime
starts 403ing partway through. litellm explicitly does **not** cache the
*profile* path, so passing a profile makes it rebuild the boto3 session per call
and re-read the cron-refreshed file:

```yaml
model:
  model_kwargs:
    aws_profile_name: default        # <- the fix; forces a per-call read
    aws_region_name: us-east-1
```

with the credentials file mounted/visible and `AWS_SHARED_CREDENTIALS_FILE`
pointing at it. Verified by replacing the credentials file mid-process: the next
call failed immediately, proving it is re-read every time.

No refresher process is needed on this path.

### 3b. Mantle / bearer token — rotate in-process

The bearer token is signed with the same ~25-minute credentials, and a token
injected once at `docker run` time goes dead mid-batch. Run the agent through
the refresher instead of directly:

```bash
python /usr/local/bin/run_with_refresh.py run-batch ...     # mini-swe-agent
python /usr/local/bin/sweagent_with_refresh.py run-batch ... # SWE-agent
```

Both mint a token at startup, then re-mint every `TOKEN_REFRESH_INTERVAL`
seconds (default 240) in a daemon thread. This works because litellm reads
`OPENAI_API_KEY` from the environment on **every** call, so mutating
`os.environ` rotates the key for in-flight workers. It must run in the **same
process** as the agent — a subprocess only gets a frozen copy of the environment.

Requirements in the container: `pip install aws-bedrock-token-generator`, mount
`~/.aws` read-only, set `AWS_SHARED_CREDENTIALS_FILE=/aws/credentials` and
`AWS_REGION=us-east-2`.

---

## 4. Model ids and endpoints that are easy to get wrong

| model | id | endpoint / notes |
|---|---|---|
| Claude Opus 4.6 | `bedrock/us.anthropic.claude-opus-4-6-v1` | **undated** id |
| Claude Sonnet 4.5 | `bedrock/us.anthropic.claude-sonnet-4-5-20250929-v1:0` | **dated** snapshot, `:0` suffix required; the undated id 404s |
| Qwen3-coder-next | `openai/qwen.qwen3-coder-next` | Mantle `…/v1` (chat completions) |
| GPT-5.x | `openai/openai.gpt-5.4` | Mantle `…/openai/v1`, **Responses API only** — chat/completions 400s |

Other traps:

- Claude 4+ rejects `temperature` and `top_p` sent together. Set `top_p: null`
  (SWE-agent) or `drop_params: true` (litellm/mini-swe-agent).
- litellm has **no price entry** for Mantle-hosted ids, so cost tracking raises
  mid-run. Set `MSWEA_COST_TRACKING=ignore_errors` (mini-swe-agent) or register
  prices via `--agent.model.litellm_model_registry` (SWE-agent), and remember a
  cost limit cannot bind without pricing.
- boto3 is required in the container for litellm's native `bedrock/` provider,
  or calls fail with `APIConnectionError: No module named 'boto3'`.

---

## 5. Symptom → cause

| symptom | cause | fix |
|---|---|---|
| `The security token included in the request is expired` at startup | cookie expired, cron cannot mint | `mwinit`, then `./setup_bedrock.sh --rotate` |
| same error *partway through* a long run | client cached credentials past the 25-min lifetime | §3a profile path, or §3b refresher |
| auth failures that look like throttling | almost always an expired token, not the service | check `~/.aws/credentials` mtime first |
| `ada: command not found` in cron only | cron has no `~/.zshrc` | set `PATH=` explicitly in the crontab |
| whole fleet fails auth at startup | concurrent `ada` write racing a mint | `bedrock_token.py` already serialises both under one file lock — use it rather than calling `ada` yourself |
| model 404s | wrong dated/undated id | see §4 table |

---

## 6. Porting off Amazon-internal `ada`

`ada` + midway is the only internal piece. In `bedrock_token.py`, replace one
function:

```python
def _refresh_sts_credentials(quiet: bool = True) -> bool:
    ...  # aws sso login, assume-role, etc. Return True on success.
         # On EC2/ECS with a self-renewing instance role: just return True.
```

Locking, staleness stamping, the background thread and `.env` rewriting all keep
working unchanged. See `token_setup_readme.md` for the full API of that module.
