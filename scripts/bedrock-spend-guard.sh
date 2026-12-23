#!/bin/bash
# Minutes-fast email alerts on daily Amazon Bedrock spend in this account. See
# OPERATIONS.md, "Bedrock spend cap".
#
#   scripts/bedrock-spend-guard.sh apply     create or update everything below (safe to re-run)
#   scripts/bedrock-spend-guard.sh status    today's spend and the alert subscribers
#
# What apply sets up:
#   * SNS topic <name>-bedrock-spend-alerts, with the email subscribers listed in .env.
#     AI budgets deliver to SNS within minutes; their own email is a once-a-day digest.
#   * AI cost budget <name>-bedrock-daily-cap: daily (resets 00:00 UTC), public
#     on-demand price, token-priced Bedrock inference by any caller in this account,
#     Mantle included. AWS updates it within minutes. Alerts at 50%, 80% and 100%.
#
# This only alerts. The hard stop is the Budgets "Block Amazon Bedrock" action, which
# AWS allows only on an AI budget in the organization's management account (budgets in
# member accounts can't have actions). OPERATIONS.md describes that budget.
#
# Why a script and not tofu: neither the AWS provider (6.75) nor CloudFormation can
# create AI cost budgets yet (no PublicOnDemandCost metric). Move this into the stack
# once one of them can.
#
# Settings, from .env:
#   BEDROCK_SPEND_ALERT_EMAILS  space-separated addresses (required for apply)
#   BEDROCK_DAILY_LIMIT_USD     default 1000; keep it equal to the management-account block
#
# Requires: aws, jq. Run with credentials for the LiteLLM account.

set -Eeuo pipefail

REPO_ROOT="$(cd "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -f "$REPO_ROOT/.env" ]; then
    set -a
    # shellcheck disable=SC1091
    source "$REPO_ROOT/.env"
    set +a
fi

NAME="litellm-stack"                       # TF_VAR_name, as set by deploy.sh and tf-env.sh
LIMIT_USD="${BEDROCK_DAILY_LIMIT_USD:-1000}"
EMAILS="${BEDROCK_SPEND_ALERT_EMAILS:-}"

TOPIC_NAME="${NAME}-bedrock-spend-alerts"
BUDGET_NAME="${NAME}-bedrock-daily-cap"
ALERT_PERCENTS="50 80 100"

ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
REGION="$(aws configure get region || echo us-east-1)"
TOPIC_ARN="arn:aws:sns:${REGION}:${ACCOUNT}:${TOPIC_NAME}"

log() { printf '%s\n' "$*" >&2; }

apply() {
    [ -n "$EMAILS" ] || { log "Set BEDROCK_SPEND_ALERT_EMAILS in .env first."; exit 1; }
    log "Account $ACCOUNT, region $REGION, alert limit \$${LIMIT_USD}/day"

    # --- SNS topic that AWS Budgets publishes to ---
    aws sns create-topic --name "$TOPIC_NAME" >/dev/null
    aws sns set-topic-attributes --topic-arn "$TOPIC_ARN" --attribute-name Policy \
        --attribute-value "$(jq -nc --arg t "$TOPIC_ARN" --arg a "$ACCOUNT" '{
            Version: "2012-10-17",
            Statement: [{Sid: "BudgetsPublish", Effect: "Allow",
               Principal: {Service: "budgets.amazonaws.com"}, Action: "sns:Publish", Resource: $t,
               Condition: {StringEquals: {"aws:SourceAccount": $a}}}]}')"
    # One "endpoint<TAB>subscription-arn" line per subscriber; compare whole addresses.
    subs="$(aws sns list-subscriptions-by-topic --topic-arn "$TOPIC_ARN" --output json \
        | jq -r '.Subscriptions[] | "\(.Endpoint)\t\(.SubscriptionArn)"')"
    for e in $EMAILS; do
        if cut -f1 <<<"$subs" | grep -qxF -- "$e"; then
            log "  email $e already subscribed (or pending confirmation)"
        else
            aws sns subscribe --topic-arn "$TOPIC_ARN" --protocol email --notification-endpoint "$e" >/dev/null
            log "  email $e subscribed: they must click the confirmation link AWS sends"
        fi
    done
    # Remove subscribers no longer listed in .env. SNS can't delete a subscription that
    # is still pending confirmation; it drops those itself after 48 hours.
    while IFS=$'\t' read -r endpoint arn; do
        [ -n "$endpoint" ] || continue
        if tr ' ' '\n' <<<"$EMAILS" | grep -qxF -- "$endpoint"; then continue; fi
        if [ "$arn" = "PendingConfirmation" ]; then
            log "  email $endpoint is no longer listed but unconfirmed: SNS deletes it within 48 hours (don't confirm it)"
        else
            aws sns unsubscribe --subscription-arn "$arn"
            log "  email $endpoint unsubscribed"
        fi
    done <<<"$subs"

    # --- The AI cost budget and its alerts. AWS requires this exact filter shape for AI
    # budgets: a RECORD_TYPE=Usage clause plus the usage type group being budgeted. ---
    budget="$(jq -nc --arg n "$BUDGET_NAME" --arg l "$LIMIT_USD" '{
        BudgetName: $n, BudgetType: "COST", TimeUnit: "DAILY",
        BudgetLimit: {Amount: $l, Unit: "USD"}, Metrics: ["PublicOnDemandCost"],
        FilterExpression: {And: [
            {Dimensions: {Key: "RECORD_TYPE", Values: ["Usage"], MatchOptions: ["CONTAINS"]}},
            {Dimensions: {Key: "USAGE_TYPE_GROUP", Values: ["Bedrock: Inference Model (Token)"]}}]}}')"
    sns_sub="$(jq -nc --arg t "$TOPIC_ARN" '[{SubscriptionType: "SNS", Address: $t}]')"
    if aws budgets describe-budget --account-id "$ACCOUNT" --budget-name "$BUDGET_NAME" >/dev/null 2>&1; then
        aws budgets update-budget --account-id "$ACCOUNT" --new-budget "$budget"
        log "  updated budget $BUDGET_NAME"
    else
        aws budgets create-budget --account-id "$ACCOUNT" --budget "$budget"
        log "  created budget $BUDGET_NAME"
    fi
    have="$(aws budgets describe-notifications-for-budget --account-id "$ACCOUNT" \
        --budget-name "$BUDGET_NAME" --query 'Notifications[].Threshold' --output text)"
    for pct in $ALERT_PERCENTS; do
        if grep -qw -- "$pct" <<<"$have"; then continue; fi
        aws budgets create-notification --account-id "$ACCOUNT" --budget-name "$BUDGET_NAME" \
            --notification "NotificationType=ACTUAL,ComparisonOperator=GREATER_THAN,Threshold=${pct},ThresholdType=PERCENTAGE" \
            --subscribers "$sns_sub"
        log "  added ${pct}% alert"
    done
    log "Done. Check with: $0 status"
}

status() {
    aws budgets describe-budget --account-id "$ACCOUNT" --budget-name "$BUDGET_NAME" --output json \
        | jq -r '.Budget | "Budget \(.BudgetName): limit \(.BudgetLimit.Amount) USD/day",
            "  spend today: \(.SpendSummary.TotalSpend.Amount // .CalculatedSpend.ActualSpend.Amount // "n/a") USD (updated \(.SpendSummary.TotalSpend.LastUpdatedTime // .SpendSummary.LastUpdatedTime // .LastUpdatedTime // "n/a"))"'
    aws sns list-subscriptions-by-topic --topic-arn "$TOPIC_ARN" \
        --query 'Subscriptions[].[Endpoint,SubscriptionArn]' --output text \
        | awk '{print "  alert email " $1 ($2 == "PendingConfirmation" ? " (NOT CONFIRMED)" : "")}'
}

case "${1:-}" in
    apply) apply ;;
    status) status ;;
    *) log "usage: $0 apply|status"; exit 2 ;;
esac
