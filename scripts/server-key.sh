#!/usr/bin/env bash
# Creates and rotates the access key of a server IAM user (sirloinbh-apps-*) and writes it into the
# server's .env over SSH (#138). Steps are in docs/operations.md sections 10 and 10-2.
# Run it on the owner's PC, not on the server and not in CloudShell.
# Supported shells: bash on Linux or WSL, and Git Bash on Windows (from PowerShell, start it in Git Bash).
#
#   scripts/server-key.sh create     <user-suffix> <server-env-path> [options]
#   scripts/server-key.sh rotate     <user-suffix> <server-env-path> [options]
#   scripts/server-key.sh deactivate <user-suffix> <access-key-id>   [options]
#   scripts/server-key.sh delete     <user-suffix> <access-key-id>   [options]
#
# <user-suffix> is the part after "sirloinbh-apps-", for example cert-manager-files.
#   create      the user has no key yet: make one and write it into <server-env-path>.
#   rotate      the user has one key: make the second key and write it, leaving the old key Active so the
#               running app keeps working until you restart it. Add --deactivate-old to deactivate the old
#               key in the same run (only when you restart the app right away).
#   deactivate  make a key Inactive (it can be made Active again). Do this after the app runs on the new key.
#   delete      delete a key that is already Inactive. Do this a day after deactivate.
#
# Options:
#   --profile <name>     AWS profile (default: $SERVER_KEY_AWS_PROFILE or workout-personal). The default
#                        profile is refused, and the caller must be the user terraform-workout.
#   --vars <ID,SECRET>   Names of the two variables to write. Default: from the table below.
#   --ssh-host <host>    Server address. Default: $SERVER_KEY_SSH_HOST, or the SSM parameter
#                        /sirloinbh/shared/server-static-ip (docs/operations.md section 6).
#   --ssh-user <user>    Default: $SERVER_KEY_SSH_USER or ubuntu.
#   --ssh-key <file>     Default: $SERVER_KEY_SSH_KEY or ~/.ssh/workout-memo-lightsail.
#   --deactivate-old     rotate only, see above.
#   --overwrite          create and rotate only: write even if the file holds another key id. Use it only when
#                        you know that id is dead, for example after a snapshot restore (docs/operations.md
#                        section 13). With a wrong path it breaks the app that owns the file.
#
# Before a key is made, the script looks at the ID variable in the server file (#191). rotate goes on only if
# it holds the user's current key id, and create only if it is missing or empty. So a wrong path cannot
# replace the key of another app that uses the same variable names.
#
# The secret key is never printed, never put on a command line, and never written to a local file: it goes
# from the AWS CLI into a shell variable and through the stdin of ssh into the remote file. The remote file
# is copied to <file>.bak.<time> first, and keeps mode 600.
#
# If the connection drops during the write, the script reconnects and looks for the new key id in the server
# file (#190). It deletes the new key only when the id is proven absent; if it cannot look, it keeps the key
# and prints the commands to check and finish by hand.
#
# The permission is iam:CreateAccessKey, iam:UpdateAccessKey, and iam:DeleteAccessKey on user/sirloinbh-apps-*
# for terraform-workout, which the bootstrap (scripts/bootstrap-iam.sh) grants.

set -euo pipefail

REGION="ap-northeast-2"
IP_PARAMETER="/sirloinbh/shared/server-static-ip"
TF_USER="terraform-workout"

PROFILE="${SERVER_KEY_AWS_PROFILE:-workout-personal}"
SSH_HOST="${SERVER_KEY_SSH_HOST:-}"
SSH_USER="${SERVER_KEY_SSH_USER:-ubuntu}"
SSH_KEY="${SERVER_KEY_SSH_KEY:-$HOME/.ssh/workout-memo-lightsail}"
VARS=""
DEACTIVATE_OLD=0
OVERWRITE=0

say() { printf 'OK %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//' >&2; exit 2; }

# Variable names per user, from the table in docs/operations.md section 10.
vars_for() {
  case "$1" in
    backup-uploader) echo "BACKUP_AWS_ACCESS_KEY_ID BACKUP_AWS_SECRET_ACCESS_KEY" ;;
    certbot) echo "CERTBOT_AWS_ACCESS_KEY_ID CERTBOT_AWS_SECRET_ACCESS_KEY" ;;
    secrets-*) echo "SECRETS_AWS_ACCESS_KEY_ID SECRETS_AWS_SECRET_ACCESS_KEY" ;;
    uptime-alerts) echo "AWS_ALERT_ACCESS_KEY_ID AWS_ALERT_SECRET_ACCESS_KEY" ;;
    study-log-mail) echo "SES_AWS_ACCESS_KEY_ID SES_AWS_SECRET_ACCESS_KEY" ;;
    security-events-uploader) echo "EVENTS_AWS_ACCESS_KEY_ID EVENTS_AWS_SECRET_ACCESS_KEY" ;;
    study-log-files | money-ledger-photos | cert-manager-files | life-journal-photos) echo "AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY" ;;
    *) return 1 ;;
  esac
}

# --- Arguments --------------------------------------------------------------------------------
[ $# -ge 1 ] || usage
CMD="$1"; shift
case "$CMD" in create | rotate | deactivate | delete) ;; -h | --help | help) usage ;; *) usage ;; esac

POSITIONAL=()
while [ $# -gt 0 ]; do
  case "$1" in
    --profile) [ $# -ge 2 ] || fail "--profile needs a value"; PROFILE="$2"; shift 2 ;;
    --vars) [ $# -ge 2 ] || fail "--vars needs a value"; VARS="$2"; shift 2 ;;
    --ssh-host) [ $# -ge 2 ] || fail "--ssh-host needs a value"; SSH_HOST="$2"; shift 2 ;;
    --ssh-user) [ $# -ge 2 ] || fail "--ssh-user needs a value"; SSH_USER="$2"; shift 2 ;;
    --ssh-key) [ $# -ge 2 ] || fail "--ssh-key needs a value"; SSH_KEY="$2"; shift 2 ;;
    --deactivate-old) DEACTIVATE_OLD=1; shift ;;
    --overwrite) OVERWRITE=1; shift ;;
    -h | --help) usage ;;
    --*) fail "unknown option: $1" ;;
    *) POSITIONAL+=("$1"); shift ;;
  esac
done
[ "${#POSITIONAL[@]}" -eq 2 ] || usage
SUFFIX="${POSITIONAL[0]}"
ARG2="${POSITIONAL[1]}"

[[ "$SUFFIX" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || fail "user suffix must be lowercase letters, digits, and hyphens: $SUFFIX"
case "$PROFILE" in "" | default) fail "use the personal profile (workout-personal), never the default profile" ;; esac
[ "$DEACTIVATE_OLD" -eq 0 ] || [ "$CMD" = rotate ] || fail "--deactivate-old works only with rotate"
[ "$OVERWRITE" -eq 0 ] || [ "$CMD" = create ] || [ "$CMD" = rotate ] || fail "--overwrite works only with create and rotate"

IAM_USER="sirloinbh-apps-${SUFFIX}"
aws_iam() { aws iam "$@" --profile "$PROFILE"; }

# Confirm the profile is the Terraform user, so a company profile is never used (AGENTS.md).
CALLER=$(aws sts get-caller-identity --profile "$PROFILE" --query Arn --output text) \
  || fail "cannot read the caller of profile $PROFILE"
case "$CALLER" in
  *":user/${TF_USER}") say "profile $PROFILE is ${TF_USER}" ;;
  *) fail "profile $PROFILE is not the user ${TF_USER}; use the personal profile" ;;
esac

# Access key ids and statuses of the user, one "id status" per line.
list_keys() {
  aws_iam list-access-keys --user-name "$IAM_USER" \
    --query 'AccessKeyMetadata[].[AccessKeyId,Status]' --output text
}

# --- deactivate and delete (no SSH, no secret) ------------------------------------------------
if [ "$CMD" = deactivate ] || [ "$CMD" = delete ]; then
  KEY_ID="$ARG2"
  [[ "$KEY_ID" =~ ^AKIA[A-Z0-9]{12,}$ ]] || fail "second argument must be an access key id (AKIA...)"
  STATUS=$(list_keys | awk -v k="$KEY_ID" '$1 == k { print $2 }')
  [ -n "$STATUS" ] || fail "$IAM_USER has no key $KEY_ID"
  if [ "$CMD" = deactivate ]; then
    aws_iam update-access-key --user-name "$IAM_USER" --access-key-id "$KEY_ID" --status Inactive
    say "deactivated $KEY_ID of $IAM_USER; wait a day for failures, then: scripts/server-key.sh delete $SUFFIX $KEY_ID"
    say "to undo: aws iam update-access-key --user-name $IAM_USER --access-key-id $KEY_ID --status Active --profile $PROFILE"
  else
    [ "$STATUS" = Inactive ] || fail "key $KEY_ID is $STATUS; deactivate it first and wait a day"
    aws_iam delete-access-key --user-name "$IAM_USER" --access-key-id "$KEY_ID"
    say "deleted $KEY_ID of $IAM_USER"
  fi
  exit 0
fi

# --- create and rotate ------------------------------------------------------------------------
ENV_PATH="$ARG2"
case "$ENV_PATH" in
  /*) ;;
  *) fail "the server env path must be absolute, for example /opt/cert-manager/.env" ;;
esac
[[ "$ENV_PATH" =~ ^/[A-Za-z0-9._/-]+$ ]] || fail "the server env path has characters outside A-Z a-z 0-9 . _ / -"

if [ -n "$VARS" ]; then
  ID_VAR="${VARS%%,*}"; SECRET_VAR="${VARS#*,}"
else
  read -r ID_VAR SECRET_VAR < <(vars_for "$SUFFIX") \
    || fail "no variable names known for $SUFFIX; pass --vars <ID_VAR>,<SECRET_VAR>"
fi
[[ "$ID_VAR" =~ ^[A-Z][A-Z0-9_]*$ && "$SECRET_VAR" =~ ^[A-Z][A-Z0-9_]*$ && "$ID_VAR" != "$SECRET_VAR" ]] \
  || fail "--vars must be two different names like AWS_ACCESS_KEY_ID,AWS_SECRET_ACCESS_KEY"

[ -f "$SSH_KEY" ] || fail "SSH key not found: $SSH_KEY (--ssh-key or SERVER_KEY_SSH_KEY)"

# A dead connection ends after about 45 seconds instead of hanging.
server_ssh() {
  ssh -i "$SSH_KEY" -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
    "${SSH_USER}@${SSH_HOST}" "$@"
}

KEYS=$(list_keys)
COUNT=$(printf '%s' "$KEYS" | grep -c . || true)
OLD_KEY_ID=""
if [ "$CMD" = create ]; then
  [ "$COUNT" -eq 0 ] || fail "$IAM_USER already has $COUNT key(s); use rotate to replace it"
else
  [ "$COUNT" -ne 2 ] || fail "$IAM_USER already has 2 keys (the most IAM allows); finish the last rotation: deactivate, then delete the old key"
  [ "$COUNT" -eq 1 ] || fail "$IAM_USER has no key; use create"
  OLD_KEY_ID=$(printf '%s' "$KEYS" | awk '{ print $1 }')
fi

if [ -z "$SSH_HOST" ]; then
  # Git Bash rewrites an argument that starts with / into a Windows path for a native program such as aws, so
  # that is switched off for this one call (#192). Other shells ignore the variable.
  SSH_HOST=$(MSYS_NO_PATHCONV=1 aws ssm get-parameter --name "$IP_PARAMETER" --region "$REGION" --profile "$PROFILE" \
    --query Parameter.Value --output text) || fail "cannot read $IP_PARAMETER; pass --ssh-host"
fi
[[ "$SSH_HOST" =~ ^[A-Za-z0-9.:-]+$ ]] || fail "the server address has unexpected characters"

# The remote script holds no secret. It reads the key id and the secret from stdin (two lines), backs up
# the file, replaces the two variables, and keeps mode 600. printf is a shell builtin, so the secret does
# not show in the process list.
REMOTE_SCRIPT='set -eu
umask 077
f=$1; idv=$2; sv=$3
IFS= read -r id
IFS= read -r secret
[ -n "$id" ] && [ -n "$secret" ] || { echo "no key received" >&2; exit 1; }
dir=$(dirname "$f")
[ -d "$dir" ] || { echo "missing directory $dir" >&2; exit 1; }
tmp=$(mktemp "$f.new.XXXXXX")
trap '"'"'rm -f "$tmp"'"'"' EXIT
bak=""
if [ -f "$f" ]; then
  bak="$f.bak.$(date +%Y%m%d%H%M%S)"
  cp -p "$f" "$bak"
  chmod 600 "$bak"
  grep -v -E "^(${idv}|${sv})=" "$f" > "$tmp" || true
  chown --reference="$f" "$tmp" 2>/dev/null || true
  if [ -s "$tmp" ] && [ -n "$(tail -c 1 "$tmp")" ]; then echo >> "$tmp"; fi
fi
printf "%s=%s\n%s=%s\n" "$idv" "$id" "$sv" "$secret" >> "$tmp"
chmod 600 "$tmp"
mv "$tmp" "$f"
trap - EXIT
echo "WRITTEN $f backup=${bak:-none}"'

REMOTE_CMD=$(printf 'bash -c %q _ %q %q %q' "$REMOTE_SCRIPT" "$ENV_PATH" "$ID_VAR" "$SECRET_VAR")

# Says whether the file holds a key id (not secret). Only "No such file" and a clean grep miss count as absent;
# anything else (for example no permission) prints neither line, so the caller treats it as unknown.
CHECK_SCRIPT='set -u
f=$1; id=$2
if err=$(LC_ALL=C ls -d -- "$f" 2>&1); then
  rc=0; grep -qF -- "$id" "$f" || rc=$?
  case $rc in 0) echo "KEY PRESENT" ;; 1) echo "KEY ABSENT" ;; *) exit 1 ;; esac
else
  case "$err" in *"No such file or directory"*) echo "KEY ABSENT" ;; *) echo "$err" >&2; exit 1 ;; esac
fi'

# Prints PRESENT, ABSENT, or UNKNOWN for a key id in the server file.
key_on_server() {
  local cmd out
  cmd=$(printf 'bash -c %q _ %q %q' "$CHECK_SCRIPT" "$ENV_PATH" "$1")
  out=$(server_ssh "$cmd" </dev/null) || true
  if grep -qx 'KEY PRESENT' <<<"$out"; then echo PRESENT
  elif grep -qx 'KEY ABSENT' <<<"$out"; then echo ABSENT
  else echo UNKNOWN; fi
}

# Try the connection first: a wrong address or a blocked IP then stops here, before a key exists.
server_ssh true </dev/null || fail "cannot connect to the server over SSH; no key was made"

# Then look at whose key id the file holds (#191). The value itself is never printed: with a wrong --vars it could
# be a secret.
BEFORE_SCRIPT='set -u
f=$1; idv=$2; old=$3
if err=$(LC_ALL=C ls -d -- "$f" 2>&1); then
  [ -f "$f" ] && [ -r "$f" ] || { echo "cannot read $f" >&2; exit 1; }
  ids=$(sed -n "s/^${idv}=//p" "$f" | tr -d "\015\042\047" | sed "s/[[:space:]]*$//" | grep -v "^$" | sort -u)
  if [ -z "$ids" ]; then echo "ID NONE"; elif [ "$ids" = "$old" ]; then echo "ID CURRENT"; else echo "ID OTHER"; fi
else
  case "$err" in *"No such file or directory"*) echo "ID NONE" ;; *) echo "$err" >&2; exit 1 ;; esac
fi'
if [ "$OVERWRITE" -eq 1 ]; then
  say "--overwrite: not checking which key id $ENV_PATH holds"
else
  BEFORE=$(server_ssh "$(printf 'bash -c %q _ %q %q %q' "$BEFORE_SCRIPT" "$ENV_PATH" "$ID_VAR" "$OLD_KEY_ID")" </dev/null) || true
  HINT="check the path; if you are sure, add --overwrite"
  case "$CMD:$BEFORE" in
    "create:ID NONE" | "rotate:ID CURRENT") ;;
    "create:ID OTHER") fail "$ENV_PATH already has a value for $ID_VAR, maybe the key of another app; no key was made ($HINT)" ;;
    "rotate:ID NONE") fail "$ENV_PATH has no $ID_VAR, so $IAM_USER is not used there; no key was made ($HINT)" ;;
    "rotate:ID OTHER") fail "$ID_VAR in $ENV_PATH is not the current key $OLD_KEY_ID of $IAM_USER; no key was made ($HINT)" ;;
    *) fail "cannot read $ENV_PATH on the server; no key was made" ;;
  esac
fi

# Make the new key. The aws output is held in variables only. xtrace stays off.
set +x
NEW=$(aws_iam create-access-key --user-name "$IAM_USER" \
  --query 'AccessKey.[AccessKeyId,SecretAccessKey]' --output text) || fail "cannot create a key for $IAM_USER (was the bootstrap rerun after #138?)"
NEW_ID="${NEW%%$'\t'*}"
NEW_SECRET="${NEW#*$'\t'}"
unset NEW
[[ "$NEW_ID" =~ ^AKIA[A-Z0-9]{12,}$ && -n "$NEW_SECRET" ]] || fail "unexpected answer from create-access-key"
say "created key $NEW_ID for $IAM_USER"

# The remote script replaces the file before it answers, so a failed ssh does not mean a failed write (#190).
# Judge by the WRITTEN line, then by what the server file holds, never by the ssh exit status alone.
SSH_STATUS=0
RESULT=$(printf '%s\n%s\n' "$NEW_ID" "$NEW_SECRET" | server_ssh "$REMOTE_CMD") || SSH_STATUS=$?
unset NEW_SECRET
WRITTEN=$(grep -m 1 '^WRITTEN ' <<<"$RESULT" || true)
if [ -n "$WRITTEN" ]; then
  say "$WRITTEN"
  [ "$SSH_STATUS" -eq 0 ] || say "ssh ended with status $SSH_STATUS after the write; the write itself is complete"
else
  echo "No answer from the write (ssh status $SSH_STATUS); checking the server file for $NEW_ID" >&2
  # After a drop the remote script may still be running for a moment; let it end before looking.
  sleep "${SERVER_KEY_CHECK_WAIT:-5}"
  case "$(key_on_server "$NEW_ID")" in
    PRESENT) say "the connection dropped, but $ENV_PATH holds the new key $NEW_ID; the write is complete" ;;
    ABSENT)
      # The key never reached the server, so nothing uses it: remove it so the user is not left with a stray key.
      if aws_iam delete-access-key --user-name "$IAM_USER" --access-key-id "$NEW_ID"; then
        fail "writing to the server failed; the new key $NEW_ID was deleted again, nothing changed"
      fi
      fail "writing to the server failed and the new key $NEW_ID could not be deleted; delete it: aws iam delete-access-key --user-name $IAM_USER --access-key-id $NEW_ID --profile $PROFILE"
      ;;
    *)
      SSH_LINE="ssh -i $SSH_KEY ${SSH_USER}@${SSH_HOST}"
      DELETE_LINE="aws iam delete-access-key --user-name $IAM_USER --access-key-id $NEW_ID --profile $PROFILE"
      cat >&2 <<EOF
UNKNOWN whether $ENV_PATH holds the new key $NEW_ID. The key was kept${OLD_KEY_ID:+, and the old key $OLD_KEY_ID is still Active}.
  1. When the server answers again, look for the key id (not secret):
       $SSH_LINE 'grep -F $NEW_ID $ENV_PATH'
  2. If it is found, the write is complete: recreate the app container and go on as after a normal run.
     To go back to the old values instead, restore the backup of this run, then delete the new key as in step 3:
       $SSH_LINE 'cp -p "\$(ls -t ${ENV_PATH}.bak.* | head -n 1)" $ENV_PATH'
  3. Only if grep ran and did not find it (do not restore a backup then), delete the new key:
       $DELETE_LINE
EOF
      fail "the state of the new key $NEW_ID is unknown; follow the steps above"
      ;;
  esac
fi

say "wrote $ID_VAR and $SECRET_VAR to $ENV_PATH on the server (mode 600)"
if [ "$CMD" = rotate ]; then
  if [ "$DEACTIVATE_OLD" -eq 1 ]; then
    aws_iam update-access-key --user-name "$IAM_USER" --access-key-id "$OLD_KEY_ID" --status Inactive
    say "deactivated the old key $OLD_KEY_ID; if an app fails, make it Active again (console, or update-access-key --status Active)"
  else
    say "the old key $OLD_KEY_ID is still Active so the running app keeps working"
  fi
fi

cat <<EOF

Next steps:
  1. Recreate the app container that reads $ENV_PATH with that app's own deploy script (the file is read
     when the container starts), then run the check for this user from docs/operations.md section 10.
EOF
if [ "$CMD" = rotate ]; then
  if [ "$DEACTIVATE_OLD" -eq 0 ]; then
    cat <<EOF
  2. When the app works on the new key, deactivate the old key:
       scripts/server-key.sh deactivate $SUFFIX $OLD_KEY_ID --profile $PROFILE
  3. A day later, if nothing failed, delete it:
       scripts/server-key.sh delete $SUFFIX $OLD_KEY_ID --profile $PROFILE
EOF
  else
    cat <<EOF
  2. A day later, if nothing failed, delete the old key:
       scripts/server-key.sh delete $SUFFIX $OLD_KEY_ID --profile $PROFILE
EOF
  fi
fi
cat <<EOF
  Last: remove the .env backup(s) on the server when you no longer need them (they hold the old secret):
       ssh -i $SSH_KEY ${SSH_USER}@<server> 'rm -i ${ENV_PATH}.bak.*'
EOF
