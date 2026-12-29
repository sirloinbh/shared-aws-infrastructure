#!/usr/bin/env bash
# Prints the import IDs that AWS made itself, for the lost-state recovery in docs/operations.md section 4 (#194).
# It only reads. Run it from the repo root, in Git Bash, WSL or Linux bash:
#
#   bash scripts/recovery-ids.sh workout-personal [--skip <part>[,<part>...]] > imports-ids.local.tf
#
# --skip leaves out a part that was merged but never applied, so that it does not exist in AWS. Parts: dnssec,
# guardduty, security-alerts, cost. Check in the console that it does not exist before you skip it. A skipped
# part has no entry in the output, so delete its import blocks from imports.local.tf too.
# The two Cost Explorer lookups (part cost) are paid API requests, 0.01 USD each. All others are free.
#
# The output is used by imports.local.tf (a copy of imports.tf.example). It holds the alert email addresses and
# the account ID, so it is git-ignored: never commit it or paste it anywhere.
# Every other import ID is a name from the configuration and is written in imports.tf.example.
# If a lookup is refused or finds nothing, or more than one, the script says so and stops: an ID left out would make
# Terraform create a second copy, and a second DNSSEC key breaks the signed domain.
set -euo pipefail
shopt -s inherit_errexit # without it a failure inside $(...) would not stop the script

REGION="ap-northeast-2"
ROOT_DOMAIN="daysofme.com"
TF_USER="terraform-workout"
PROFILE="${1:-}"
SKIP=","

fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
case "$PROFILE" in "" | -* | default) fail "usage: recovery-ids.sh <personal profile>, never the default profile" ;; esac
if [ $# -gt 1 ]; then
  [ $# -eq 3 ] && [ "$2" = --skip ] || fail "usage: recovery-ids.sh <personal profile> [--skip <part>[,<part>...]]"
  SKIP=",$3,"
  for part in ${3//,/ }; do
    case "$part" in dnssec | guardduty | security-alerts | cost) ;; *) fail "unknown part: $part" ;; esac
  done
fi
wanted() { [[ "$SKIP" != *",$1,"* ]]; }
# The Windows aws program ends lines with CR LF.
read_aws() { aws "$@" --profile "$PROFILE" --output text | tr -d '\r'; }
# one <what> <value>: the value, only if it is exactly one word.
one() {
  [[ "$2" =~ ^[^[:space:]]+$ && "$2" != None ]] || fail "$1: expected exactly one, got: ${2:-nothing}"
  printf '%s' "$2"
}

caller=$(read_aws sts get-caller-identity --query Arn) || fail "cannot read the caller of profile $PROFILE"
[[ "$caller" == *":user/$TF_USER" ]] || fail "profile $PROFILE is not the user $TF_USER"
account=$(cut -d: -f5 <<<"$caller")

# "<email>" = "<subscription ARN>" lines. An unconfirmed subscription has no ARN and cannot be imported.
subscriptions() {
  local rows email arn
  rows=$(read_aws sns list-subscriptions-by-topic --region "$1" --topic-arn "arn:aws:sns:$1:$account:$2" \
    --query "Subscriptions[?Protocol=='email'].[Endpoint,SubscriptionArn]")
  while IFS=$'\t' read -r email arn; do
    [ -n "$email" ] || continue
    if [[ "$arn" == arn:* ]]; then printf '      "%s" = "%s"\n' "$email" "$arn"
    else echo "NOTE a subscription of $2 in $1 is not confirmed ($arn); the plan will add it" >&2; fi
  done <<<"$rows"
}
# "<rule>" = "<target ID>" lines. The rule names are the keys in security-alerts.tf.
targets() {
  local region=$1 rule id
  shift
  for rule in "$@"; do
    id=$(read_aws events list-targets-by-rule --region "$region" --rule "sirloinbh-security-$rule" --query 'Targets[].Id')
    id=$(one "target of rule $rule in $region" "$id")
    printf '      "%s" = "%s"\n' "$rule" "$id"
  done
}
# Each part is looked up in full before anything is printed, so a failure leaves an empty file.
out=""
if wanted dnssec; then
  zone=$(read_aws route53 list-hosted-zones --query "HostedZones[?Name=='$ROOT_DOMAIN.' && Config.PrivateZone==\`false\`].Id")
  zone=$(one "hosted zone of $ROOT_DOMAIN" "$zone")
  zone=${zone##*/}
  kms=$(read_aws route53 get-dnssec --hosted-zone-id "$zone" --query "KeySigningKeys[?Name=='sirloinbh_ksk'].KmsArn")
  kms=$(one "KMS key of the key signing key" "$kms")
  out+="    dnssec_kms_key_id = \"${kms##*/}\""$'\n'
fi
if wanted guardduty; then
  detector=$(read_aws guardduty list-detectors --region "$REGION" --query DetectorIds)
  detector=$(one "GuardDuty detector" "$detector")
  out+="    guardduty_detector_id = \"$detector\""$'\n'
fi
if wanted cost; then
  monitor=$(read_aws ce get-anomaly-monitors --region us-east-1 --query "AnomalyMonitors[?MonitorName=='workout-memo-services'].MonitorArn")
  monitor=$(one "cost anomaly monitor" "$monitor")
  anomaly_sub=$(read_aws ce get-anomaly-subscriptions --region us-east-1 --query "AnomalySubscriptions[?SubscriptionName=='workout-memo-daily'].SubscriptionArn")
  anomaly_sub=$(one "cost anomaly subscription" "$anomaly_sub")
  out+="    cost_anomaly_monitor_arn = \"$monitor\""$'\n'"    cost_anomaly_subscription_arn = \"$anomaly_sub\""$'\n'
fi
lines=$(subscriptions "$REGION" sirloinbh-uptime-alerts)
out+="    uptime_subscriptions = {"$'\n'"$lines"$'\n'"    }"$'\n'
if wanted security-alerts; then
  lines=$(subscriptions us-east-1 sirloinbh-security)
  out+="    security_global_subscriptions = {"$'\n'"$lines"$'\n'"    }"$'\n'
  lines=$(subscriptions "$REGION" sirloinbh-security)
  out+="    security_regional_subscriptions = {"$'\n'"$lines"$'\n'"    }"$'\n'
  lines=$(targets us-east-1 trail-tamper root-signin signin-without-mfa access-key-or-user iam-policy-change)
  out+="    security_global_targets = {"$'\n'"$lines"$'\n'"    }"$'\n'
  lines=$(targets "$REGION" trail-tamper guardduty-finding access-analyzer-finding trail-bucket-change)
  out+="    security_regional_targets = {"$'\n'"$lines"$'\n'"    }"$'\n'
fi

printf '# Made by scripts/recovery-ids.sh. Holds email addresses: do not commit, delete after the recovery.\n'
printf 'locals {\n  recovered = {\n%s  }\n}\n' "$out"
