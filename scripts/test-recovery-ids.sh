#!/usr/bin/env bash
# Local test of recovery-ids.sh (#194): run with `bash scripts/test-recovery-ids.sh`.
# A fake `aws` comes first in PATH, so no AWS call is made. The IDs and addresses below are made up.
# CI does not run it (the shared CI has no test step); `bash -n` still checks its syntax.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/recovery-ids-test-194.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
cat > "$work/bin/aws" <<'FAKE'
#!/usr/bin/env bash
case "$2" in
  get-caller-identity) printf 'arn:aws:iam::000000000000:user/%s\r\n' "${CALLER:-terraform-workout}" ;;
  list-hosted-zones) printf '/hostedzone/ZFAKE\r\n' ;;
  get-dnssec) [ "$MODE" = nokey ] || printf 'arn:aws:kms:us-east-1:000000000000:key/fake-key-id\r\n' ;;
  list-detectors) printf 'fakedetector\r\n' ;;
  get-anomaly-monitors) printf 'arn:aws:ce::000000000000:anomalymonitor/fake\r\n' ;;
  get-anomaly-subscriptions) printf 'arn:aws:ce::000000000000:anomalysubscription/fake\r\n' ;;
  list-subscriptions-by-topic)
    printf 'you@example.com\tarn:aws:sns:x:000000000000:t:fake\r\n'
    [ "$MODE" != pending ] || printf 'new@example.com\tPendingConfirmation\r\n' ;;
  list-targets-by-rule)
    [ "$MODE" != denied ] || { echo AccessDenied >&2; exit 254; }
    if [ "$MODE" = twotargets ]; then printf 'terraform-1\tterraform-2\r\n'; else printf 'terraform-1\r\n'; fi ;;
  *) echo "unexpected aws call: $*" >&2; exit 99 ;;
esac
FAKE
chmod +x "$work/bin/aws"
status=0
# check <mode> <expected exit> <expected text> [profile] [caller] [skipped parts]
check() {
  local out rc problem=""
  out=$(PATH="$work/bin:$PATH" MODE=$1 CALLER="${5:-}" bash "$here/recovery-ids.sh" "${4:-fake-profile}" ${6:+--skip "$6"} 2>"$work/err"); rc=$?
  [ "$rc" = "$2" ] || problem+=" exit=$rc"
  grep -qF -- "$3" <<<"$out$(cat "$work/err")" || problem+=" missing-text"
  # A failed run must not leave a usable half list; a good run has every ID and no carriage return.
  if [ "$2" -ne 0 ]; then [ -z "$out" ] || problem+=" output-on-failure"
  elif [ -n "${6:-}" ]; then ! grep -qE 'dnssec|guardduty|security|cost' <<<"$out" || problem+=" skipped-part-shown"
  else
    [ "$(grep -c '= "terraform-1"' <<<"$out")" = 9 ] || problem+=" targets"
    [ "$(grep -c '"you@example.com" = "arn:' <<<"$out")" = 3 ] || problem+=" subscriptions"
    [[ "$out" != *$'\r'* && "$out" != *PendingConfirmation* ]] || problem+=" bad-value"
  fi
  if [ -z "$problem" ]; then echo "ok   $1 ${4:-} ${5:-} ${6:-}"; else echo "FAIL $1:$problem"; cat "$work/err"; status=1; fi
}
check good       0 'dnssec_kms_key_id = "fake-key-id"'
check pending    0 "is not confirmed"
check nokey      1 "KMS key of the key signing key: expected exactly one, got: nothing"
check twotargets 1 "expected exactly one"
check denied     254 "AccessDenied"
check good       1 "never the default profile" default
check good       1 "is not the user terraform-workout" fake-profile someone-else
check denied     0 'uptime_subscriptions = {' "" "" dnssec,guardduty,cost,security-alerts
check good       1 "unknown part: dns" "" "" dns
exit $status
