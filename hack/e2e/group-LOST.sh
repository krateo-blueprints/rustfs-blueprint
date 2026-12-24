# LOST: two servers lose their volumes (servers 1 and 2 of 4). Before any recovery: does reading or writing fail, and is each pod Ready?
# Then the steps in order, each judged by a read, a write and four Ready pods: wait, the heal command, a restart of all four, restore of the
# drive identity files (format.json). Controls: server 1 and 2 hold no object file before the pods restart; the set is broken before the steps.
sec "LOST: two volumes lost"
GRP=LOST
. "$here/hack/e2e/lib-dr.sh"
log "LOST: the volumes of servers 1 and 2 are lost"
sh_before=$(shards 0)
for p in 1 2; do K -n $NS exec -c rustfs rustfs-$p -- sh -c 'cat /data/.rustfs.sys/format.json 2>/dev/null' > "$WORK/format-$p.json"; done
K -n $NS exec -c rustfs rustfs-0 -- sh -c 'cat /data/.rustfs.sys/format.json' > "$WORK/format-0.json" 2>/dev/null
K -n $NS exec -c rustfs rustfs-3 -- sh -c 'cat /data/.rustfs.sys/format.json' > "$WORK/format-3.json" 2>/dev/null
record LOST "drive identity file (format.json) of server 0, keys only" INFO "$(jq -c 'paths(scalars) | map(tostring) | join(".")' "$WORK/format-0.json" 2>/dev/null | head -12 | tr '\n' ' ' | cut -c1-300)"
for t in 1 2 3 4 5 6; do for p in 1 2; do K -n $NS exec -c rustfs rustfs-$p -- sh -c 'find /data -mindepth 1 -maxdepth 1 -exec rm -rf {} +' >/dev/null 2>&1; done; w1=$(shards 1); w2=$(shards 2); [ "$w1" = 0 ] && [ "$w2" = 0 ] && break; done
{ [ "$w1" = 0 ] && [ "$w2" = 0 ]; } && record LOST "control: the data of servers 1 and 2 is gone" PASS "0 0 (was $sh_before)" || record LOST "control: the data of servers 1 and 2 is gone" INSTR "$w1 $w2"
K -n $NS delete pod rustfs-1 rustfs-2 --wait=true >/dev/null 2>&1
broken() { ! { READ_OK && WRITE_OK && [ "$(K -n $NS get sts rustfs -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 4 ]; }; }
attempt() { # label seconds: waits up to the seconds for a full return
  local end=$((SECONDS + $2))
  while [ $SECONDS -lt $end ]; do broken || { record LOST "volumes of 2 servers lost: recovered after: $1" INFO "yes, within $(( $2 - (end - SECONDS) )) s"; RECOVERED="$1"; return 0; }; sleep 5; done
  READ_OK && r=read-ok || r=read-FAILS; WRITE_OK && w=write-ok || w=write-FAILS
  record LOST "volumes of 2 servers lost: after: $1" INFO "not recovered: $r $w ($(K -n $NS get pods -l app.kubernetes.io/name=rustfs --no-headers | awk '{print $1,$2,$3}' | tr '\n' '|'))"; return 1
}
READ_OK && r=read-ok || r=read-FAILS; WRITE_OK && w=write-ok || w=write-FAILS
record LOST "state right after the volumes were lost, before any step" INFO "$r $w; pods: $(K -n $NS get pods -l app.kubernetes.io/name=rustfs --no-headers | awk '{print $1,$2,$3}' | tr '\n' '|')"
RECOVERED=""
if broken; then record LOST "control: with 2 volumes lost the store is broken (a read, a write and 4 Ready pods are not all there)" PASS "$(K -n $NS get pods -l app.kubernetes.io/name=rustfs --no-headers | awk '{print $1,$2,$3}' | tr '\n' '|')"
else record LOST "control: with 2 volumes lost the store is broken" INFO "it was not broken: no recovery step is needed in this run"; RECOVERED="nothing"; fi
[ -z "$RECOVERED" ] && attempt "waiting 150 s" 150
if [ -z "$RECOVERED" ]; then o=$(rc_root admin heal start s 2>&1 | tr '\n' ' ' | cut -c1-200); record LOST "step: rc admin heal start" INFO "$o"; attempt "rc admin heal start" 30; fi
if [ -z "$RECOVERED" ]; then log "LOST: restarting all four servers"; K -n $NS rollout restart sts/rustfs >/dev/null 2>&1; sleep 10; attempt "a restart of all four servers" 240; fi
if [ -z "$RECOVERED" ]; then
  # restore the identity files of the two empty drives from the survivors' file: same layout, the empty drive's own id in "this"
  log "LOST: restoring the drive identity files of servers 1 and 2"
  if jq -e '.xl.sets[0] | length == 4' "$WORK/format-0.json" >/dev/null 2>&1; then
    for p in 1 2; do
      id=$(jq -r ".xl.sets[0][$p]" "$WORK/format-0.json")
      jq --arg id "$id" '.xl.this = $id' "$WORK/format-0.json" > "$WORK/format-new-$p.json"
      K -n $NS exec -i -c rustfs rustfs-$p -- sh -c 'mkdir -p /data/.rustfs.sys && cat > /data/.rustfs.sys/format.json' < "$WORK/format-new-$p.json" >/dev/null 2>&1 && record LOST "step: identity file written on server $p (its own id from the set layout)" INFO "this=${id:0:8}..." || record LOST "step: identity file written on server $p" INFO "could not write it"
    done
    K -n $NS delete pod rustfs-1 rustfs-2 --wait=true >/dev/null 2>&1
    attempt "restoring the two drive identity files, then restarting those servers" 300
  else record LOST "step: restoring the drive identity files" INFO "format.json has no xl.sets[0] with 4 ids here; layout keys above"; fi
fi
if [ -n "$RECOVERED" ] && [ "$RECOVERED" != nothing ]; then
  # was the data healed too? every object must still read, and the empty servers hold their share again
  sleep 60
  record LOST "after the recovery: metadata files on servers 0..3" INFO "$(shards 0) $(shards 1) $(shards 2) $(shards 3) (server 0 had $sh_before)"
  for k in dr/base dr/o1 dr/o6; do as reader s3api get-object --bucket pam-recordings --key $k /tmp/rd >/dev/null; [ $RC = 0 ] && record LOST "after the recovery: $k reads" PASS ok || record LOST "after the recovery: $k reads" FAIL "$OUT"; done
else
  record LOST "volumes of 2 servers lost: no tried step brought the set back; the remaining way is a restore from another copy (backup, replication)" INFO "tried: waiting, rc admin heal start, restart of all four, restore of the drive identity files"
fi
