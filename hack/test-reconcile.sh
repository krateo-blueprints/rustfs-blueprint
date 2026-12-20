#!/bin/sh
# Runs helm/rustfs/files/reconcile.sh (or the script given as $1) against a stub rc and checks the raise-only rules:
#   - a live default retention of 3 days with 1 day declared FAILS with a drift message and leaves the bucket at 3;
#   - a different live SSE-KMS key FAILS with a drift message and is not overwritten;
#   - a different mode FAILS and is not changed;
#   - controls: a longer declared retention is raised, an equal one is a no-op, an unset encryption is set.
# hack/test.sh also runs it on mutants of the script with the guards removed: every mutant must make it FAIL.
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=${1:-$here/helm/rustfs/files/reconcile.sh}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export STATE=$T/state RFBP_RC=$here/hack/test-stubs/rc RFBP_PRIV=$T/priv RFBP_ROOT_DIR=$T/root RFBP_CONFIG=$T/config RFBP_WORK=$T/work
export PATH=$here/hack/test-stubs:$PATH ENDPOINT_HOST=127.0.0.1:9 WAIT=5
mkdir -p "$STATE" "$T/priv" "$T/root" "$T/config" "$T/work"
printf 'rootaccesskey0123456789' > "$T/root/RUSTFS_ACCESS_KEY"; printf 'rootsecretkey0123456789012345678901' > "$T/root/RUSTFS_SECRET_KEY"
: > "$T/config/identities.tsv"
bad=0
check() { if [ "$2" = ok ]; then echo "  ok   $1"; else echo "  FAIL $1 ($3)"; bad=1; fi; }
# run NAME BUCKETLINE LIVE_MODE LIVE_UNIT LIVE_VAL LIVE_KEY -> sets RC_OUT and RC_CODE
run() {
  rm -f "$STATE"/*; : > "$STATE/calls"
  [ -n "$3" ] && { printf '%s' "$3" > "$STATE/mode"; printf '%s' "$4" > "$STATE/unit"; printf '%s' "$5" > "$STATE/val"; }
  [ -n "$6" ] && printf '%s' "$6" > "$STATE/enckey"
  printf '%s\n' "$2" > "$T/config/buckets.tsv"
  RC_OUT=$(sh "$SCRIPT" 2>&1); RC_CODE=$?
}
val() { cat "$STATE/val" 2>/dev/null; }
echo "== $SCRIPT"
run shorten "ledger compliance 1 days k1" compliance days 3 k1
[ "$RC_CODE" = 1 ] && check "shortening 3 -> 1 days exits 1" ok || check "shortening 3 -> 1 days exits 1" no "exit $RC_CODE"
echo "$RC_OUT" | grep -q 'DRIFT: live default retention is 3 days, declared 1; this job never shortens' && check "the drift message is clear" ok || check "the drift message is clear" no "$RC_OUT"
[ "$(val)" = 3 ] && ! grep -q 'bucket lock set' "$STATE/calls" && check "the bucket stays at 3 days and no lock set was issued" ok || check "the bucket stays at 3 days" no "val=$(val)"
run key "ledger compliance 3 days k-new" compliance days 3 k-old
[ "$RC_CODE" = 1 ] && check "a different kms_key_id exits 1" ok || check "a different kms_key_id exits 1" no "exit $RC_CODE"
echo "$RC_OUT" | grep -q "DRIFT: default encryption is SSE-KMS key 'k-old', declared SSE-KMS key 'k-new'" && check "the key drift message is clear" ok || check "the key drift message is clear" no "$RC_OUT"
[ "$(cat "$STATE/enckey")" = k-old ] && ! grep -q 'bucket encryption set' "$STATE/calls" && check "the live key is untouched" ok || check "the live key is untouched" no "key=$(cat "$STATE/enckey")"
run mode "ledger governance 3 days k1" compliance days 3 k1
[ "$RC_CODE" = 1 ] && [ "$(cat "$STATE/mode")" = compliance ] && echo "$RC_OUT" | grep -q 'never changes a mode' && check "a different mode exits 1, unchanged, clear message" ok || check "a different mode exits 1, unchanged, clear message" no "exit $RC_CODE $(cat "$STATE/mode")"
# controls: the guards are not simply refusing everything
run raise "ledger compliance 9 days k1" compliance days 3 k1
[ "$RC_CODE" = 0 ] && [ "$(val)" = 9 ] && check "control: a longer declared retention is raised 3 -> 9" ok || check "control: raise 3 -> 9" no "exit $RC_CODE val=$(val)"
run same "ledger compliance 3 days k1" compliance days 3 k1
[ "$RC_CODE" = 0 ] && ! grep -q 'bucket lock set' "$STATE/calls" && ! grep -q 'bucket encryption set' "$STATE/calls" && check "control: the declared state is a no-op" ok || check "control: no-op" no "exit $RC_CODE $(cat "$STATE/calls")"
run fresh "ledger compliance 3 days k1" "" "" "" ""
[ "$RC_CODE" = 0 ] && [ "$(val)" = 3 ] && [ "$(cat "$STATE/enckey")" = k1 ] && check "control: a new bucket gets its retention and its key" ok || check "control: new bucket" no "exit $RC_CODE $RC_OUT"
run years "ledger compliance 1 years k1" compliance days 400 k1
[ "$RC_CODE" = 1 ] && check "1 year (365 days) against a live 400 days is a shortening and fails" ok || check "years vs days" no "exit $RC_CODE"
exit $bad
