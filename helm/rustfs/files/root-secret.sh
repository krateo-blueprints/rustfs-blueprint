#!/bin/sh
# Creates the root credential Secret when it does not exist. Never replaces one: the root key outlives the
# data it protects. The values are generated here, written to a tmpfs file and read by kubectl from the file,
# so they appear in no argument list, no log and no manifest. Tracing is never enabled.
set -eu
umask 077
: "${NS:?}" "${NAME:?}"
log() { echo "$(date -u +%FT%TZ) $*"; }
if kubectl -n "$NS" get secret "$NAME" >/dev/null 2>&1; then
  log "root secret $NAME exists; nothing to do"
  exit 0
fi
gen() { head -c 512 /dev/urandom | tr -dc 'A-Za-z0-9' | head -c "$1"; }
gen 20 > /work/ak
gen 40 > /work/sk
[ "$(wc -c < /work/ak)" -eq 20 ] && [ "$(wc -c < /work/sk)" -eq 40 ] || { log "could not generate the credential"; exit 1; }
if kubectl -n "$NS" create secret generic "$NAME" \
     --from-file=RUSTFS_ACCESS_KEY=/work/ak --from-file=RUSTFS_SECRET_KEY=/work/sk >/dev/null 2>&1; then
  log "root secret $NAME created"
elif kubectl -n "$NS" get secret "$NAME" >/dev/null 2>&1; then
  log "root secret $NAME was created concurrently; nothing to do"
else
  log "could not create root secret $NAME"; exit 1
fi
kubectl -n "$NS" label secret "$NAME" app.kubernetes.io/managed-by=rustfs-blueprint-bootstrap --overwrite >/dev/null 2>&1 || true
rm -f /work/ak /work/sk
