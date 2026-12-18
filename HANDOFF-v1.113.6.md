# Handoff: moving LiteLLM off LTS to v1.113.6

Status as of 2026-12-17. Branch `upgrade/v1.113.6`. Written so that a person or an AI
agent on a new machine can pick this up. Delete this file, or fold what is still useful
into UPGRADING.md, once the upgrade is done and merged.

The detailed reasoning is in UPGRADING.md, "Leaving LTS: v1.108.31 → v1.113.6".
This file covers where things stand, what to do next and how to work in this repo.

## Where things stand

**Update 2026-12-18: production is on v1.113.6 (task definition `:38`).** Next steps 1–4
are done; see UPGRADING.md, "Leaving LTS", for the result. What is left: accept the
Bedrock agreement for `claude-fable-5-2` (403 since before the upgrade), the follow-ups
below, and the PR. The rest of this file is the prep as written on 2026-12-17.

Already changed in production (before the upgrade, safe on v1.108.31):

- **`drop_params: true` on 31 more model deployments**: the seven Gemini models that
  reject sampling parameters from v1.109, the 10 remaining Claude models and all 14 GPT
  models on any host. 37 of 67 deployments have it now. It was set through
  `PATCH /model/{id}/update` and verified by re-reading all 67 models against a
  snapshot.
- **`middleware:latest` in ECR is now `sha256:0634fb65…`**: the empty-`choices` guard,
  with dependencies pinned to the running image. Verified by pulling it back: the
  packages match the running image (`sha256:daaf509e…`, built 2026-09-17) exactly. The
  running tasks still use the September image. The upgrade rollout starts new tasks,
  and they pull `latest`.
- An earlier unpinned push (`sha256:2e9c68b6…`) carried unplanned dependency upgrades.
  It is untagged now and nothing runs it. Don't re-tag it.

Checked and clear (details in UPGRADING.md):

- All 12 stored `general_settings` keys are managed in v1.113.6, so none is dropped.
- No deployment sets `rpm` or `tpm`.
- `usage-based-routing-v2` is supported by the Rust router, which is mandatory from
  v1.110.
- Migrations 222 → 269 (the tag was rebuilt; re-reviewed 2026-12-18). On existing tables they only add columns.
- The Open WebUI repo's scripts need no change.
- The database check (`scripts/check-db-settings.sh`) was clean.

Commits on the branch (not merged):

1. OPERATIONS.md: OpenTofu re-initialization steps in the right order
2. Middleware empty-`choices` guard and the v1.113.6 plan in UPGRADING.md
3. Live-gateway findings, and `check-db-settings.sh` printing stored setting names
4. The `drop_params` policy
5. The stored-settings result
6. Pinned `middleware/requirements.txt`, and the Open WebUI result
7. This file

## Next steps

1. `./upgrade-litellm.sh --check` (read-only). Expect:
   - 222 → 269 migrations (47 new, none removed);
   - a warning that v1.113.6 is not what `lts` points at, which is expected;
   - the migrations path check passing (python3.13).

   Stop if it reports a downgrade, failed migrations, or a different migration count.
2. `./upgrade-litellm.sh --to v1.113.6 --yes`. `--yes` is needed when it is run without
   a terminal, because the confirmation prompt has no input there.
3. After the rollout, check the "After an upgrade" list in UPGRADING.md, plus:
   - The first boot log of `/ecs/litellm-stack-litellm` has **no** warnings about
     ignored `general_settings` keys.
   - A chat completion works on a Claude, a GPT and a Gemini 4 model. Include one
     Gemini call with `temperature` set: with `drop_params` it should return 200.
   - `reasoning_effort: "none"` still returns 200 on `claude-opus-5-5` and the three
     Fable models.
   - Streaming works through the middleware (target group `litellm-stack-3000`).
   - Open WebUI per-person budgets still apply. A customer's spend should move after a
     request.
   - Over the next days, watch Bedrock throttling: Claude requests without `max_tokens`
     now reserve 64k–128k output tokens.
4. Record the result the way earlier upgrades were recorded:
   - "Production went v1.108.31 → v1.113.6 on <date> (task definition `:38`, snapshot
     <name>)" in UPGRADING.md;
   - `LITELLM_VERSION` and the example versions in `.env.template` and in the
     `upgrade-litellm.sh` header;
   - your local `.env`.

   Then push the branch and open the PR.

**Rollback:** restore the pre-upgrade database snapshot that the script takes. Don't
just swap the image back. From v1.110, spend goes through the
`LiteLLM_SpendLogDelivery` queue, which v1.108 ignores. The 47 migrations are additive,
but treat the move as one-way.

## Follow-ups (separate PRs, after the upgrade)

- **`upgrade-litellm.sh` defaults to `--to lts`.** Off LTS, a bare `--check` resolves
  `lts` (v1.108.x) and reports a downgrade. Change the default to `main-stable` or make
  an explicit target mandatory. Also, the LTS pilot ends 2026-12-31 and upstream hasn't
  said what follows.
- **Split `middleware/requirements.txt`** into a short `requirements.in` (the 14
  packages actually used) and a generated, pinned `requirements.txt` (`pip-compile` or
  `uv pip compile`). Update it on a schedule; see the trade-offs below.
- **`PROXY_BASE_URL` in `config/config.yaml`** was a workaround for SSO redirecting to
  `http://` behind TLS, fixed upstream in #52213. Test SSO without it before removing
  it.
- **`deepseek-v4-flash`** returns its catalog-derived `model_info` fields
  (`litellm_provider`, `key`) inconsistently between reads. This is not caused by the
  upgrade prep. Look into it if spend or pricing for it looks wrong.

## Trade-offs behind the decisions

### Leaving LTS for v1.113.6

- **For:**
  - fixes that matter here: Redis connections no longer climb, about 40 KiB less memory
    growth per request, no dropped keep-alive requests, the SSO redirect fix;
  - new limits and caching: per-key and per-team input/output token limits, semantic
    cache settings per key and team, a `rate_limited_by` header on 429s;
  - the LTS pilot ends 2026-12-31, so staying on `lts` may not be possible anyway.
- **Against:**
  - five minor releases at once (v1.109 to v1.113);
  - 47 migrations, which makes a rollback a snapshot restore;
  - faster upstream change from here on, with no backport line;
  - behaviour changes such as larger default Claude `max_tokens` and stricter parameter
    checks.
- **Not a reason to move:** Customer Management (v1.111+) is capped at 5 orgs, 5 teams
  per org and 5 members per team without an Enterprise license. That is unusable for
  Open WebUI's per-person budgets, which stay on the existing end-user customers.

### `drop_params` per model, broadly applied

`drop_params` drops only the OpenAI-standard parameters that LiteLLM believes a model
doesn't support. Everything else is sent as is.

- **For:**
  - no 400s when clients such as Claude Code, Codex or Open WebUI send settings a model
    doesn't take;
  - it absorbs upstream parameter-support changes across releases.
- **Against:**
  - silent: a dropped `temperature` or `reasoning_effort` gets no error, and a dropped
    `reasoning_effort: "none"` leaves the model thinking, which is billed;
  - it relies on LiteLLM's list of what each model supports, which can be wrong.
- **Why per model rather than global:** a global `true` can't be turned off for one
  model, and the families left out still fail loudly. New Claude, GPT and Gemini 3.6+
  deployments need `drop_params: true` when they are added.

### Pinned middleware dependencies

- **For:**
  - a rebuild reproduces what is running;
  - one change at a time, so a middleware problem after the upgrade is not the
    dependencies;
  - rebuilding an old commit gives the old image;
  - dependency updates become reviewed diffs.
- **Against:**
  - security fixes (`cryptography`, `urllib3`, `requests`, `aiohttp`, `PyJWT`) no
    longer arrive with a rebuild;
  - `pip freeze` pins all 52 transitive packages and hides the 14 real dependencies;
  - the `python:3.11-slim` base image still floats;
  - updates come in big jumps if nobody schedules them.
- **Plan:** keep the pins through the upgrade, then do the `requirements.in` split and
  regular, tested updates, using the `test-middleware-*.py` scripts against a test
  endpoint before pushing `latest`.

## Working notes for the next agent

- **Who runs what:** the AI agent's auto mode blocks commands that change production
  (`upgrade-litellm.sh --to …`, `check-db-settings.sh`, `PATCH /model/{id}/update`). The
  human runs those with `! <command>`, and the agent reads the output. `--check`,
  read-only AWS calls and API reads are allowed. AWS access is SSO, so expect to
  re-login per session.
- **Admin API access:** export an admin key as `LITELLM_ADMIN_KEY` in the shell that
  starts the agent. Don't paste keys into chat or files in the repo.
  - `GET /model/info` returns full `litellm_params`, including `drop_params` and `rpm`.
  - The read-only admin MCP and `/v2/model/info` hide them.
  - `/config/list` returns only UI-managed keys, so it can't show stray stored
    settings. `check-db-settings.sh` prints all stored key names instead.
- **Model changes take effect within about 30 seconds**
  (`PROXY_CONFIG_RELOAD_INTERVAL_SECONDS`). Re-read after that before calling a change
  failed.
- **Spend logs** (`/spend/logs/v2`) need `start_date` and `end_date` and stop at 10,000
  rows, which covers about one day. Request bodies are not stored, so parameter usage
  can't be read from them.
- **Release notes:** read the curated pages at
  `https://docs.litellm.ai/release_notes/vX.Y.Z/vX-Y-Z.md` (`:::danger Breaking
  Changes` blocks), not the GitHub PR lists. Upstream source moved under
  `litellm/proxy-extras/…` and `litellm/proxy/…`, but the image layout is unchanged.
- **Shell gotchas found here:**
  - zsh reads `$VAR:latest` as a modifier, so write `${VAR}:latest`.
  - `check-db-settings.sh` embeds Python in `$(cat <<'EOF' …)`, where an apostrophe in a
    comment breaks the bash parse. Run `bash -n` after editing it.
- **OpenTofu:** this checkout runs `tofu` only. For a fresh checkout, follow
  OPERATIONS.md: log-bucket stack first (`TF_VAR_name=log-bucket-stack`), then
  `source ./tf-env.sh`, then the main stack. A plan that wants to replace the task
  definition usually means `LITELLM_VERSION` in `.env` is stale.
- **Middleware deploys** with `cd middleware && ./docker-build-and-deploy.sh middleware
  arm`. Docker must be running. It only pushes `latest`; running tasks pick it up when
  they are replaced.
