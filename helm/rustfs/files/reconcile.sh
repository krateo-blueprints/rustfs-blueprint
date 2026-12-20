#!/bin/sh
# Brings the store to the declared state, with the rc CLI bundled in the server image. Idempotent.
#
# It only CREATES or RAISES. It never shortens a retention, never changes a retention mode, never deletes a
# bucket, a user or a policy, and it fails (exit 1) on drift instead of fixing it: a bucket that exists without
# Object Lock, a mode that differs, a retention that would have to be shortened. Declared policies and the
# user -> policy attachment are set to the declared state (permissions are not data).
#
# The root credential is only in this process's environment. Tracing is never enabled and no secret is echoed
# or put in an argument list: the user secret reaches rc through an environment variable.
set -eu
: "${ENDPOINT_HOST:?}" "${ROOT_AK:?}" "${ROOT_SK:?}" "${WAIT:?}"
umask 077
log() { echo "$(date -u +%FT%TZ) $*"; }
RC=/usr/bin/rc
# the alias is read from the environment by rc, nothing is written to a config file
RC_HOST_s="http://${ROOT_AK}:${ROOT_SK}@${ENDPOINT_HOST}"
export RC_HOST_s
RC_CONFIG_DIR=/tmp/rc
export RC_CONFIG_DIR
fail=0

deadline=$(( $(date +%s) + WAIT ))
until wget -q -T 5 -O /dev/null "http://${ENDPOINT_HOST}/health/ready" 2>/dev/null; do
  [ "$(date +%s)" -ge "$deadline" ] && { log "the store is not ready after ${WAIT}s"; exit 1; }
  sleep 3
done
log "the store is ready"

# until the root credential is accepted (a fresh store may take a moment after it reports ready)
until "$RC" admin user list s >/dev/null 2>&1; do
  [ "$(date +%s)" -ge "$deadline" ] && { log "the root credential is not accepted after ${WAIT}s"; "$RC" admin user list s 2>&1 | head -3; exit 1; }
  sleep 3
done

days() { # unit value -> days (a year is counted as 365 days, so that comparing never shortens by rounding)
  if [ "$1" = years ]; then echo $(( $2 * 365 )); else echo "$2"; fi
}

while read -r name mode amount unit key; do
  [ -n "$name" ] || continue
  log "bucket $name"
  "$RC" bucket create "s/$name" --with-lock --ignore-existing >/dev/null 2>&1 || { log "bucket $name: create failed"; "$RC" bucket create "s/$name" --with-lock --ignore-existing 2>&1 | head -3; fail=1; continue; }
  cur=$("$RC" --json lock info "s/$name" 2>/dev/null | tr -d ' \n') || cur=""
  case "$cur" in
    *'"object_lock_enabled":true'*) ;;
    *) log "bucket $name: DRIFT: Object Lock is not enabled on the bucket and cannot be enabled by this job; nothing changed"; fail=1; continue;;
  esac
  cmode=$(echo "$cur" | sed -n 's/.*"default_retention":{"mode":"\([a-z]*\)".*/\1/p')
  cdur=$(echo "$cur" | sed -n 's/.*"duration":{"unit":"\([a-z]*\)","value":\([0-9]*\)}.*/\1 \2/p')
  want=$(days "$unit" "$amount")
  set_lock=0
  if [ -z "$cmode" ]; then
    set_lock=1
  elif [ "$cmode" != "$mode" ]; then
    log "bucket $name: DRIFT: retention mode is $cmode, declared $mode; this job never changes a mode; nothing changed"; fail=1; continue
  else
    # shellcheck disable=SC2086
    have=$(days $cdur)
    if [ "$have" -gt "$want" ]; then
      log "bucket $name: DRIFT: live default retention is $have days, declared $want; this job never shortens a retention; nothing changed"; fail=1; continue
    elif [ "$have" -lt "$want" ]; then
      set_lock=1
    fi
  fi
  if [ "$set_lock" = 1 ]; then
    "$RC" lock set "s/$name" --mode "$mode" --"$unit" "$amount" >/dev/null 2>&1 || { log "bucket $name: setting the default retention failed"; "$RC" lock set "s/$name" --mode "$mode" --"$unit" "$amount" 2>&1 | head -3; fail=1; continue; }
    log "bucket $name: default retention set to $mode $amount $unit"
  else
    log "bucket $name: default retention $mode $amount $unit already in place"
  fi
  # default encryption: SSE-KMS with the declared key
  if "$RC" bucket encryption info "s/$name" 2>&1 | grep -q "$key"; then
    log "bucket $name: default encryption already uses key $key"
  else
    "$RC" bucket encryption set "s/$name" --mode sse-kms --key-id "$key" >/dev/null 2>&1 || { log "bucket $name: setting default encryption failed"; "$RC" bucket encryption set "s/$name" --mode sse-kms --key-id "$key" 2>&1 | head -3; fail=1; continue; }
    "$RC" bucket encryption info "s/$name" 2>&1 | grep -q "$key" || { log "bucket $name: default encryption did not read back as key $key"; fail=1; continue; }
    log "bucket $name: default encryption set to SSE-KMS key $key"
  fi
done < /config/buckets.tsv

while read -r name sname sns; do
  [ -n "$name" ] || continue
  log "identity $name"
  [ -s "/work/$name.sk" ] || { log "identity $name: no secret key handed over by the identity-secrets step"; fail=1; continue; }
  USER_SK=$(cat "/work/$name.sk"); export USER_SK
  "$RC" admin policy create s "pol-$name" "/config/policy-$name.json" >/dev/null 2>&1 || { log "identity $name: policy create failed"; "$RC" admin policy create s "pol-$name" "/config/policy-$name.json" 2>&1 | head -3; fail=1; continue; }
  "$RC" admin user add s "$name" --secret-from-env USER_SK >/dev/null 2>&1 || { log "identity $name: user add failed"; fail=1; continue; }
  "$RC" admin policy attach s "pol-$name" --user "$name" >/dev/null 2>&1 || { log "identity $name: policy attach failed"; "$RC" admin policy attach s "pol-$name" --user "$name" 2>&1 | head -3; fail=1; continue; }
  unset USER_SK
  log "identity $name: user, policy pol-$name and attachment in place"
done < /config/identities.tsv

[ "$fail" = 0 ] || { log "reconcile finished with drift or failures (see above)"; exit 1; }
log "reconcile complete"
