# Operating notes for this deployment

State that a fresh clone plus `tofu apply` does **not** reproduce. `.env` is
gitignored and some settings are stored in the database rather than in
`config/config.yaml`; this file records what is different and why.

Security gaps and their remediation are tracked privately, not here.

## Infrastructure tooling: OpenTofu

This fork runs **OpenTofu** (`tofu`, 1.13 or later), not Terraform. Every script calls
`tofu`, and each stack has `required_version = ">= 1.13"`. The directories still have
`terraform` in their names, and the AWS Implementation Guide the README links to still
says Terraform. Read `terraform` there as `tofu`.

**Use only one tool.** Both can read the state, but running both caused the failure on
2026-12-16. A `tofu` run had written state with a newer AWS provider, and a checkout on
Terraform with an older provider then failed to plan (`Resource instance managed by
newer provider version`). Don't run `terraform` against these stacks.

What keeps every checkout in step:

- **Committed `.terraform.lock.hcl` in each stack.** These pin exact provider versions,
  with hashes for every platform. Change versions on purpose with `tofu init -upgrade`,
  run a plan, and commit the new lock file.
- **Provider constraints** in each stack's `terraform {}` block: AWS `~> 6.75`, plus
  helm, kubernetes, random, time and tls in `litellm-terraform-stack`.
- **State locking.** Each S3 backend sets `use_lockfile = true`, which writes a `.tflock`
  object next to the state for the duration of a run. A second concurrent run waits
  (`-lock-timeout`) or fails instead of overwriting. If a run is killed and a lock stays
  behind, remove it with `tofu force-unlock <id>`, and only after confirming no run is
  active.

State lives in `s3://umbc-litellm-production-doit/` as `terraform-unified.tfstate`
(main stack) and `terraform-log-bucket.tfstate`. Bucket versioning should be on, so a
bad write can be rolled back. Check it with
`aws s3api get-bucket-versioning --bucket umbc-litellm-production-doit`.

Setting up a new checkout, or one last initialized with Terraform:

```sh
# 1. Log-bucket stack first: tf-env.sh reads its LogBucketArn output, so sourcing
#    tf-env.sh fails until this stack is initialized.
cd litellm-s3-log-bucket-terraform
rm -rf .terraform                     # local cache only; the state in S3 is untouched
tofu init -reconfigure -backend-config=backend.hcl
TF_VAR_name=log-bucket-stack tofu plan   # must report "No changes"
cd ..

# 2. Main stack.
source ./tf-env.sh                    # check the version it prints matches what is deployed
cd litellm-terraform-stack
rm -rf .terraform
tofu init -reconfigure -backend-config=backend.hcl
tofu plan                             # must report "No changes" before you apply anything
```

`init` needs AWS credentials (it reads the state from S3) but no `TF_VAR_*` values.
`plan` needs the variables. The log-bucket stack takes only `name`, and it must be
`log-bucket-stack`, the value `deploy.sh` uses. `tf-env.sh` sets `litellm-stack`, which
belongs to the main stack and makes the log-bucket plan show a tag change.

If the main-stack plan wants to replace `aws_ecs_task_definition.litellm`, check
`LITELLM_VERSION` in `.env` first. A stale `.env` makes the plan roll the running
version back, and the diff doesn't show this because `container_definitions` is
marked sensitive. After every upgrade, set `.env` to the version that was deployed.

If `backend.hcl` is missing, write it with the bucket, key and region above, which is
what `deploy.sh` does.

Do not enable OpenTofu state encryption without planning for it. Unencrypted state can
still be read by Terraform, which is the rollback path if OpenTofu ever has to be
abandoned.

## Settings held in the database, not in config.yaml

`config/config.yaml` has **no `general_settings` block**. All of it lives in the
`LiteLLM_Config` table under `param_name = 'general_settings'`, which keeps it editable
from the Admin UI by every administrator without sharing values in a committed file.

Precedence matters. `litellm/proxy/config_resolvers/settings_rules.py` resolves
`general_settings` as *config wins*: any key `config.yaml` declares becomes
config-owned, can no longer be changed from the UI, and the stored value is ignored.
So **adding a `general_settings` block to `config.yaml` silently freezes whichever
keys it names.** Prefer the database for this section.

The proxy re-reads database config every `PROXY_CONFIG_RELOAD_INTERVAL_SECONDS`
(default 30), so database-side changes take effect without a restart or deploy.

| Key | Value | Set |
|---|---|---|
| `disable_env_credential_login` | `true` | 2026-10-01 |
| `user_header_mappings` | `[{"header_name": "X-OpenWebUI-User-Email", "litellm_user_role": "customer"}]` | 2026-12-09 |

**Re-apply these after standing up any new environment** — they are not in version
control and a fresh deploy does not set them. `disable_env_credential_login` turns off
UI sign-in with the environment credentials; database users with their own passwords
are unaffected, and the master key keeps working over the API either way.

`user_header_mappings` turns the email Open WebUI forwards on every request into a
LiteLLM customer, which is what the per-person budget below hangs on. Without it, Open
WebUI traffic still works but nobody is capped. `/config/update` merges per key, so
re-apply it alone without restating the other settings:

```sh
curl -s -X POST "$LITELLM_URL/config/update" -H "Authorization: Bearer $LITELLM_ADMIN_KEY" \
  -H 'Content-Type: application/json' \
  -d '{"general_settings":{"user_header_mappings":[{"header_name":"X-OpenWebUI-User-Email","litellm_user_role":"customer"}]}}'
```

## Open WebUI per-person budgets

Open WebUI users share one key and are capped per person as customers. All of this is
database state:

| Object | Setting |
|---|---|
| Budget `openwebui-default` | $20 per month |
| Team `OpenWebUI` | the models Open WebUI users get; $100/day overall |
| Key `open-webui-shared` | team `OpenWebUI`, models `all-team-models`, **Default Customer Budget** `openwebui-default` |
| Customers | one per Open WebUI user, id = their email, `budget_id` = `openwebui-default` |

Two things that are not obvious:

- **Link every customer to the budget explicitly.** The key's Default Customer Budget is
  applied in memory only; a customer LiteLLM creates on first use keeps `budget_id` null,
  and the budget reset job skips those rows, so the person would hit the cap once and stay
  blocked. The Open WebUI repo's `provision_user.py` and `scripts/backfill-customers.py`
  create the linked rows. The key default is only a backstop.
- **Keep the default on the key, not in `litellm_settings.max_end_user_budget_id`.** A
  global default applies to every customer id from every key, and this proxy already has
  thousands of customer ids from clients that send the OpenAI `user` field (Claude Code
  session ids, for example). They would all be capped.

Rotating `open-webui-shared` means re-setting its team and Default Customer Budget on the
new key (Regenerate Key is Enterprise-only), then updating the key on the Open WebUI admin
connection. Customers and their spend are unaffected.

## Sizing that differs from `.env.template`

`.env` is gitignored, so these are invisible to a clone. `.env.template` intentionally
keeps the smaller upstream defaults for a fresh deploy.

| Setting | `.env.template` | Production |
|---|---|---|
| `RDS_ALLOCATED_STORAGE_GB` | 20 | **100** |
| `RDS_INSTANCE_CLASS` | db.t3.small | db.t3.medium |

RDS storage **autoscaling is intentionally off** (`max_allocated_storage` is unset in
`litellm-terraform-stack/modules/base/rds.tf`). Storage is a fixed 100 GB with no
safety net, so watch `FreeStorageSpace`. AWS will not accept another storage change
within ~6 hours of the last one, so size in one step rather than nudging upward.

Spend logs are retained for **at least a year** (deliberate, for billing and audit),
and no retention policy is set.

## Junk rows in the daily spend tables

LiteLLM writes a row to `LiteLLM_DailyUserSpend` and `LiteLLM_DailyTeamSpend` for
every *failed* request, including ones rejected for an invalid API key, and each
distinct bad key becomes its own row. A key-guessing burst therefore inflates these
tables by one row per attempt. The Usage page aggregates them, so enough junk makes
it time out and fall back to fetching hundreds of pages one by one.

v1.108.21 stops recording failed requests as zero-cost spend and daily-usage rows
(upstream PR #54608), which should end new junk of this kind. Confirm it after the
upgrade before relying on it.

That happened in September–October 2026 and the junk was deleted on 2026-10-13. The
WAF rule `RateLimit-ModelsList` (`modules/base/waf.tf`) now throttles the endpoint the
traffic used. If junk builds up again, this predicate removes it and nothing else:

```sql
-- known keys: every key ever issued, live or deleted
WITH known AS (
  SELECT token FROM "LiteLLM_VerificationToken" WHERE token IS NOT NULL
  UNION
  SELECT token FROM "LiteLLM_DeletedVerificationToken" WHERE token IS NOT NULL)
DELETE FROM "LiteLLM_DailyUserSpend" s       -- and the same for "LiteLLM_DailyTeamSpend"
WHERE s.spend = 0
  AND s.successful_requests = 0
  AND s.date < to_char(current_date, 'YYYY-MM-DD')
  AND NOT EXISTS (SELECT 1 FROM known k WHERE k.token = s.api_key);
```

Snapshot first, run it in a transaction, and confirm that `SUM(spend)` and
`SUM(successful_requests)` are unchanged before committing. Do **not** drop the
`spend = 0` / `successful_requests = 0` conditions: unknown-key rows that carry real
spend exist (most likely master-key traffic, which has no virtual-key row). Run it
the way UPGRADING.md describes one-off database access.
