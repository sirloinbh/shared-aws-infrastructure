#!/usr/bin/env bash
# Local test of the key write (#190), the address lookup (#192) and the check of the file before a key is made
# (#191) in server-key.sh: run with `bash scripts/test-server-key.sh`.
# It runs the real script with a fake `aws` and a fake `ssh` first in PATH, so no AWS or server call is made.
# The fake ssh runs the real remote scripts on a temp file. The keys below are made up.
# CI does not run it (the shared CI has no test step); `bash -n` still checks its syntax.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
script=${1:-$here/server-key.sh} # another copy can be tested by passing its path
work=$(mktemp -d "${TMPDIR:-/tmp}/server-key-test-190.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
NEW_ID="AKIA""NEWNEWNEWNEW"
OLD_ID="AKIA""OLDOLDOLDOLD"
export NEW_ID OLD_ID

cat > "$work/bin/aws" <<'FAKE'
#!/usr/bin/env bash
echo "aws $*" >> "$CALLS"
case "$2" in
  get-caller-identity) echo "arn:aws:iam::000000000000:user/terraform-workout" ;;
  list-access-keys) case "$MODE" in create*) ;; *) printf '%s\tActive\n' "$OLD_ID" ;; esac ;;
  create-access-key) printf '%s\tfake-value\n' "$NEW_ID" ;;
  delete-access-key | update-access-key) ;;
  get-parameter)
    # This fake is a bash script, so Git Bash does not rewrite its arguments as it does for the real aws.
    # Pass the name through git, a native program there, to see what a native program receives (#192).
    name=$(cd "$(dirname "$CALLS")" && git config --default "$4" --get no.such-key-192)
    [ "$name" = /sirloinbh/shared/server-static-ip ] || { echo "ParameterNotFound: $name" >&2; exit 254; }
    echo looked-up.invalid ;;
  *) echo "unexpected aws call: $*" >&2; exit 99 ;;
esac
FAKE

# Kinds of ssh call: the connection test, the look before a key is made (has "ID NONE" in it), the write (has mktemp
# in it), and the check.
cat > "$work/bin/ssh" <<'FAKE'
#!/usr/bin/env bash
cmd="${!#}"
case "$cmd" in true) kind=probe ;; *"ID NONE"* | *ID\\\ NONE*) kind=before ;; *mktemp*) kind=write ;; *) kind=check ;; esac
echo "ssh $kind ${*:1:$#-1}" >> "$CALLS"
[[ "$cmd" != *fake-value* ]] || echo "fake-value on the command line" >> "$CALLS"
case "$MODE:$kind" in
  noconnect:probe) exit 255 ;;
  written255:write) bash -c "$cmd"; exit 255 ;;
  dropafter:write | dropafter-nocheck:write) bash -c "$cmd" > /dev/null; exit 255 ;;
  rotate-nolook:before) exit 255 ;;
  failbefore:write) cat > /dev/null; exit 1 ;;
  failbefore-nofile:write) cat > /dev/null; rm "$ENV_FILE"; exit 1 ;;
  dropbefore:write | dropbefore-nocheck:write) cat > /dev/null; exit 255 ;;
  dropafter-nocheck:check | dropbefore-nocheck:check) exit 255 ;;
  unreadable:write) cat > /dev/null; rm "$ENV_FILE"; mkdir "$ENV_FILE"; exit 1 ;; # grep on a directory fails
  *) bash -c "$cmd" ;;
esac
FAKE
chmod +x "$work/bin/aws" "$work/bin/ssh"
touch "$work/key"

# check <mode> <expected exit> <new key in the file: yes|no> <new key deleted: yes|no> <expected text> [text that must not appear]
check() {
  local mode=$1 out rc in_file=no deleted=no problem="" host=(--ssh-host server.invalid) args=(rotate certbot) id=$OLD_ID
  [ "$mode" != lookup ] || host=()
  export MODE=$mode CALLS="$work/$mode.calls" ENV_FILE="$work/$mode.env"
  case "$mode" in *-other*) id="AKIA""OTHEROTHER12" ;; *-quoted) id="\"$OLD_ID\""$'\r' ;; *-empty) id="" ;; esac
  printf 'KEEP=1\nCERTBOT_AWS_ACCESS_KEY_ID=%s\nCERTBOT_AWS_SECRET_ACCESS_KEY=old-value\n' "$id" > "$ENV_FILE"
  case "$mode" in *-novar) echo KEEP=1 > "$ENV_FILE" ;; create-nofile) rm "$ENV_FILE" ;; esac
  case "$mode" in create*) args=(create certbot) ;; *) host+=(--deactivate-old) ;; esac
  case "$mode" in *-overwrite) host+=(--overwrite) ;; esac
  out=$(PATH="$work/bin:$PATH" SERVER_KEY_CHECK_WAIT=0 bash "$script" "${args[@]}" "$ENV_FILE" \
    --profile fake-profile "${host[@]}" --ssh-key "$work/key" 2>&1); rc=$?
  if [ -f "$ENV_FILE" ] && grep -q "^CERTBOT_AWS_ACCESS_KEY_ID=$NEW_ID\$" "$ENV_FILE"; then in_file=yes; fi
  if grep -q "delete-access-key.*$NEW_ID" "$CALLS"; then deleted=yes; fi
  [ "$rc" = "$2" ] || problem+=" exit=$rc"
  [ "$in_file" = "$3" ] || problem+=" key-in-file=$in_file"
  [ "$deleted" = "$4" ] || problem+=" key-deleted=$deleted"
  [[ "$out" == *"$5"* ]] || problem+=" missing-text"
  if [ -n "${6:-}" ] && [[ "$out" == *"$6"* ]]; then problem+=" forbidden-text"; fi
  if [[ "$out" == *fake-value* ]] || grep -q fake-value "$CALLS"; then problem+=" secret-shown"; fi
  if [[ "$out" == *"no key was made"* ]] && grep -q create-access-key "$CALLS"; then problem+=" key-made"; fi
  if [[ "$out" == *OTHEROTHER* ]]; then problem+=" other-id-shown"; fi
  # The old key may be deactivated only after a complete write.
  if [ "$rc" -ne 0 ] && grep -q update-access-key "$CALLS"; then problem+=" old-key-deactivated"; fi
  if grep '^ssh' "$CALLS" | grep -qv 'ConnectTimeout=.*ServerAliveInterval='; then problem+=" ssh-without-timeouts"; fi
  if [ -z "$problem" ]; then echo "ok   $mode"; else echo "FAIL $mode:$problem"; printf '%s\n' "$out"; fi
}
# The cases share nothing but the fakes, so they run four at a time (processes start slowly on Windows).
modes=()
# ONLY=<regular expression> runs only the matching cases, for example ONLY='^create' on a slow PC.
start() {
  [[ "$1" =~ ${ONLY:-.} ]] || return 0
  modes+=("$1")
  while [ "$(jobs -rp | wc -l)" -ge 4 ]; do wait -n; done
  check "$@" > "$work/$1.result" 2>&1 &
}
start success            0 yes no  "OK WRITTEN"
start written255         0 yes no  "the write itself is complete" "nothing changed"
start dropafter          0 yes no  "holds the new key $NEW_ID" "nothing changed"
start dropafter-nocheck  1 yes no  "UNKNOWN whether" "nothing changed"
start dropbefore-nocheck 1 no  no  "UNKNOWN whether" "nothing changed"
start unreadable         1 no  no  "UNKNOWN whether" "nothing changed"
start failbefore         1 no  yes "nothing changed"
start failbefore-nofile  1 no  yes "nothing changed"
start dropbefore         1 no  yes "nothing changed"
start lookup             0 yes no  "OK WRITTEN"
start noconnect          1 no  no  "no key was made"
# The file before a key is made (#191).
start rotate-other           1 no  no  "is not the current key $OLD_ID"
start rotate-other-overwrite 0 yes no  "OK WRITTEN"
start rotate-quoted          0 yes no  "OK WRITTEN"
start rotate-novar           1 no  no  "no key was made"
start rotate-nolook          1 no  no  "no key was made"
start create-other           1 no  no  "already has a value for CERTBOT_AWS_ACCESS_KEY_ID"
start create-other-overwrite 0 yes no  "OK WRITTEN"
start create-empty           0 yes no  "OK WRITTEN"
start create-novar           0 yes no  "OK WRITTEN"
start create-nofile          0 yes no  "OK WRITTEN"
wait
status=0
for mode in "${modes[@]}"; do
  cat "$work/$mode.result"
  grep -qx "ok   $mode" "$work/$mode.result" || status=1
done
if [ -f "$work/lookup.calls" ] && ! grep -q '^ssh write .*@looked-up.invalid$' "$work/lookup.calls"; then echo "FAIL lookup did not use the looked-up address"; status=1; fi
if [ -f "$work/noconnect.calls" ] && grep -q create-access-key "$work/noconnect.calls"; then echo "FAIL noconnect made a key"; status=1; fi
exit $status
