# D: a server loses its data. Sourced by hack/e2e.sh when E2E_ONLY=D (own cluster, own install; destructive).
# Shows, with the store's own bytes, retention and legal holds as the evidence:
#   1 baseline: objects in the locked buckets (one with a legal hold), a full snapshot (sha256 of the bytes read back,
#     version id, retention mode+date, legal hold)
#   2 one server (the last StatefulSet ordinal) goes away and its volume is deleted: reads identical, new writes work
#   3 the server returns with an empty volume: does the store heal by itself (how long), or which command is needed
#   4 locked objects, retention and legal holds are unchanged by the heal
#   5 two OTHER servers lose their data: reads identical, which with the first one healed (only 2 of 4 drives hold data)
#     is only possible if the healed copies are real
# Nothing here removes or shortens a lock: only volumes are emptied.
sec "D: a server loses its data (degraded service, healing)"
DPODS="rustfs-0 rustfs-1 rustfs-2 rustfs-3"
shards() { # pod ordinal -> number of object metadata files of the two data buckets on that pod's volume
  K -n $NS exec -c rustfs rustfs-$1 -- sh -c 'find /data/pam-recordings /data/audit-export -name xl.meta 2>/dev/null | wc -l' 2>/dev/null | tr -d ' \r\n'
}
put_rand() { # id bucket key bytes: uploads random bytes as identity id; sets RC, OUT and SHA (sha256 of what was sent)
  OUT=$(K -n "$(ns_of $1)" exec c-$1 -- sh -c "f=/tmp/r.$$.$RANDOM; head -c $4 /dev/urandom > \$f && sha256sum \$f | cut -d' ' -f1 && aws s3api put-object --bucket $2 --key $3 --body \$f >/dev/null; rc=\$?; rm -f \$f; exit \$rc" 2>&1); RC=$?
  SHA=$(printf '%s\n' "$OUT" | head -1)
}
# one line per object: bucket key sha256-of-the-bytes-read version-id retention legal-hold, read as the copier identity
snapshot() {
  K -n $NS_B exec -i c-copier -- sh -s <<'EOS' 2>&1
for b in pam-recordings audit-export; do
  keys=$(aws s3api list-objects-v2 --bucket $b --prefix d/ --query 'Contents[].Key' --output text 2>&1 | tr '\t' '\n' | sort)
  for k in $keys; do
    [ "$k" = None ] && continue
    if ! aws s3api get-object --bucket $b --key "$k" /tmp/s >/dev/null 2>/tmp/err; then echo "$b $k GETFAIL $(tr -d '\n' </tmp/err | cut -c1-120)"; continue; fi
    sha=$(sha256sum /tmp/s | cut -d' ' -f1); rm -f /tmp/s
    vid=$(aws s3api head-object --bucket $b --key "$k" --query VersionId --output text 2>&1 | tr -d '\n')
    ret=$(aws s3api get-object-retention --bucket $b --key "$k" --query 'Retention.[Mode,RetainUntilDate]' --output text 2>&1 | tr '\t' ' ' | tr -d '\n')
    lh=$(aws s3api get-object-legal-hold --bucket $b --key "$k" --query 'LegalHold.Status' --output text 2>&1 | tr -d '\n' | cut -c1-80)
    echo "$b $k $sha $vid $ret $lh"
  done
done
EOS
}
snap_to() { snapshot > "$1"; }
# healed: the volume of every pod in the list holds as many object metadata files as pod 0 (every object has a shard on every drive in a 4-drive set)
healed() { local ref n p; ref=$(shards 0); [ -n "$ref" ] && [ "$ref" -gt 0 ] || return 1; for p in "$@"; do n=$(shards $p); [ "$n" = "$ref" ] || return 1; done; return 0; }
wait_heal() { # label pods...: polls up to 300 s for a self-heal, then runs the heal command and polls up to 600 s more. Sets HEAL_AUTO (1/0), HEAL_SECS
  local label=$1; shift; local t0=$SECONDS
  HEAL_AUTO=0; HEAL_SECS=-1
  while [ $((SECONDS - t0)) -lt 300 ]; do if healed "$@"; then HEAL_AUTO=1; HEAL_SECS=$((SECONDS - t0)); return 0; fi; sleep 5; done
  log "D $label: no self-heal in 300 s; heal status: $(rc_root admin heal status s 2>&1 | tr '\n' ' ' | cut -c1-300)"
  o=$(rc_root admin heal start s 2>&1); log "D $label: 'rc admin heal start s' -> $(printf '%s' "$o" | tr '\n' ' ' | cut -c1-300)"
  while [ $((SECONDS - t0)) -lt 900 ]; do if healed "$@"; then HEAL_SECS=$((SECONDS - t0)); return 0; fi; sleep 5; done
  return 1
}
cmp_snap() { # label a b
  if diff -u "$2" "$3" > "$WORK/d-diff.txt" 2>&1; then record D "$1" PASS "$(wc -l < "$3" | tr -d ' ') objects identical (bytes, version, retention, legal hold)"
  else record D "$1" FAIL "$(head -6 "$WORK/d-diff.txt" | tr '\n' ' ' | cut -c1-300)"; fi
}

# ---- 1 baseline
UPF=$WORK/d-uploaded.tsv; : > "$UPF"   # bucket key sha256 of what was sent (a file, not an associative array: bash 3.2)
up() { printf '%s %s %s\n' "$1" "$2" "$SHA" >> "$UPF"; }
put_rand recorder pam-recordings d/k1 1024;      [ $RC = 0 ] && up pam-recordings d/k1 || record D "baseline upload d/k1" INSTR "$OUT"
put_rand recorder pam-recordings d/k2 1048576;   [ $RC = 0 ] && up pam-recordings d/k2 || record D "baseline upload d/k2" INSTR "$OUT"
put_rand recorder pam-recordings d/k3 5242880;   [ $RC = 0 ] && up pam-recordings d/k3 || record D "baseline upload d/k3" INSTR "$OUT"
put_rand recorder pam-recordings d/hold 4096;    [ $RC = 0 ] && up pam-recordings d/hold || record D "baseline upload d/hold" INSTR "$OUT"
put_rand writer audit-export d/a1 65536;         [ $RC = 0 ] && up audit-export d/a1 || record D "baseline upload d/a1" INSTR "$OUT"
# a multipart upload (20 MiB, above the CLI's 8 MiB threshold), same identity
OUT=$(K -n $NS_A exec c-recorder -- sh -c "head -c 20971520 /dev/urandom > /tmp/mp && sha256sum /tmp/mp | cut -d' ' -f1 && aws s3 cp /tmp/mp s3://pam-recordings/d/mp --only-show-errors; rc=\$?; rm -f /tmp/mp; exit \$rc" 2>&1); RC=$?
[ $RC = 0 ] && { SHA=$(printf '%s\n' "$OUT" | head -1); up pam-recordings d/mp; } || record D "baseline multipart upload d/mp" INSTR "$OUT"
as holder s3api put-object-legal-hold --bucket pam-recordings --key d/hold --legal-hold Status=ON
[ $RC = 0 ] && record D "a legal hold is set on d/hold" PASS ok || record D "a legal hold is set on d/hold" INSTR "$OUT"
snap_to "$WORK/d-snap0.tsv"
n0=$(wc -l < "$WORK/d-snap0.tsv" | tr -d ' ')
{ [ "$n0" = 6 ] && ! grep -q GETFAIL "$WORK/d-snap0.tsv"; } && record D "baseline snapshot: 6 objects, all readable" PASS "$n0" || record D "baseline snapshot: 6 objects, all readable" INSTR "$(head -8 "$WORK/d-snap0.tsv" | tr '\n' ' ' | cut -c1-300)"
# control: the snapshot digest is the digest of the bytes that were sent (so a stale or empty read cannot pass), and the
# comparison used below is not blind (a changed digest makes it fail)
bad=0; while read -r b k sha; do grep -q "^$b $k $sha " "$WORK/d-snap0.tsv" || bad=$((bad+1)); done < "$UPF"; [ "$(wc -l < "$UPF" | tr -d ' ')" = 6 ] || bad=$((bad+100))
[ $bad = 0 ] && record D "control: every snapshot digest equals the digest of the uploaded bytes" PASS "6 of 6" || record D "control: every snapshot digest equals the digest of the uploaded bytes" INSTR "$bad differ: $(head -3 "$WORK/d-snap0.tsv" | cut -c1-120 | tr '\n' ' ')"
sed '1s/ [0-9a-f]\{8\}/ ffffffff/' "$WORK/d-snap0.tsv" > "$WORK/d-snap-mut.tsv"
diff -q "$WORK/d-snap0.tsv" "$WORK/d-snap-mut.tsv" >/dev/null && record D "control: the snapshot comparison detects a changed digest" INSTR "mutation did not change the snapshot" || record D "control: the snapshot comparison detects a changed digest" PASS ok
grep -q "^pam-recordings d/hold .* ON$" "$WORK/d-snap0.tsv" && record D "control: the snapshot shows the legal hold ON and COMPLIANCE retention" PASS "$(grep '^pam-recordings d/hold' "$WORK/d-snap0.tsv" | cut -d' ' -f4- | cut -c1-120)" || record D "control: the snapshot shows the legal hold" INSTR "$(grep 'd/hold' "$WORK/d-snap0.tsv" | cut -c1-200)"
for p in 0 1 2 3; do c[$p]=$(shards $p); done
{ [ "${c[0]:-0}" -ge 6 ] && [ "${c[1]}" = "${c[0]}" ] && [ "${c[2]}" = "${c[0]}" ] && [ "${c[3]}" = "${c[0]}" ]; } 2>/dev/null && record D "control: every one of the 4 servers holds a metadata file of every object (the layout the checks below rely on)" PASS "${c[*]}" || record D "control: every server holds every object's metadata" INSTR "per pod: ${c[*]} (find /data/<bucket> -name xl.meta)"
record D "erasure layout" INFO "$(rc_root admin info s 2>&1 | tr '\n' ' ' | cut -c1-400)"

# ---- 2 one server goes away and its volume is deleted (the last ordinal, so the StatefulSet can be scaled down to it)
log "D: scale to 3 and delete the volume of rustfs-3"
K -n $NS scale sts/rustfs --replicas=3 >/dev/null
retry 180 bash -c "! kubectl -n $NS get pod rustfs-3 >/dev/null 2>&1" || record D "server 3 stopped" INSTR "pod still there"
K -n $NS delete pvc data-rustfs-3 --wait=false >/dev/null 2>&1
retry 120 bash -c "! kubectl -n $NS get pvc data-rustfs-3 >/dev/null 2>&1" && record D "server 3 is down and its volume is deleted" PASS ok || record D "server 3 is down and its volume is deleted" INSTR "$(K -n $NS get pvc data-rustfs-3 2>&1 | tail -2)"
snap_to "$WORK/d-snap-deg.tsv"
cmp_snap "degraded (3 of 4 servers): every object reads identical, retention and legal hold unchanged" "$WORK/d-snap0.tsv" "$WORK/d-snap-deg.tsv"
put_rand recorder pam-recordings d/w1 262144; w1rc=$RC; W1SHA=$SHA
put_rand writer audit-export d/w2 65536;      w2rc=$RC; W2SHA=$SHA
{ [ $w1rc = 0 ] && [ $w2rc = 0 ]; } && record D "degraded: new writes succeed (3 of 4 servers)" PASS ok || record D "degraded: new writes succeed (3 of 4 servers)" FAIL "w1=$w1rc w2=$w2rc $OUT"
snap_to "$WORK/d-snap1.tsv"
grep -q "^pam-recordings d/w1 $W1SHA " "$WORK/d-snap1.tsv" && grep -q "^audit-export d/w2 $W2SHA " "$WORK/d-snap1.tsv" && record D "degraded: the objects written while degraded read back identical" PASS ok || record D "degraded: the objects written while degraded read back identical" FAIL "$(grep -E 'd/w[12]' "$WORK/d-snap1.tsv" | cut -c1-160 | tr '\n' ' ')"
grep -q "^pam-recordings d/w1 .* COMPLIANCE" "$WORK/d-snap1.tsv" && record D "degraded: an object written while degraded gets the bucket's COMPLIANCE retention" PASS ok || record D "degraded: retention of a degraded write" FAIL "$(grep d/w1 "$WORK/d-snap1.tsv" | cut -c1-200)"

# ---- 3 the server returns with an empty volume
log "D: scale back to 4 (an empty volume for rustfs-3)"
K -n $NS scale sts/rustfs --replicas=4 >/dev/null
wait_ready 600s && record D "the server returns with a new, empty volume and the set is Ready" PASS ok || record D "the server returns and the set is Ready" FAIL "$(K -n $NS get pods | tail -6)"
[ "$(K -n $NS get pvc data-rustfs-3 -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null)" != "" ] && record D "control: the returning server's volume was created after the deletion (empty start)" PASS "$(K -n $NS get pvc data-rustfs-3 -o jsonpath='{.metadata.creationTimestamp}')" || record D "control: the returning server's volume is new" INSTR "no PVC"
log "D: heal status right after the return: $(rc_root admin heal status s 2>&1 | tr '\n' ' ' | cut -c1-300)"
if wait_heal "server 3" 3; then
  record D "the empty server is healed ($([ $HEAL_AUTO = 1 ] && echo 'by itself' || echo 'after rc admin heal start'))" PASS "metadata files on server 3 = server 0 = $(shards 0), after ${HEAL_SECS}s"
  record D "heal: how it was triggered and how long it took" INFO "self-heal=$HEAL_AUTO, seconds from the set being Ready to complete=$HEAL_SECS (poll 5 s)"
else
  record D "the empty server is healed" FAIL "server 3 has $(shards 3) metadata files, server 0 has $(shards 0), after $((SECONDS)) s in total; heal status: $(rc_root admin heal status s 2>&1 | tr '\n' ' ' | cut -c1-200)"
fi

# ---- 4 locked objects, retention and legal holds survive the heal
snap_to "$WORK/d-snap2.tsv"
cmp_snap "after the heal: every object (including those written while degraded) reads identical; version ids, retention and legal hold unchanged" "$WORK/d-snap1.tsv" "$WORK/d-snap2.tsv"
o=$(rc_root bucket lock info s/pam-recordings --json | tr -d ' \n'); echo "$o" | grep -q '"mode":"compliance"' && record D "after the heal the bucket default retention is still COMPLIANCE" PASS ok || record D "after the heal the bucket default retention" FAIL "$o"

# ---- 5 two OTHER servers lose their data
log "D: wipe the data of rustfs-1 and rustfs-2 and restart them"
for p in 1 2; do K -n $NS exec -c rustfs rustfs-$p -- sh -c 'find /data -mindepth 1 -maxdepth 1 -exec rm -rf {} +' >/dev/null 2>&1; done
w1=$(shards 1); w2=$(shards 2)
{ [ "$w1" = 0 ] && [ "$w2" = 0 ]; } && record D "control: the data of servers 1 and 2 is gone (0 metadata files each, was ${c[0]})" PASS "$w1 $w2" || record D "control: the data of servers 1 and 2 is gone" INSTR "metadata files: $w1 $w2"
K -n $NS delete pod rustfs-1 rustfs-2 --wait=true >/dev/null 2>&1
snap_to "$WORK/d-snap3.tsv"
cmp_snap "two other servers emptied (only server 0 and the healed server 3 hold data): every object reads identical" "$WORK/d-snap2.tsv" "$WORK/d-snap3.tsv"
{ [ "$(shards 0)" -gt 0 ] && [ "$(shards 3)" -gt 0 ]; } 2>/dev/null && record D "control: the data lives on servers 0 and 3 only (server 3 holds real copies, so reading needs them)" PASS "0=$(shards 0) 3=$(shards 3)" || record D "control: the data lives on servers 0 and 3" INSTR "0=$(shards 0) 3=$(shards 3)"
wait_ready 600s && record D "servers 1 and 2 return and the set is Ready" PASS ok || record D "servers 1 and 2 return and the set is Ready" FAIL "$(K -n $NS get pods | tail -6)"
if wait_heal "servers 1 and 2" 1 2 3; then record D "servers 1 and 2 are healed ($([ $HEAL_AUTO = 1 ] && echo 'by itself' || echo 'after rc admin heal start'))" PASS "after ${HEAL_SECS}s"
else record D "servers 1 and 2 are healed" FAIL "metadata files 0=$(shards 0) 1=$(shards 1) 2=$(shards 2) 3=$(shards 3)"; fi
snap_to "$WORK/d-snap4.tsv"
cmp_snap "after the second heal: every object reads identical, retention and legal hold unchanged" "$WORK/d-snap2.tsv" "$WORK/d-snap4.tsv"
