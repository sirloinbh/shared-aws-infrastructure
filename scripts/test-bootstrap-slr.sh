#!/usr/bin/env bash
# Local test of the service-linked role step in bootstrap-iam.sh (#175): run with `bash scripts/test-bootstrap-slr.sh`.
# It extracts the real loop from the script and runs it against a fake `aws`, so no AWS call is made.
# CI does not run it (the shared CI has no test step); `bash -n` still checks its syntax.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
loop=$(sed -n '/^for svc in guardduty/,/^done$/p' "$here/bootstrap-iam.sh")
[ -n "$loop" ] || { echo "FAIL could not find the service-linked role loop"; exit 1; }

run() { # run <mode>: prints the output and the exit code of the loop
  MODE=$1 bash -c '
    set -euo pipefail
    say() { printf "OK %s\n" "$*"; }
    fail() { printf "FAIL %s\n" "$*" >&2; exit 1; }
    aws() {
      case "$MODE:$2" in
        exists:get-role) return 0 ;;
        missing:get-role|createfail:get-role) echo "An error occurred (NoSuchEntity)" >&2; return 254 ;;
        denied:get-role) echo "An error occurred (AccessDenied)" >&2; return 254 ;;
        missing:create-service-linked-role) return 0 ;;
        createfail:create-service-linked-role) echo "An error occurred (Throttling)" >&2; return 254 ;;
      esac
    }
    '"$loop"'
    say finished' 2>&1
}

status=0
check() { # check <mode> <expected exit> <expected text>
  local out rc
  out=$(run "$1"); rc=$?
  if [ "$rc" = "$2" ] && [[ "$out" == *"$3"* ]]; then echo "ok   $1"; else echo "FAIL $1 (exit $rc): $out"; status=1; fi
}
check exists 0 "OK finished"
check missing 0 "created"
check denied 1 "FAIL checking the service-linked role"
check createfail 1 "FAIL creating the service-linked role"
exit $status
