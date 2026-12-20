#!/bin/sh
# For every identity: gets or creates its Secret and leaves the secret key in /work/<name>.sk for the reconcile
# container (tmpfs, read by one other container only). An existing Secret is read and never changed. Nothing
# secret is printed or put in an argument list. Tracing is never enabled.
set -eu
umask 077
: "${ENDPOINT:?}"
log() { echo "$(date -u +%FT%TZ) $*"; }
gen() { head -c 512 /dev/urandom | tr -dc 'A-Za-z0-9' | head -c "$1"; }
while read -r name sname sns; do
  [ -n "$name" ] || continue
  if kubectl -n "$sns" get secret "$sname" >/dev/null 2>&1; then
    kubectl -n "$sns" get secret "$sname" -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' 2>/dev/null | base64 -d > "/work/$name.sk" || true
    [ -s "/work/$name.sk" ] || { log "identity $name: Secret $sns/$sname exists without AWS_SECRET_ACCESS_KEY; refusing to overwrite it"; exit 1; }
    log "identity $name: Secret $sns/$sname exists, reused"
    continue
  fi
  gen 40 > "/work/$name.sk"
  printf '%s' "$name" > "/work/$name.ak"
  printf '%s' "$ENDPOINT" > "/work/$name.ep"
  if kubectl -n "$sns" create secret generic "$sname" \
       --from-file=AWS_ACCESS_KEY_ID="/work/$name.ak" --from-file=AWS_SECRET_ACCESS_KEY="/work/$name.sk" \
       --from-file=AWS_ENDPOINT_URL_S3="/work/$name.ep" >/dev/null 2>&1; then
    log "identity $name: Secret $sns/$sname created"
  else
    log "identity $name: could not create Secret $sns/$sname (does the namespace exist?)"; exit 1
  fi
  kubectl -n "$sns" label secret "$sname" app.kubernetes.io/managed-by=rustfs-blueprint-bootstrap --overwrite >/dev/null 2>&1 || true
  rm -f "/work/$name.ak" "/work/$name.ep"
done < /config/identities.tsv
