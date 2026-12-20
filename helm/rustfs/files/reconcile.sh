#!/bin/sh
# Brings the store to the declared state, with the rc CLI bundled in the server image. Idempotent.
#
# It only CREATES or RAISES. It never shortens a retention, never changes a retention mode, never deletes a
# bucket, a user or a policy, and it fails (exit 1) on drift instead of fixing it: a bucket that exists without
# Object Lock, a mode that differs, a retention that would have to be shortened. Declared policies and the
# user -> policy attachment are set to the declared state (permissions are not data).
#
# Secrets never appear in an argument list or in the environment of any process:
#   - the root credential is read from a file (the Secret mounted as a volume) and written, with mode 0600, into an
#     rc config.toml and a curl -K file on a memory-backed volume; rc and curl read them from there;
#   - a user secret key reaches the admin API as a request body file (curl --data-binary @file), built with shell
#     builtins only and deleted right after the call; it never goes through rc (rc 0.1.38 only takes it as a
#     positional argument).
# Tracing is never enabled and nothing secret is echoed.
set -eu
: "${ENDPOINT_HOST:?}" "${WAIT:?}"
umask 077
log() { echo "$(date -u +%FT%TZ) $*"; }
RC=${RFBP_RC:-/usr/bin/rc}   # overridable for the unit test (hack/test-reconcile.sh) only
P=${RFBP_PRIV:-/priv}
ROOT_DIR=${RFBP_ROOT_DIR:-/root-secret}
CONFIG=${RFBP_CONFIG:-/config}
WORK=${RFBP_WORK:-/work}
mkdir -p "$P/rc"
ak=$(cat "$ROOT_DIR/RUSTFS_ACCESS_KEY"); sk=$(cat "$ROOT_DIR/RUSTFS_SECRET_KEY")
case "$ak$sk" in *[!A-Za-z0-9]*|'') log "the root credential has characters this job does not handle"; exit 1;; esac
printf 'user = "%s:%s"\n' "$ak" "$sk" > "$P/root.curl"
printf 'schema_version = 1\n\n[[aliases]]\nname = "s"\nendpoint = "http://%s"\naccess_key = "%s"\nsecret_key = "%s"\n' "$ENDPOINT_HOST" "$ak" "$sk" > "$P/rc/config.toml"
unset ak sk
RC_CONFIG_DIR=$P/rc
export RC_CONFIG_DIR
ADMIN="http://${ENDPOINT_HOST}/rustfs/admin/v3"
SIGV4="aws:amz:us-east-1:s3"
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
  cur=$("$RC" bucket lock info "s/$name" --json 2>/dev/null | tr -d ' \n') || cur=""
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
    "$RC" bucket lock set "s/$name" --mode "$mode" --"$unit" "$amount" >/dev/null 2>&1 || { log "bucket $name: setting the default retention failed"; "$RC" bucket lock set "s/$name" --mode "$mode" --"$unit" "$amount" 2>&1 | head -3; fail=1; continue; }
    log "bucket $name: default retention set to $mode $amount $unit"
  else
    log "bucket $name: default retention $mode $amount $unit already in place"
  fi
  # default encryption: SSE-KMS with the declared key. An existing different key is drift, never overwritten.
  enc=$("$RC" bucket encryption info "s/$name" --json 2>/dev/null | tr -d ' \n') || enc=""
  ekey=$(echo "$enc" | sed -n 's/.*"kms_key_id":"\([^"]*\)".*/\1/p')
  case "$enc" in
    *'"status":"Configured"'*)
      if [ "$ekey" = "$key" ]; then
        log "bucket $name: default encryption already uses key $key"
      else
        log "bucket $name: DRIFT: default encryption is $(echo "$enc" | sed -n 's/.*"mode":"\([^"]*\)".*/\1/p') key '$ekey', declared SSE-KMS key '$key'; this job never overwrites it; nothing changed"; fail=1; continue
      fi;;
    *'"status":"Notconfigured"'*)
      "$RC" bucket encryption set "s/$name" --mode sse-kms --key-id "$key" >/dev/null 2>&1 || { log "bucket $name: setting default encryption failed"; "$RC" bucket encryption set "s/$name" --mode sse-kms --key-id "$key" 2>&1 | head -3; fail=1; continue; }
      enc=$("$RC" bucket encryption info "s/$name" --json 2>/dev/null | tr -d ' \n')
      case "$enc" in *"\"kms_key_id\":\"$key\""*) log "bucket $name: default encryption set to SSE-KMS key $key";; *) log "bucket $name: default encryption did not read back as key $key"; fail=1; continue;; esac;;
    *) log "bucket $name: could not read the default encryption"; fail=1; continue;;
  esac
done < "$CONFIG"/buckets.tsv

while read -r name sname sns; do
  [ -n "$name" ] || continue
  log "identity $name"
  [ -s "$WORK/$name.sk" ] || { log "identity $name: no secret key handed over by the identity-secrets step"; fail=1; continue; }
  case "$(cat "$WORK/$name.sk")" in ''|*[!A-Za-z0-9]*) log "identity $name: the secret key is empty or has characters this job does not handle"; fail=1; continue;; esac
  "$RC" admin policy create s "pol-$name" "$CONFIG/policy-$name.json" >/dev/null 2>&1 || { log "identity $name: policy create failed"; "$RC" admin policy create s "pol-$name" "$CONFIG/policy-$name.json" 2>&1 | head -3; fail=1; continue; }
  { printf '{"secretKey":"'; cat "$WORK/$name.sk"; printf '","status":"enabled"}'; } > "$P/body.json"
  code=$(curl -sS -o "$P/out" -w '%{http_code}' -K "$P/root.curl" --aws-sigv4 "$SIGV4" -X PUT \
    -H 'Content-Type: application/json' --data-binary "@$P/body.json" "$ADMIN/add-user?accessKey=$name" 2>"$P/err") || code=000
  rm -f "$P/body.json"
  [ "$code" = 200 ] || { log "identity $name: user add failed (http $code): $(head -c 200 "$P/out" "$P/err" 2>/dev/null | tr '\n' ' ')"; rm -f "$P/out" "$P/err"; fail=1; continue; }
  rm -f "$P/out" "$P/err"
  "$RC" admin policy attach s "pol-$name" --user "$name" >/dev/null 2>&1 || { log "identity $name: policy attach failed"; "$RC" admin policy attach s "pol-$name" --user "$name" 2>&1 | head -3; fail=1; continue; }
  log "identity $name: user, policy pol-$name and attachment in place"
done < "$CONFIG"/identities.tsv

[ "$fail" = 0 ] || { log "reconcile finished with drift or failures (see above)"; exit 1; }
log "reconcile complete"
