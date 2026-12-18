# Upgrading LiteLLM

Changing the pinned LiteLLM version on the ECS deployment. Version-independent — the
only thing that changes between upgrades is the target.

```bash
./upgrade-litellm.sh --check               # resolve the target, report drift, change nothing
./upgrade-litellm.sh --to lts              # resolve lts to a version, then upgrade (default)
./upgrade-litellm.sh --to v1.113.7         # upgrade to an explicit version
```

Always run `--check` first. It is read-only and prints the target, the architecture
check, and the migrations that will run.

## Picking a version

Upstream publishes two moving channels on `ghcr.io/berriai/litellm`:

- **`lts`**: the long-term support line, starting with 1.108 (a pilot from 2026-11-02,
  first planned for one month and extended through 2026-12-31, see
  <https://docs.litellm.ai/docs/enterprise/lts_pilot>). It gets
  backported fixes on `lts/1.108.x` and moves with every LTS patch. **This deployment
  tracked `lts` through v1.108.31, moved to v1.113.6, off LTS, on 2026-12-18, and is on
  v1.113.7** (see
  "Leaving LTS" below).
- **`main-stable`**: the regular stable channel. It is no longer guaranteed to match
  `lts`. On 2026-11-09 it pointed at v1.108.0 while `lts` was v1.108.3.

Both tags move, so **identify the version by digest, never by tag name**:

```bash
crane digest ghcr.io/berriai/litellm:lts
crane digest ghcr.io/berriai/litellm:vX.Y.Z    # must match
```

`--to lts` (the default) and `--to main-stable` do this for you: the script resolves
the digest, walks published non-prerelease releases to find the one with the same
digest, and pins that concrete version. It reports where both channels point. Pin
the version rather than the channel, because `LITELLM_VERSION` doubles as the ECR
image tag, and a floating tag there makes ECR contents ambiguous.

LTS versions are also tagged `vX.Y.Z-lts`, which has the same digest as `vX.Y.Z`. The
script normalizes `--to vX.Y.Z-lts` to `vX.Y.Z`, so the ECR tag, the in-image version
check and the snapshot name all agree.

LTS patch notes say "no action needed" relative to the *previous LTS patch* only.
Read the breaking-change callouts on every minor release in between. Use the curated
notes at <https://docs.litellm.ai/release_notes>, not the GitHub PR lists.

When the pilot ends (2026-12-31; the page does not say what follows), check the LTS
pilot page before the next upgrade. The `lts`
channel may move to a new line or stop.

## Why not `./deploy.sh`

`deploy.sh` is the install / full-reconcile path and stays as-is — it is upstream's
entry point, referenced by the AWS Implementation Guide and workshop the README links
to, and this is a fork with live upstream merge history.

It does too much for a version bump:

- Rebuilds and pushes `middleware:latest` **unconditionally**. `--skip-build` only
  gates the LiteLLM image, so a "version only" run also ships whatever is in
  `middleware/` — an undeclared second change.
- Rewrites `config/config.yaml` in place via `yq`, adding callbacks.
- Applies the log-bucket stack as well.

## What the script does, and why each step exists

1. **Reads deployed state** from the live service rather than assuming — current image,
   `runtimePlatform`, DB secret ARN, task/execution roles, subnets, security groups.
   Warns when the `.env` pin and the running version differ, which means a previous
   pin was committed but never deployed.

2. **Resolves the target by digest** and **refuses a target that does not publish the
   architecture the task definition runs** (this deployment is ARM64). A missing arch
   would otherwise fail at task start, after the rollout had begun.

3. **Diffs bundled migrations** between the deployed image and the target by listing
   `litellm_proxy_extras/migrations` in each, then classifies each new migration:

   - blocking `CREATE INDEX` — holds a write lock while it builds
   - `CREATE INDEX CONCURRENTLY` — non-blocking, but can leave an INVALID index
   - `DROP COLUMN` / `DROP TABLE` — destructive, review before proceeding

   It also detects a **downgrade** (target shipping fewer migrations than deployed).

   This is the main reason to use a script. Nobody diffs migration sets between two
   container images by hand, and the risk ranking is not obvious from release notes.

4. **Builds and pushes to ECR**, skipping the build when the tag already exists, then
   verifies the in-image `litellm` package version matches the tag.

5. **Snapshots the database** and waits for both the snapshot *and* the instance to
   return to `available`. A snapshot moves the instance to `backing-up`, and RDS
   rejects `ModifyDBInstance` in that state — a trap worth avoiding.

6. **Applies migrations from a single task**, before the service rolls. See below.

7. **Plans, then refuses to apply** anything outside `aws_ecs_task_definition` and
   `aws_ecs_service`, and verifies the new task definition really references the target
   tag. A version bump has no business touching RDS, the ALB or Redis.

8. **Rolls the service and watches it**, printing the rollback command up front.

## The migration race

LiteLLM runs `prisma migrate deploy` at boot in **every** task. With three tasks, three
processes race.

On the v1.101.0 → v1.103.2 upgrade this deadlocked:

```
Error: P3018
Database error code: 40P01
ERROR: deadlock detected
  Process 23953 waits for ShareLock on virtual transaction 76/1907; blocked by process 24001.
  Process 24001 waits for ExclusiveLock on advisory lock [16413,0,72707369,1]; blocked by process 23953.
```

The failed migration (`20260831120001_spend_logs_litellm_call_id_index`, a
`CREATE INDEX CONCURRENTLY` on a then-10 GB `LiteLLM_SpendLogs`) was marked failed,
which **blocks every migration after it**. Three columns were missing until LiteLLM's
own recovery rolled the migration back, rebuilt the invalid index, and re-applied.
Chat traffic kept serving throughout; tool/skill policies and MCP OAuth did not.

So the script applies migrations once, from a standalone Fargate task, and aborts
without touching the service if that fails. The ordering is the point.

## One-off database access

The database is private and ECS Exec is disabled on the service, so there is no psql
path from a workstation. Run a Fargate task on the existing image instead, reusing the
service's subnets, security group and `DATABASE_URL` secret — no EC2 host, no key pair,
no inbound SSH:

```bash
aws ecs run-task --cluster litellm-stack-cluster \
  --task-definition litellm-migrate-admin --launch-type FARGATE \
  --network-configuration 'awsvpcConfiguration={subnets=[...],securityGroups=[...],assignPublicIp=DISABLED}' \
  --overrides '{"containerOverrides":[{"name":"migrate","command":["-lc","<command>"]}]}'
```

Two things that will waste your time otherwise:

- **Set `entryPoint` to `sh`.** The image's entrypoint is the `litellm` CLI, so
  overriding only `command` makes it parse your script as CLI flags
  (`Error: No such option: -l`).
- **`asyncpg` is not installed.** Query through the bundled Prisma client
  (`from prisma import Prisma`, then `query_raw`), and pass non-trivial Python in via
  base64 rather than fighting shell quoting across the layers.

Useful checks:

```bash
# migration state
cd /app/.venv/lib/python3.13/site-packages/litellm_proxy_extras \
  && /app/.venv/bin/prisma migrate status --schema=./schema.prisma

# invalid indexes left by an interrupted concurrent build
select c.relname from pg_class c join pg_index i on i.indexrelid=c.oid where i.indisvalid=false;

# migrations that failed or were rolled back
select migration_name, finished_at, rolled_back_at from _prisma_migrations
where finished_at is null or rolled_back_at is not null;
```

## Rollback

The ECS deployment circuit breaker is enabled with rollback (since the v1.105.1
upgrade, 2026-10-16), and `minimumHealthyPercent` is 100. A rollout whose tasks keep
failing to start or pass health checks is stopped and reverted to the last steady
deployment automatically. A rollout that comes up healthy but misbehaves is not, so
watch it and revert by hand.

To revert the application:

```bash
aws ecs update-service --cluster litellm-stack-cluster --service LiteLLMService \
  --task-definition litellm-stack-fargate-task:<previous-revision>
```

Then set `LITELLM_VERSION` back in `.env` so the next apply does not re-upgrade.

**Migrations are forward-only.** Rolling the image back does not undo applied schema
changes. They are additive in practice (new columns, new indexes), so the older image
runs against the newer schema, but this is roll-forward-preferred, not a clean revert.

Restoring the snapshot is the last resort: RDS restores to a *new* instance, so it
means repointing `DATABASE_URL`, and spend logs written after the snapshot are lost.

## After an upgrade

- 3/3 tasks running, single deployment, both target groups healthy
  (`litellm-stack-4000` = LiteLLM/chat, `litellm-stack-3000` = middleware)
- A real chat completion succeeds through the gateway
- No migration or `does not exist in the current database` errors in `/ecs/litellm-stack-litellm`
- No invalid indexes (query above)
- `FreeStorageSpace` — new indexes consume space, and storage autoscaling is off

Expect some benign log noise since v1.103.x: `Auto-router baseline observation could
not be initialized` (a swallowed exception on an optional feature) and
`_acount_pre_call_check_tokens: failed to count tokens` alongside Bedrock `CountTokens`
400s for models that do not support that API. Since at least late November 2026 the same
line also appears as `failed to count tokens. Got - 'str' object has no attribute 'get'`,
in bursts of hundreds; it predates v1.108.21 and the request still goes through.

Behaviour changes that arrived with v1.104/v1.105 and apply here:

- Over-budget requests return **422**, not 429 (`budget_exceeded_status_code` in
  `litellm_settings` restores 429). Accepted as-is on 2026-10-16.
- A failed boot migration now stops the task (exit 1) instead of serving on a stale
  schema (`ENFORCE_PRISMA_MIGRATION_CHECK`, default true).
- The proxy refuses to start on an unset, empty or `sk-1234` master key.
- Password logins are screened against haveibeenpwned (fails open); a breached or
  admin-set password restricts that session to `/ui/change-password`.

Behaviour changes that arrived with v1.106–v1.108. Production went v1.105.1 → v1.106.6
on 2026-10-29 (task definition `:32`; the pin was not committed at the time) and then
v1.106.6 → v1.108.3, so the v1.106 items were live from 2026-10-29:

- **String fallback targets make the proxy exit at startup** (v1.108.1). A fallback
  target must be a list: `fallbacks: [{"a": ["b"]}]`, `default_fallbacks: ["b"]`.
  `config/config.yaml` has none, but router settings saved through the Admin UI live
  in the database (`STORE_MODEL_IN_DB`), so check there before upgrading (query
  below). The circuit breaker would roll back a crash-looping rollout, but only
  after the migrations had been applied.
- Fallbacks to models the caller's key cannot access are skipped
  (`general_settings.enforce_fallback_model_access`, default true).
- The proxy refuses to start when a configured logging callback cannot load. `s3`
  is built in, so it is unaffected.
- The response cache skips requests with more than 4 messages
  (`cache_params.max_messages`, default 4). This deployment has `cache: True` with
  Redis, so expect a lower hit rate on multi-turn chat. Raise the limit or set it to
  `null` under `litellm_settings.cache_params` to restore the old behaviour.
- Token-count routes (`/v1/messages/count_tokens`, `/v1/responses/input_tokens`,
  `/utils/token_counter?call_endpoint=true`) now return the provider's error instead
  of a 200 with a local estimate. Bedrock models without `CountTokens` (e.g. Nova)
  return 400. Claude Code calls `/v1/messages/count_tokens`, so test it after the
  upgrade. `token_count_framing` / `token_count_model` in `model_info` restore a
  local count per model.
- The Bedrock guardrail returns 400 for attachments it cannot scan (PDFs, audio,
  images by URL) unless `skip_unscannable_attachments: true` is set. This only
  applies if guardrails are configured in the database.
- The caller's LiteLLM key is never forwarded to MCP servers, including via Extra
  Headers.
- `PATCH /credentials/{name}` no longer renames a credential (use `display_name`).
- `refusal` moved from `provider_specific_fields` to `message.refusal`. The
  middleware does not read either field.
- OpenRouter models were removed from the built-in cost map.

Production went v1.108.3 → v1.108.10 (LTS) on 2026-11-17 (task definition `:34`,
snapshot `litellm-db-pre-v1-108-10-20261117-091143`). LTS patches only; no new
migrations (220 → 220) and the pre-upgrade database check was clean.

Production went v1.108.10 → v1.108.21 (LTS) on 2026-12-01 (task definition `:35`,
snapshot `litellm-db-pre-v1-108-21-20261201-112931`). No new migrations; the
pre-upgrade database check was clean.

Behaviour changes in the v1.108.11–v1.108.21 LTS patches (none add a migration; checked
on 2026-12-01 against the 60 models stored in the database):

- **Keyless JSON-configured deployments get a 401** (v1.108.15). This applies only to
  models whose provider is one of the 36 in `litellm/llms/openai_like/providers.json`
  (`missing_json_provider_key_error` in `common_utils.py`), and only when no `api_key`,
  global key or forwarded `Authorization` header is present. Every non-Bedrock model
  here uses a named credential except `Unlimited-OCR-2`. The admin API hides its
  provider and connection fields, so check its provider in the Admin UI: if it is a
  JSON provider, give it an `api_key` (or a named credential) before upgrading.
- **Azure `/openai/v1` deployments no longer fall back to `OPENAI_API_KEY`** (v1.108.16).
  The five Azure models (`gpt-5.5`, `gpt-5.4-mini`, `GPT-5.4-nano`, `gpt-5.3-codex`,
  `text-embedding-ada-002`) use named credentials, so they are unaffected as long as
  each credential carries its own `api_key`.
- Clientless MCP DCR bridges no longer get gateway-owned registration automatically
  (v1.108.16; `LITELLM_MCP_DCR_GATEWAY_CLIENT=true` restores it). Only matters if MCP
  OAuth bridges are configured.
- Team admins get a 403 setting `os.environ/` values on team models (v1.108.11). No
  stored model is team-scoped.
- A partial index `LiteLLM_EndUserTable_restricted_idx` is built after migrations
  (v1.108.17), not by a migration. The proxy builds it in the background with
  `CREATE INDEX CONCURRENTLY` under LiteLLM's migration lock with short lock timeouts,
  so three tasks booting together do not race the way v1.103 did. Check for invalid
  indexes after the upgrade anyway.
- Failed requests are no longer written as zero-cost spend and daily-usage rows
  (v1.108.21). See OPERATIONS.md, "Junk rows in the daily spend tables".
- v1.108.13 closes a `/key/info` hole that let a key with no user read other userless
  keys.

Production went v1.108.21 → v1.108.27 (LTS) on 2026-12-08 (task definition `:36`,
snapshot `litellm-db-pre-v1-108-27-20261208-111530`). The two new migrations were applied
from the single migration task; the pre-upgrade database check was clean, and
`drop_params` was set on the four Opus 5.5 / Fable deployments beforehand.

Behaviour changes in the v1.108.22–v1.108.27 LTS patches (reviewed on 2026-12-08 against
the 65 models stored in the database). v1.108.27 is the first patch since v1.108.3 to add
migrations (220 → 222):

- **Two new migrations, both new tables** (v1.108.27):
  `20261029000000_add_background_response_settlement` and
  `20261122000000_add_background_response_creator`. Each sets `lock_timeout = '10s'`
  and uses `CREATE TABLE IF NOT EXISTS`. `--check` flags the second as a blocking
  `CREATE INDEX`, but that index is on the table the same migration creates, so it is
  empty and the build is instant. Expected, not a reason to stop.
- **`reasoning_effort: "none"` on Opus 5.5, Fable and Mythos returns 400 unless
  `drop_params` is set** (v1.108.24, #55852). Before, it returned 200 and the model kept
  thinking (billed). The change also covers Bedrock Converse. The affected deployments
  here are `claude-opus-5-5`, `claude-fable-5`, `claude-fable-5-1` and
  `claude-fable-5-2`. Set `drop_params: true` on each of them before upgrading (in the
  Admin UI's LiteLLM params for the model, not globally). With it set, `none` is dropped
  and the model thinks as before. Any new Opus 5.5+ or Fable deployment needs the same
  setting. `scripts/check-db-settings.sh` reports any global `drop_params`. The admin API
  does not return a stored model's `drop_params`, and before v1.108.24 `none` answers 200
  either way, so verify after the upgrade: a chat completion with
  `reasoning_effort: "none"` to each of the four models should return 200, not 400. Related:
  `claude-sonnet-5-5` now gets between-tools thinking for `none`, which can bill a few
  more output tokens in agent loops, and Haiku 5.5 now really turns thinking off.
- **Adaptive thinking with no effort defaults to `high` on non-Claude models via
  `/v1/messages`** (v1.108.23, #55708). It was `medium`. This mainly affects Claude Code
  pointed at Gemini, GPT, Kimi, GLM and similar reasoning models, and upstream measured
  about twice the output tokens. An explicit effort from the client now wins over a small
  thinking budget. **Accepted as-is on 2026-12-08**: no stored model sets a default
  except `gpt-5.4-mini` and `GPT-5.4-nano` (`default_reasoning_effort: none`). To restore
  the old level on a model, set `model_info.default_reasoning_effort: medium` (or a
  deployment `reasoning_effort`).
- `/v1beta/agents` returns 400 when a request sets the Gemini endpoint (v1.108.25). Not
  used here: the Gemini models are `vertex_ai` and set no `api_base`.
- Cancelled (499) and timed-out requests are now billed at the deployment's price instead
  of $0 (v1.108.22), and Bedrock Invoke bills the service tier that actually served the
  call (v1.108.26). Expect recorded spend to rise slightly.
- Catalog prices with an effective time now apply without a restart (v1.108.27).
- Fixes that matter here: `enable_pre_call_checks` no longer rejects valid multi-turn
  Gemini tool conversations as too long (v1.108.27), Bedrock Converse no longer returns
  400 on any `extra_body` (v1.108.22) or strips `null` from tool schemas (v1.108.24),
  spurious `ExceededBudget` right after a counter reset is fixed (v1.108.24), and
  `/ui` redirects no longer point at the internal hostname (v1.108.24).

Production went v1.108.27 → v1.108.31 (LTS) on 2026-12-16 (task definition `:37`,
snapshot `litellm-db-pre-v1-108-31-20261216-093433`). No new migrations; the database
check was clean before and after. After the upgrade, `reasoning_effort: "none"` returned
200 on all four Opus 5.5 / Fable deployments, `/v1/messages/count_tokens` returned 200,
and `/customer/list` returned 50 rows. The first attempt stopped at `terraform plan`
without changing anything, because the local AWS provider (6.16.0) was older than the one
that last wrote the state. See "Known gaps". The aborted run left an extra snapshot,
`litellm-db-pre-v1-108-31-20261216-092305`.

Behaviour changes in the v1.108.28–v1.108.31 LTS patches (reviewed on 2026-12-16). No new
migrations: the arm64 images of v1.108.27 and v1.108.31 both bundle 222.

- **`/customer/list` and `/end_user/list` return 50 rows per page** (v1.108.29, #57511).
  The response is still a bare JSON array, but it now holds one page (`page`, `page_size`
  up to 100) and has no next-page marker, so keep requesting pages until one comes back
  short. The Open WebUI repo's `scripts/backfill-customers.py` reads the list in a single
  call. On v1.108.29+ it would see only the first 50 of thousands of customer ids and plan
  everyone else as `create`, so make it paginate before running it again.
  `provision_user.py` and the budget tool use `/customer/info` and are unaffected. The
  Usage page now loads customers on demand instead of the whole directory.
- `orjson` is replaced by `meteorjson` in the `proxy` extra (v1.108.30). This only affects
  pip installs. The image ships with it, and the middleware does not install `litellm`.
- Streamed responses now count toward a deployment's `tpm` under
  `enforce_model_rate_limits` (v1.108.30), so streaming-heavy models can now reach their
  limits.
- Fixes that matter here: blocked streamed `/v1/messages` and chat calls now log their
  tokens instead of a success or a $0 failure (v1.108.28), Bedrock pass-through no longer
  returns `UnknownOperationException` for invoke, converse, region-path and profile ARN
  models (v1.108.28), and Bedrock-hosted OpenAI models keep `prompt_cache_breakpoint`
  markers when `drop_params` is on (v1.108.31).

The LTS pilot page, rechecked on 2026-12-16, still ends the pilot on 2026-12-31 and still
does not say what follows. Main-stable is on the v1.113 line (v1.113.5).

`scripts/check-db-settings.sh` checks the stored settings for string fallback targets,
plus a global `drop_params`, failed migrations and invalid indexes, from a one-off task (read-only, prints no
secrets). Run it before an upgrade. The underlying query:

```sql
select param_name, param_value from "LiteLLM_Config"
where param_name in ('router_settings', 'litellm_settings', 'general_settings');
```

### Leaving LTS: v1.108.31 → v1.113.6

Production went v1.108.31 → v1.113.6 on 2026-12-18 (task definition `:38`, snapshot
`litellm-db-pre-v1-113-6-20261218-095512`). The 47 migrations were applied from the single
migration task and the rollout finished at 10:02 ET. The first attempt stopped before
any migration ran: on AWS CLI 2.44 the script's `list-task-definitions --max-items 1`
lookup returned the ARN plus a `None` line, so `run-task` failed with `Invalid revision
number`. The script now takes the ARN from `register-task-definition` itself. That
attempt left an extra snapshot, `litellm-db-pre-v1-113-6-20261218-094625`, and the
unused `litellm-migrate-admin:19` (plus an older `:17`) registered.

Checked after the upgrade: 3/3 tasks on `:38`, both target groups healthy, no
ignored-`general_settings` warnings and no migration or schema errors in the boot logs,
and `drop_params` still set on all 37 deployments. Chat completions returned 200 on
`claude-sonnet-5-5`, `gpt-5.5`, `gpt-6.2-sol` and `gemini-4-neon`, and on `gemini-4-argon`
and `gemini-3.7-flash` with `temperature` set. `reasoning_effort: "none"` returned 200 on
`claude-opus-5-5`, `claude-fable-5` and `claude-fable-5-1`. Streaming worked through the
gateway and through the middleware (`converse-stream`), `/v1/messages/count_tokens`
returned 200, and `/customer/list` returned 50 rows. Spend logs kept arriving after the
rollout, and active customers' spend rose within seconds of their requests, so the
`LiteLLM_SpendLogDelivery` path works. Free storage stayed at 79.8 GiB. Database
connections peaked at 94 while old and new tasks overlapped, then returned to about 50. `scripts/check-db-settings.sh` was clean afterwards: no invalid
indexes, no unresolved failed migrations, and the same 12 stored `general_settings` keys.

**`claude-fable-5-2` returns 403 from Bedrock. The upgrade did not cause this.** AWS
Marketplace refuses the call because the task role lacks `aws-marketplace:Subscribe`,
and `aws bedrock get-foundation-model-availability --model-id anthropic.claude-fable-5-2`
shows `agreementAvailability: NOT_AVAILABLE` (Fable 5.1 shows `AVAILABLE`). It answered
200 on 2026-12-16, so the account's agreement for it has lapsed or changed. Fix it by
accepting the model's agreement in the Bedrock console (model access) with an admin
role, then re-test `reasoning_effort: "none"` on it.

**Prepared on 2026-12-17.** This is the first upgrade off the
`lts` line, so it crosses five minor releases (v1.109–v1.113), not a patch. The review
used the curated notes and the v1.113.6 source, filtered against the 67 stored models.
Run it as `./upgrade-litellm.sh --to v1.113.6 --yes`. The script warns that the target
is not what `lts` points at, which is expected.

**Before the upgrade:**

- **Decide `drop_params` for the models that now reject parameters.** We set no global
  `drop_params`, so each of these returns 400 unless its deployment has `drop_params:
  true` (Admin UI → model → LiteLLM Params) or the client stops sending the parameter:
  - Gemini 3.6 Flash, 3.5 Flash-Lite and newer, which here means `gemini-3.6-flash`,
    `gemini-3.7-flash`, `gemini-3.5-flash-lite` and the four `gemini-4-*` models,
    reject `temperature`, `top_p` and `top_k` (v1.109, #47645). Open WebUI sends
    `temperature` whenever a user or a model preset sets it.
  - `/v1/messages` (Claude Code) routed to OpenAI models through the Responses API
    rejects `container`, `top_k` and `inference_geo` (v1.113, #54173).
  - Bedrock models given a `service_tier` they can't serve (v1.111).
  - Chat or Messages requests that send `previous_response_id` (v1.112, #53038).

  See "drop_params" below for why this repo sets it per model rather than globally.

  State on 2026-12-17, from `/model/info` with an admin key, which shows
  `litellm_params` (the read-only MCP and `/v2/model/info` do not): `drop_params` is on
  for `claude-opus-5-5`, `claude-fable-5`, `claude-fable-5-1`, `claude-fable-5-2`,
  `Claude Sonnet 4.6` and `xai.grok-4.3`, and off for all seven Gemini models above.
  Over 26 hours of spend logs (10,000 requests), the Gemini models above saw 30 calls:
  27 chat calls to `gemini-4-hydrogen` and 3 Claude Code `/v1/messages` calls to
  `gemini-3.6-flash`. No `/v1/messages` call went to an OpenAI or Azure model.
  Request bodies are not stored, so whether those calls sent `temperature` is unknown.

  **Done on 2026-12-17, before the upgrade:** `drop_params: true` was set on 31 more
  deployments: the seven Gemini models above, every remaining Claude model (10) and
  every GPT model on any host (14: OpenAI, Azure and Bedrock-hosted). 37 of 67 now have
  it. Only `drop_params` changed; a re-read of all 67 matched the earlier snapshot
  otherwise. Left without it: embedding, rerank and OCR models, Nova, Llama, Kimi, GLM,
  Grok 4.7, DeepSeek, Qwen, `ergo-1.0`, `hemmingway-1.5`, and the Gemini 2.5/3.x models
  that still accept sampling parameters. **Any new Claude, GPT or Gemini 3.6+
  deployment should get `drop_params: true` when it is added.**
- **`rpm` is not set on any deployment** (checked 2026-12-17), so the v1.109 change
  that makes `rpm` only a routing weight without
  `router_settings.optional_pre_call_checks: ["enforce_model_rate_limits"]` (#48873)
  does not apply. Recheck if a deployment gains an `rpm`. The only deployment with a
  `max_tokens` is `Unlimited-OCR-2`.
- **The Open WebUI scripts need no change** (checked 2026-12-17 in
  `open-webui-aws-ecs`). `/customer/new` and `/customer/update` now answer 422 to
  unknown fields (v1.111, #50965); `provision_user.py` and
  `scripts/backfill-customers.py` send only `user_id` and `budget_id`. `GET
  /customer/info` now requires `proxy_admin` or `proxy_admin_viewer` (v1.112, #52451);
  `provision_user.py` uses an admin key and `tools/litellm_budget.py` a
  `proxy_admin_viewer` key, so both still pass.
- **Redeploy the middleware** (`middleware/docker-build-and-deploy.sh`) with the
  empty-`choices` guard from this branch. Since v1.109 a stream that asks for usage ends
  with a chunk whose `choices` is `[]`, and the middleware indexed `choices[0]` on every
  chunk. The middleware never asks for usage itself, so this is a precaution.
  `upgrade-litellm.sh` does not touch the middleware. The guard is harmless on v1.108,
  so this can go first. New tasks pull `middleware:latest`, so the upgrade rollout
  picks up whatever was pushed last.

  **Pin first.** `middleware/requirements.txt` was unpinned, so the first rebuild on
  2026-12-17 (`sha256:2e9c68b6…`) pulled python-dateutil 4.0, SQLAlchemy 2.1,
  fastapi 0.168 and openai 3.72 in place of the versions in the running image
  (`sha256:daaf509e…`, built 2026-09-17). It is now pinned to that image's
  `pip freeze`: a rebuild installs identical packages and imports cleanly, so the guard
  is the only change. Push the pinned build over the unpinned one before any task
  restarts.

**Checked and needing nothing:**

- **Stored `general_settings`** (v1.110, #48967): stored keys no settings API manages
  stop applying. Both of ours, `user_header_mappings` and
  `disable_env_credential_login`, are `ConfigGeneralSettings` fields, so they keep
  applying. `mcp_internal_ip_ranges` and `store_model_in_db`, also stored, are managed
  too. `scripts/check-db-settings.sh` now prints the names of every stored key; any name
  not among the `ConfigGeneralSettings` fields of the target is ignored after the
  upgrade. The proxy also logs one warning per ignored key at startup; check the first
  boot. **Checked 2026-12-17: all 12 stored keys are managed in v1.113.6**
  (`alerting`, `alerting_args`, `database_connection_pool_limit`,
  `database_connection_timeout`, `disable_env_credential_login`, `email_settings`,
  `enable_public_model_hub`, `health_check_interval`, `mcp_internal_ip_ranges`,
  `store_model_in_db`, `ui_access_mode`, `user_header_mappings`), so none stops
  applying. The same run showed no global `drop_params`, no string fallbacks, no failed
  migrations and no invalid indexes.
- **Rust router core** (v1.110, #50178): always on, and a config it declines fails at
  startup. It supports `usage-based-routing-v2`.
- **Migrations: 222 → 269**, none removed. (The first review counted 268; ghcr rebuilt
  the `v1.113.6` tag on 2026-12-17 03:43 UTC, digest `sha256:db53654f…`, proxy-extras
  0.4.123.post2, and `--check` on 2026-12-18 found 47 new. Re-reviewed that day: the
  result below still holds.) On pre-existing tables they only add
  columns (`ADD COLUMN IF NOT EXISTS`, nullable or with a default), including one on
  `LiteLLM_EndUserTable` (`spend_reset_window`). The customer-hierarchy renames and drops
  touch only tables those same migrations create. Two build indexes `CONCURRENTLY`.
  Upstream moved the source to `litellm/proxy-extras/`, but the image still installs into
  `python3.13/site-packages`, so `MIG_DIR` and `MIG_CMD` hold. `--check` proves it.
- **Non-root image** (v1.111, UID 65532): config loads from S3 into memory, and the ECS
  task sets no user.
- Not used here: the disk cache, MCP, guardrails, the `/watsonx`, `/langfuse` and
  `/typesafe` pass-through routes, FOCUS exports, client `vertex_location`.

**After the upgrade, also watch:**

- **Bedrock throttling.** Claude requests with no `max_tokens` now ask for the model's
  `max_output_tokens` (64k–128k on ours) instead of 4096 (v1.109). Bedrock quota
  reserves `max_tokens` up front. `DEFAULT_ANTHROPIC_CHAT_MAX_TOKENS` only covers models
  missing from the cost map, so it does not help here. If throttling rises, set a
  per-deployment `max_tokens`.
- **SSO sign-in** now links to an unlinked user only on an exact, verified email match
  (v1.111). `LITELLM_EMAIL_FALLBACK_LINKS_ANY_USER=true` restores the old behaviour.
- **Errors change class:** 401 and 404 become `AuthenticationError` and
  `NotFoundError`, and 403 becomes `PermissionDeniedError`. A stalled stream returns 408
  instead of 500.
- **Rollback is one-way in practice.** From v1.110, spend is charged through the
  `LiteLLM_SpendLogDelivery` queue. An older image ignores rows still pending there, so a
  rollback can lose their spend. Restore the snapshot rather than just swapping the image.

**Customer Management (v1.111+) is not a replacement for the Open WebUI budgets.** It
is a separate org → team → member hierarchy, identified by
`x-litellm-customer-org-alias` and member headers or JWT claims. It auto-registers
first-time members on the org's default budget, which is the gap the explicit
`budget_id` linking above works around. But without an Enterprise license it is capped
at 5 orgs, 5 teams per org and 5 members per team (#51687). Past the cap, requests still
work but new members are not tracked, so no budget applies. The existing end-user
customers keep working unchanged.

Fixes this brings that matter here:

- Redis connection count no longer climbs every 10 minutes (v1.113, #34871).
- About 40 KiB less worker memory growth per request (v1.110).
- Requests on pooled keep-alive connections no longer get dropped when workers recycle
  (v1.113, #53882).
- SSO no longer redirects to `http://` behind TLS (#52213), so `PROXY_BASE_URL` in
  `config.yaml` may no longer be needed. Leave it until that is verified.

#### drop_params

`drop_params` drops only what LiteLLM *knows* a model does not support. It does not
drop everything. For each request LiteLLM takes the OpenAI-standard parameters the
caller set and compares them with that provider's supported list for that model
(`get_supported_openai_params`). With `drop_params` off, any parameter missing from the
list fails with "does not support parameters: [...]". With it on, those parameters are
removed silently and the request goes ahead. Supported parameters are never dropped.
`user`, `stream`, `stream_options` and `max_retries` are never checked. Provider-specific
parameters LiteLLM doesn't treat as OpenAI-standard pass through either way.
`additional_drop_params: [...]` drops named parameters even when they are supported.

It can be set at three levels, and any one set to true wins: `litellm_settings.drop_params`
(global), a deployment's `litellm_params.drop_params`, or the request body. A global
`true` cannot be turned off for one model.

This repo sets it per model, not globally, because a global `true` cannot be turned
off for one model. Since 2026-12-17 the policy is broad but per model: on for every
Claude, GPT and newer Gemini deployment, which are the families whose parameter support
keeps changing upstream and which Claude Code and Codex send provider-specific settings
to. Off for the rest, so a mismatch there still fails loudly.

The cost is that dropping changes behaviour without saying so. For example, since
v1.108.24 `reasoning_effort: "none"` on Opus 5.5 and Fable returns 400 without
`drop_params`. With it, the parameter is dropped and the model thinks at its default
level, which is billed. When a user reports that a setting such as `temperature` has
no effect on one of these models, check whether LiteLLM is dropping it. The
v1.109 change that makes Claude Code and Codex honour `drop_params: false` applies only
when it is set to false explicitly. This repo leaves it unset.

### v1.113.6 → v1.113.7 (security patch)

Production went v1.113.6 → v1.113.7 on 2026-12-18 (task definition `:39`, snapshot
`litellm-db-pre-v1-113-7-20261218-160821`). This is a patch on the 1.113 stable line with
**no migrations** (269 → 269), so rolling back only means pointing the service at `:38`.

**Why:** key settings did not apply to a request whose `Content-Type` did not match its
body. A JSON body labeled `multipart/form-data`, for example, skipped the key's allowed
models and other key settings (#59549). Now such a request goes through the key's checks,
and a body that doesn't parse as its label returns 400. The patch also stops dropping
spend-log rows that have a wrongly typed field, and accepts JSON sent as UTF-16.

**Action items in the release notes, checked against this deployment on 2026-12-18:**

- **MCP OAuth** (internal hosts need `user_url_allowed_hosts`, no redirects, OpenAPI
  tools reach internal hosts only when allowed, and the `user_url_validation: false`
  escape hatch): no MCP servers are configured, so none applies. The two sets of notes
  disagree on where `user_url_validation` goes: the docs page says `general_settings`,
  the GitHub release says `litellm_settings`. Check which is right before relying on it.
- **Custom code guardrails** (plain values, no `user_api_key_auth`, no guardrail cost on
  failed requests): no guardrails are configured.
- **`Content-Type` must match the body:** the middleware sends `application/json` with
  JSON, and so do Open WebUI and the OpenAI and Anthropic SDKs. A mislabeled request now
  gets 400, 401 or 403.

**Checked after the upgrade:** 3/3 tasks on `:39` and both target groups healthy, 67
models with `drop_params` on 37. Chat completions returned 200 on `claude-sonnet-5-5`,
`gpt-5.5`, `gpt-6.2-sol`, `gemini-4-neon` and `gemini-4-argon` (with `temperature`), and
`reasoning_effort: "none"` returned 200 on `claude-opus-5-5`, `claude-fable-5` and
`claude-fable-5-1` (`claude-fable-5-2` still returns 403, see above). Streaming worked
through the gateway and the middleware, `/v1/messages/count_tokens` returned 200 and
`/customer/list` returned 50 rows. A JSON body labeled `multipart/form-data` returned
400. No errors in the logs apart from those test requests.

## Checking the live gateway

- **Admin API:** export an admin key as `LITELLM_ADMIN_KEY` in the shell. Don't paste it
  into chat or into files in the repo. `GET /model/info` returns full `litellm_params`,
  including `drop_params` and `rpm`. The read-only admin MCP and `/v2/model/info` hide
  them. `/config/list` returns only UI-managed keys, so use `scripts/check-db-settings.sh`
  to see every stored setting name.
- **Model changes take effect within about 30 seconds**
  (`PROXY_CONFIG_RELOAD_INTERVAL_SECONDS`). Re-read after that before deciding a change
  failed.
- **Spend logs** (`/spend/logs/v2`) need `start_date` and `end_date`. The end date is
  exclusive, so a single day is `start_date=D&end_date=D+1`. Results stop at 10,000
  rows (about one day). Rows can contain raw control characters, which `jq` rejects;
  parse them with Python's `json.loads(..., strict=False)`. Request bodies are not
  stored, so parameter usage can't be read from them.
- **Customer spend after an upgrade:** don't send test requests as a real customer.
  Take the end users active since the rollout from the spend logs, read
  `/customer/info` for each, and read it again a minute later.
- **Middleware streaming:** `POST /bedrock/model/<model>/converse-stream` goes to the
  middleware (target group `litellm-stack-3000`). Expect `messageStart`,
  `contentBlockDelta` events and `messageStop`.
- **Release notes:** read the curated pages at
  `https://docs.litellm.ai/release_notes/vX.Y.Z/vX-Y-Z.md` (`:::danger Breaking Changes`
  blocks), not the GitHub PR lists.
- **Shell gotchas:** zsh reads `$VAR:latest` as a modifier, so write `${VAR}:latest`.
  `check-db-settings.sh` embeds Python in `$(cat <<'EOF' …)`, where an apostrophe in a
  comment breaks the bash parse, so run `bash -n` after editing it.
- **Who runs what:** if an AI agent runs these checks, its auto mode blocks commands that
  change production (`upgrade-litellm.sh --to …`, `check-db-settings.sh`,
  `PATCH /model/{id}/update`). A person runs those and the agent reads the output.
  `--check`, read-only AWS calls and API reads are allowed.

## Known gaps

- Only the LiteLLM image is handled. The middleware image is unchanged and still
  deploys as `middleware:latest`, which is not pinned.
- ECS only. The EKS path in the stack is untouched.
- The migrations path is hardcoded to `python3.13` (still correct on v1.113.7). The
  script now aborts if either image lists no migrations there, rather than treating
  that as "nothing to apply".
- The migration task runs the target image's `prisma migrate deploy`. It does not
  recover a database already carrying a *failed* migration — if `--check` or the logs
  show one, resolve it before upgrading.
- *Resolved after the v1.108.31 upgrade:* the AWS provider was effectively unpinned
  and `.terraform.lock.hcl` was gitignored, so checkouts drifted. A plan from a checkout
  older than the one that last wrote the state failed with `Resource instance managed by
  newer provider version`. The repo now runs OpenTofu, commits a lock file for each
  stack, pins AWS `~> 6.75`, and locks state. See OPERATIONS.md, "Infrastructure
  tooling: OpenTofu". If the error comes back, run `tofu init -upgrade` and commit the
  new lock file.
- `tf-env.sh` duplicates the `TF_VAR_*` exports that `deploy.sh` does inline. Adding a
  stack variable means updating both; `tf-env.sh` fails loudly if the stack grows a
  required variable it does not export.
- **Follow-ups from the v1.113.6 upgrade:**
  - `upgrade-litellm.sh` defaults to `--to lts`. Off LTS, a bare `--check` resolves
    `lts` (v1.108.x) and reports a downgrade, so always pass `--to`. Change the default
    to `main-stable` or make the target mandatory. The LTS pilot ends 2026-12-31.
  - Split `middleware/requirements.txt` into a short `requirements.in` (the 14 packages
    actually used) and a generated, pinned `requirements.txt` (`pip-compile` or
    `uv pip compile`), and update it on a schedule. Test each update against a test
    endpoint (`converse` and `converse-stream`, see "Checking the live gateway") before
    pushing `latest`. The old `test-middleware-*.py` scripts were removed on 2026-12-18
    and are in git history if wanted.
    The pins hold back security fixes (`cryptography`, `urllib3`, `requests`,
    `aiohttp`, `PyJWT`), and the `python:3.11-slim` base image still floats.
  - `PROXY_BASE_URL` in `config/config.yaml` works around SSO redirecting to `http://`
    behind TLS, which upstream fixed in #52213. Test SSO without it before removing it.
  - `deepseek-v4-flash` returns its catalog-derived `model_info` fields
    (`litellm_provider`, `key`) inconsistently between reads. Look into it if spend or
    pricing for it looks wrong.
  - `claude-fable-5-2` needs its Bedrock Marketplace agreement accepted (see "Leaving
    LTS").
  - `litellm-migrate-admin:17` and `:19` are registered but unused, left by earlier
    runs. They can be deregistered.
