#!/usr/bin/env bash
# Local test of the policy documents and the policy removal in bootstrap-iam.sh (#187): run with
# `bash scripts/test-bootstrap-policies.sh`. It runs the real script up to its simulator checks (step 6) with a
# fake `aws`, so no AWS call is made. It checks that each document is valid JSON, repeats no Sid and fits the
# 6,144 characters of a managed policy, and prints the sizes. Needs python3 or python.
# CI does not run it (the shared CI has no test step); `bash -n` still checks its syntax.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/bootstrap-test-187.XXXXXX")
trap 'rm -rf "$work"' EXIT
PY=$(for p in python3 python; do "$p" -c '' 2>/dev/null && { echo "$p"; break; }; done)
[ -n "$PY" ] || { echo "FAIL python not found"; exit 1; }
sed '/^# --- 6\. Check the result/,$d' "$here/bootstrap-iam.sh" > "$work/steps.sh"
cmp -s "$work/steps.sh" "$here/bootstrap-iam.sh" && { echo "FAIL could not find step 6"; exit 1; }

# run <mode>: the output and exit code of the script; the documents go to $work/<mode>/<policy>.json
run() {
  mkdir "$work/$1"
  MODE=$1 OUT="$work/$1" bash -c '
    aws() {
      echo "$*" >> "$OUT/calls"
      case "$2" in
        get-caller-identity) case "$*" in *Arn*) echo "arn:aws:iam::000000000000:root" ;; *) echo 000000000000 ;; esac ;;
        get-user) case "$*" in *PermissionsBoundary*) echo None ;; *) echo "arn:aws:iam::000000000000:user/terraform-workout" ;; esac ;;
        list-hosted-zones-by-name) echo /hostedzone/Z0000000000000000000 ;;
        get-role | list-attached-user-policies | put-user-permissions-boundary | attach-user-policy) ;;
        create-policy) printf "%s" "$6" > "$OUT/$4.json" ;;
        get-policy)
          case "$MODE:$*" in
            unused:*terraform-role-boundary*) printf "0\t0\n" ;;
            used:*terraform-role-boundary*) printf "0\t1\n" ;;
            denied:*terraform-role-boundary*) echo "An error occurred (AccessDenied)" >&2; return 254 ;;
            *) echo "An error occurred (NoSuchEntity)" >&2; return 254 ;;
          esac ;;
        list-policy-versions) printf "v1\tv2\n" ;;
        delete-policy-version | delete-policy) ;;
        *) echo "unexpected aws call: $*" >&2; return 99 ;;
      esac
    }
    . "$0"' "$work/steps.sh" 2>&1
}

status=0
check() { # check <mode> <expected exit> <expected text> <expected number of delete calls>
  local out rc deletes
  out=$(run "$1"); rc=$?
  deletes=$(grep -c 'delete-policy.*policy/terraform-role-boundary' "$work/$1/calls")
  if [ "$rc" = "$2" ] && [[ "$out" == *"$3"* ]] && [ "$deletes" = "$4" ]; then echo "ok   $1"
  else echo "FAIL $1 (exit $rc, $deletes deletes): $out"; status=1; fi
}
check gone 0 "terraform-role-boundary is already gone" 0
check unused 0 "terraform-role-boundary deleted" 3
check used 1 "is still used" 0
check denied 1 "FAIL reading policy terraform-role-boundary" 0

"$PY" -I -c '
import json, os, re, sys
bad = 0
names = ["terraform-boundary", "terraform-iam-self", "terraform-server-user-boundary"]
for name in names:
    text = open(os.path.join(sys.argv[1], name + ".json"), encoding="utf-8").read()
    sids = [s["Sid"] for s in json.loads(text)["Statement"]]
    size = len(re.sub(r"\s", "", text))
    ok = size <= 6144 and len(sids) == len(set(sids)) and "wiki" not in text.lower()
    bad |= not ok
    print("ok  " if ok else "FAIL", name, size, "of 6144 characters")
sys.exit(bad)' "$work/gone" || status=1
exit $status
